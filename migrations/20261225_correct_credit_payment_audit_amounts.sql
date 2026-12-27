-- Keep the payment_settled audit trail honest for wallet-credit checkouts.
-- payment_records.amount_kobo stores the covered order amount for jajigo_credit
-- records; it is not external cash received. Preserve settlement arithmetic.
begin;

create or replace function public.apply_settlement(p_payment uuid)
returns void
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  pr payment_records;
  o orders;
  b businesses;
  rate numeric;
  comm bigint;
  net bigint;
  w uuid;
begin
  select * into pr from payment_records where id = p_payment;
  select * into o from orders where id = pr.order_id;
  select * into b from businesses where id = o.business_id;

  update orders set payment_status = 'paid', updated_at = now() where id = o.id;

  select coalesce((value #>> '{}')::numeric, 10)
    into rate
  from platform_settings
  where key = 'commission_percent_shopping';
  rate := coalesce(rate, 10);

  -- Commission applies to merchandise subtotal; delivery/other order charges
  -- remain part of the provider's gross order proceeds.
  comm := round(o.subtotal_kobo * rate / 100);
  net := o.total_kobo - comm;

  if pr.mode = 'jajigo_collects' then
    insert into wallet_accounts (owner_id, business_id)
    values (b.owner_id, b.id)
    on conflict (owner_id, business_id) do nothing;

    select id into w
    from wallet_accounts
    where owner_id = b.owner_id and business_id = b.id;

    update wallet_accounts
    set pending_kobo = pending_kobo + net
    where id = w;

    insert into wallet_transactions (wallet_id, payment_id, kind, amount_kobo, note)
    values (
      w, pr.id, 'earning_pending', net,
      'Order total ' || o.total_kobo || ' less commission ' || comm
    );
  end if;

  insert into commission_records (
    payment_id, order_id, business_id, gross_kobo, rate_percent,
    commission_kobo, net_kobo, mode
  )
  values (pr.id, o.id, b.id, o.total_kobo, rate, comm, net, pr.mode);

  insert into financial_audit_log (action, entity, entity_id, details)
  values (
    'payment_settled',
    'payment_records',
    pr.id::text,
    jsonb_build_object(
      'order_id', o.id,
      'total', o.total_kobo,
      'cash', case when pr.channel = 'jajigo_credit' then 0 else pr.amount_kobo end,
      'credit', o.credit_applied_kobo,
      'payment_channel', pr.channel,
      'commission', comm,
      'net', net
    )
  );
end
$function$;

commit;
