-- Prevent payment-settlement / order-cancellation deadlocks.
-- Both paths must lock the order before the payment record:
-- cancellation starts with an UPDATE on orders and its trigger then touches
-- payment_records; settlement follows the same lock order.
-- Apply only after reviewing the migration plan and taking a verified backup.

begin;

-- The settlement function below can issue this refund reason. Keep the
-- production customer_refunds CHECK constraint compatible before replacing it.
alter table public.customer_refunds
  drop constraint if exists customer_refunds_kind_check;
alter table public.customer_refunds
  add constraint customer_refunds_kind_check
  check (kind = any (array[
    'order_cancelled'::text,
    'late_payment'::text,
    'duplicate_payment'::text,
    'payment_mismatch'::text,
    'unsupported_payment_scope'::text
  ]));

-- The settlement function below can issue this refund reason. Keep the
-- production customer_refunds CHECK constraint compatible before replacing it.
alter table public.customer_refunds
  drop constraint if exists customer_refunds_kind_check;
alter table public.customer_refunds
  add constraint customer_refunds_kind_check
  check (kind = any (array[
    'order_cancelled'::text,
    'late_payment'::text,
    'duplicate_payment'::text,
    'payment_mismatch'::text,
    'unsupported_payment_scope'::text
  ]));

create or replace function public.settle_payment(
  p_reference text,
  p_amount bigint,
  p_channel text,
  p_raw jsonb
) returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  pr payment_records;
  o orders;
  v_order_id uuid;
begin
  -- Read the immutable association first, without taking the payment lock.
  select order_id into v_order_id
  from payment_records
  where reference = p_reference;

  if not found then
    raise exception 'unknown reference';
  end if;

  -- Match the lock order used by orders_cancel_money(): order, then payment.
  select * into o
  from orders
  where id = v_order_id
  for update;

  if not found then
    raise exception 'unknown order';
  end if;

  -- The cancellation AFTER trigger may update the same order row again while
  -- the cancelling transaction holds the lock. Re-read in a fresh READ
  -- COMMITTED statement snapshot after acquiring the lock so settlement sees
  -- the final committed payment_status, not an intermediate tuple version.
  select * into o
  from orders
  where id = v_order_id;

  if not found then
    raise exception 'unknown order';
  end if;

  select * into pr
  from payment_records
  where reference = p_reference
  for update;

  if not found or pr.order_id <> v_order_id then
    raise exception 'payment reference changed';
  end if;

  -- Repeated webhook / browser verification is harmless. This must run
  -- before every refund branch so a retry cannot credit the customer twice.
  if pr.status in ('success', 'refunded') then
    return jsonb_build_object('status', 'already_settled', 'order_id', pr.order_id);
  end if;

  -- This endpoint is only for JajiGo-collected Shopping payments. Service
  -- payments are provider-collected and must never enter Shopping settlement.
  if pr.marketplace::text <> 'shopping'
     or pr.mode::text <> 'jajigo_collects'
     or not exists (
       select 1 from businesses b
       where b.id = o.business_id and b.marketplace::text = 'shopping'
     ) then
    -- The charge was initiated through JajiGo, but it cannot be applied to
    -- this order. Return the funds to the customer's JajiGo Wallet atomically.
    update payment_records
    set status = 'refunded', verified_at = now(), channel = p_channel, raw_response = p_raw
    where id = pr.id;

    perform refund_to_wallet(
      pr.customer_id, pr.amount_kobo, o.id, pr.id,
      'unsupported_payment_scope',
      'Payment could not be applied to this marketplace order'
    );

    insert into financial_audit_log (action, entity, entity_id, details)
    values (
      'payment_unsupported_scope_refunded', 'payment_records', pr.id::text,
      jsonb_build_object('order_id', o.id, 'marketplace', pr.marketplace, 'mode', pr.mode)
    );

    return jsonb_build_object('status', 'refunded_to_wallet', 'order_id', pr.order_id);
  end if;

  if pr.amount_kobo <> p_amount then
    insert into financial_audit_log (action, entity, entity_id, details)
    values (
      'payment_amount_mismatch',
      'payment_records',
      pr.id::text,
      jsonb_build_object('expected', pr.amount_kobo, 'paid', p_amount)
    );
    return jsonb_build_object('status', 'amount_mismatch', 'order_id', pr.order_id);
  end if;

  -- The order row is already locked, so concurrent payment attempts for this
  -- order are serialized before checking for another successful payment.
  if exists (
    select 1
    from payment_records
    where order_id = pr.order_id
      and status = 'success'
      and id <> pr.id
  ) then
    update payment_records
    set status = 'refunded',
        verified_at = now(),
        channel = p_channel,
        raw_response = p_raw
    where id = pr.id;

    perform refund_to_wallet(
      pr.customer_id,
      pr.amount_kobo,
      o.id,
      pr.id,
      'duplicate_payment',
      'Duplicate payment for the same order'
    );

    insert into financial_audit_log (action, entity, entity_id, details)
    values (
      'duplicate_payment_refunded',
      'payment_records',
      pr.id::text,
      jsonb_build_object('order_id', o.id, 'amount', pr.amount_kobo)
    );

    return jsonb_build_object('status', 'refunded_to_wallet', 'order_id', o.id);
  end if;

  -- Cancellation may already have returned the order's funds to the
  -- customer's internal wallet. A late Paystack verification must record
  -- the provider payment as refunded without crediting that wallet again.
  if o.payment_status = 'refunded' then
    update payment_records
    set status = 'refunded',
        verified_at = now(),
        channel = p_channel,
        raw_response = p_raw
    where id = pr.id;

    insert into financial_audit_log (action, entity, entity_id, details)
    values (
      'late_payment_already_refunded',
      'payment_records',
      pr.id::text,
      jsonb_build_object('order_id', o.id, 'amount', pr.amount_kobo,
                         'reason', 'order cancellation already refunded customer wallet')
    );

    return jsonb_build_object('status', 'already_refunded', 'order_id', o.id);
  end if;

  if o.status in ('cancelled', 'rejected')
     or o.payment_status <> 'unpaid'
     or pr.amount_kobo + o.credit_applied_kobo <> o.total_kobo then
    update payment_records
    set status = 'refunded',
        verified_at = now(),
        channel = p_channel,
        raw_response = p_raw
    where id = pr.id;

    perform refund_to_wallet(
      pr.customer_id,
      pr.amount_kobo,
      o.id,
      pr.id,
      case
        when o.status in ('cancelled', 'rejected') then 'late_payment'
        else 'payment_mismatch'
      end,
      'Payment could not be applied to the order'
    );

    insert into financial_audit_log (action, entity, entity_id, details)
    values (
      'payment_refunded_to_wallet',
      'payment_records',
      pr.id::text,
      jsonb_build_object('order_id', o.id, 'amount', pr.amount_kobo, 'order_status', o.status)
    );

    return jsonb_build_object('status', 'refunded_to_wallet', 'order_id', o.id);
  end if;

  update payment_records
  set status = 'success',
      verified_at = now(),
      channel = p_channel,
      raw_response = p_raw
  where id = pr.id;

  perform apply_settlement(pr.id);

  return jsonb_build_object('status', 'settled', 'order_id', o.id);
end
$function$;


-- Preserve server-only execution for this SECURITY DEFINER payment endpoint.
revoke all on function public.settle_payment(text, bigint, text, jsonb)
  from public, anon, authenticated;
grant execute on function public.settle_payment(text, bigint, text, jsonb)
  to service_role;

commit;
