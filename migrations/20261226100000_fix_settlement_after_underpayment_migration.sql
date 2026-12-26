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

  -- A cancellation may refund one settled payment while another initialized
  -- attempt remains uncharged. The latter must still be refunded if Paystack
  -- later confirms a real charge. The payment-row terminal guard above protects
  -- the same payment from a duplicate refund.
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
