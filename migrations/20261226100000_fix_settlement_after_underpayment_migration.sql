-- Restore order-first settlement serialization after the underpayment
-- migration replaced the corrected function. Preserve actual-charge refunds.
-- Apply only through the reviewed migration plan after an isolated rehearsal.

begin;

-- The settlement function below introduces payment_amount_mismatch.
-- Expand the live refund-reason constraint before any such refund can execute.
alter table public.customer_refunds
  drop constraint if exists customer_refunds_kind_check;
alter table public.customer_refunds
  add constraint customer_refunds_kind_check
  check (kind = any (array[
    'order_cancelled'::text,
    'late_payment'::text,
    'duplicate_payment'::text,
    'payment_mismatch'::text,
    'unsupported_payment_scope'::text,
    'payment_amount_mismatch'::text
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
  select order_id into v_order_id
  from payment_records
  where reference = p_reference;

  if not found then raise exception 'unknown reference'; end if;

  select * into o from orders where id = v_order_id for update;
  if not found then raise exception 'unknown order'; end if;

  -- Re-read after waiting for the order lock. Under READ COMMITTED this
  -- observes a cancellation transaction's committed AFTER-trigger changes.
  select * into o from orders where id = v_order_id;
  if not found then raise exception 'unknown order'; end if;

  select * into pr from payment_records where reference = p_reference for update;
  if not found or pr.order_id <> v_order_id then raise exception 'payment reference changed'; end if;

  if pr.status in ('success', 'refunded', 'partially_refunded') then
    return jsonb_build_object('status', 'already_settled', 'order_id', pr.order_id);
  end if;

  -- Cancellation may have refunded the order while this Paystack attempt was
  -- still initialized. Do not issue a second wallet credit for that charge.
  if o.payment_status = 'refunded' then
    update payment_records
    set status = 'refunded', verified_at = now(), channel = p_channel, raw_response = p_raw
    where id = pr.id;

    insert into financial_audit_log (action, entity, entity_id, details)
    values (
      'late_payment_already_refunded', 'payment_records', pr.id::text,
      jsonb_build_object('order_id', o.id, 'amount', p_amount,
                         'reason', 'order cancellation already refunded customer wallet')
    );

    return jsonb_build_object('status', 'already_settled', 'order_id', o.id);
  end if;

  if p_amount is null or p_amount <= 0 then
    insert into financial_audit_log (action, entity, entity_id, details)
    values (
      'payment_amount_invalid', 'payment_records', pr.id::text,
      jsonb_build_object('expected', pr.amount_kobo, 'paid', p_amount)
    );
    return jsonb_build_object('status', 'amount_mismatch', 'order_id', pr.order_id);
  end if;

  if pr.marketplace::text <> 'shopping'
     or pr.mode::text <> 'jajigo_collects'
     or not exists (
       select 1 from businesses b
       where b.id = o.business_id and b.marketplace::text = 'shopping'
     ) then
    update payment_records
    set status = 'refunded', verified_at = now(), channel = p_channel, raw_response = p_raw
    where id = pr.id;

    perform refund_to_wallet(
      pr.customer_id, p_amount, o.id, pr.id,
      'unsupported_payment_scope',
      'Payment could not be applied to this marketplace order'
    );

    insert into financial_audit_log (action, entity, entity_id, details)
    values (
      'payment_unsupported_scope_refunded', 'payment_records', pr.id::text,
      jsonb_build_object('order_id', o.id, 'marketplace', pr.marketplace, 'mode', pr.mode, 'refunded_to_wallet', p_amount)
    );

    return jsonb_build_object('status', 'refunded_to_wallet', 'order_id', pr.order_id);
  end if;

  if pr.amount_kobo <> p_amount then
    update payment_records
    set status = 'refunded',
        verified_at = now(),
        channel = p_channel,
        raw_response = p_raw
    where id = pr.id;

    perform refund_to_wallet(
      pr.customer_id, p_amount, o.id, pr.id,
      'payment_amount_mismatch',
      'Payment amount did not match the outstanding order balance'
    );

    insert into financial_audit_log (action, entity, entity_id, details)
    values (
      'payment_amount_mismatch_refunded', 'payment_records', pr.id::text,
      jsonb_build_object(
        'order_id', o.id,
        'expected', pr.amount_kobo,
        'paid', p_amount,
        'refunded_to_wallet', p_amount
      )
    );

    return jsonb_build_object('status', 'refunded_to_wallet', 'order_id', pr.order_id);
  end if;

  if exists (
    select 1 from payment_records
    where order_id = pr.order_id and status = 'success' and id <> pr.id
  ) then
    update payment_records
    set status = 'refunded', verified_at = now(), channel = p_channel, raw_response = p_raw
    where id = pr.id;

    perform refund_to_wallet(
      pr.customer_id, pr.amount_kobo, o.id, pr.id,
      'duplicate_payment',
      'Duplicate payment for the same order'
    );

    insert into financial_audit_log (action, entity, entity_id, details)
    values (
      'duplicate_payment_refunded', 'payment_records', pr.id::text,
      jsonb_build_object('order_id', o.id, 'amount', pr.amount_kobo)
    );

    return jsonb_build_object('status', 'refunded_to_wallet', 'order_id', o.id);
  end if;

  if o.status in ('cancelled', 'rejected')
     or o.payment_status <> 'unpaid'
     or pr.amount_kobo + o.credit_applied_kobo <> o.total_kobo then
    update payment_records
    set status = 'refunded', verified_at = now(), channel = p_channel, raw_response = p_raw
    where id = pr.id;

    perform refund_to_wallet(
      pr.customer_id, pr.amount_kobo, o.id, pr.id,
      case when o.status in ('cancelled', 'rejected') then 'late_payment' else 'payment_mismatch' end,
      'Payment could not be applied to the order'
    );

    insert into financial_audit_log (action, entity, entity_id, details)
    values (
      'payment_refunded_to_wallet', 'payment_records', pr.id::text,
      jsonb_build_object('order_id', o.id, 'amount', pr.amount_kobo, 'order_status', o.status)
    );

    return jsonb_build_object('status', 'refunded_to_wallet', 'order_id', pr.order_id);
  end if;

  update payment_records
  set status = 'success', verified_at = now(), channel = p_channel, raw_response = p_raw
  where id = pr.id;

  perform apply_settlement(pr.id);

  return jsonb_build_object('status', 'settled', 'order_id', o.id);
end
$function$;

-- These helpers mutate financial state and are only called from
-- SECURITY DEFINER server-side settlement functions. They are not client RPCs.
do $internal_settlement_acl$
begin
  if to_regprocedure('public.refund_to_wallet(uuid,bigint,uuid,uuid,text,text)') is not null then
    execute 'revoke all on function public.refund_to_wallet(uuid,bigint,uuid,uuid,text,text) from public, anon, authenticated, service_role';
  end if;
  if to_regprocedure('public.apply_settlement(uuid)') is not null then
    execute 'revoke all on function public.apply_settlement(uuid) from public, anon, authenticated, service_role';
  end if;
  if to_regprocedure('public.settle_credit_order(uuid,uuid)') is not null then
    execute 'revoke all on function public.settle_credit_order(uuid,uuid) from public, anon, authenticated, service_role';
  end if;
  if to_regprocedure('public.customer_wallet_id(uuid)') is not null then
    execute 'revoke all on function public.customer_wallet_id(uuid) from public, anon, authenticated, service_role';
  end if;
end
$internal_settlement_acl$;

revoke all on function public.settle_payment(text, bigint, text, jsonb)
  from public, anon, authenticated;
grant execute on function public.settle_payment(text, bigint, text, jsonb)
  to service_role;

commit;
