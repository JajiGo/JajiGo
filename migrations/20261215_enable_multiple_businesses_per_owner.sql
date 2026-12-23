-- JajiGo multi-business migration.
-- IMPORTANT: apply only after all provider-facing API routes have been deployed
-- with authenticated business_id ownership checks and the release is smoke-tested.
-- A verified backup must exist before execution.
--
-- The two owner uniqueness rules are table constraints backed by indexes.
-- Remove only those constraints; all business IDs, foreign keys, primary keys,
-- public IDs, orders, bookings, wallets and reviews are preserved.
begin;

-- These two indexes back UNIQUE constraints, so drop the constraints
-- through ALTER TABLE (DROP INDEX would fail with "constraint requires it").
alter table public.businesses
  drop constraint if exists one_business_per_owner,
  drop constraint if exists businesses_owner_id_marketplace_key;

-- Keep owner/marketplace lookups efficient after removing the uniqueness rule.
create index if not exists businesses_owner_id_marketplace_idx
  on public.businesses (owner_id, marketplace);

-- Seller withdrawals must name the exact business. The legacy RPC selected
-- a business only by owner_id + marketplace, which becomes ambiguous after
-- multiple businesses are allowed.
create or replace function public.request_seller_withdrawal_for_business(
  p_user uuid,
  p_business_id uuid,
  p_amount bigint,
  p_bank_name text,
  p_bank_code text,
  p_acct text,
  p_acct_name text
) returns uuid
language plpgsql
security definer
set search_path = public
as $function$
declare
  b businesses;
  w uuid;
  minw bigint;
  avail bigint;
  pend int;
  wid uuid;
begin
  select * into b
  from businesses
  where id = p_business_id
    and owner_id = p_user
    and marketplace = 'shopping'
  for share;

  if not found or b.verification <> 'approved' then
    raise exception 'no_approved_shop';
  end if;

  select coalesce((value #>> '{}')::bigint, 50000)
    into minw from platform_settings where key = 'min_withdrawal_kobo';
  minw := coalesce(minw, 50000);
  if p_amount < minw then raise exception 'min_withdrawal'; end if;

  select id into w
  from wallet_accounts
  where owner_id = p_user and business_id = p_business_id
  for update;

  if w is null then raise exception 'insufficient_balance'; end if;

  select available_kobo into avail from wallet_accounts where id = w;
  if avail < p_amount then raise exception 'insufficient_balance'; end if;

  select count(*) into pend
  from withdrawal_requests where wallet_id = w and status = 'pending';
  if pend >= 3 then raise exception 'too_many_pending'; end if;

  update wallet_accounts
  set available_kobo = available_kobo - p_amount
  where id = w;

  insert into withdrawal_requests
    (wallet_id, amount_kobo, bank_name, bank_code, account_number, account_name)
  values (w, p_amount, p_bank_name, p_bank_code, p_acct, p_acct_name)
  returning id into wid;

  insert into wallet_transactions (wallet_id, kind, amount_kobo, note)
  values (w, 'withdrawal', -p_amount, 'Withdrawal request');

  insert into financial_audit_log (actor_id, action, entity, entity_id, details)
  values (p_user, 'seller_withdrawal_requested', 'withdrawal_requests', wid::text,
          jsonb_build_object('amount', p_amount, 'business', p_business_id));

  return wid;
end
$function$;

-- Keep admin rejection atomic and auditable. The row lock makes retries
-- single-winner; marking a payout paid requires verified Paystack evidence.
create or replace function public.decide_withdrawal(
  p_id uuid,
  p_admin uuid,
  p_action text,
  p_note text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  wr withdrawal_requests;
  owner uuid;
  business uuid;
begin
  if p_action not in ('paid', 'reject') then
    raise exception 'bad action';
  end if;
  if p_admin is null then
    raise exception 'admin_required';
  end if;

  select * into wr
  from withdrawal_requests
  where id = p_id
  for update;
  if not found then raise exception 'not found'; end if;
  if wr.status <> 'pending' then raise exception 'already_decided'; end if;

  select owner_id, business_id into owner, business
  from wallet_accounts
  where id = wr.wallet_id;
  if owner is null then raise exception 'wallet_not_found'; end if;

  -- Never mark a bank payout paid from an admin click alone. The Paystack
  -- verification state machine is the only permitted completion path.
  if p_action = 'paid' then
    raise exception 'payout_transfer_required';
  end if;

  update withdrawal_requests
  set status = 'rejected', admin_note = p_note
  where id = p_id and status = 'pending';
  if not found then raise exception 'already_decided'; end if;
  update wallet_accounts
  set available_kobo = available_kobo + wr.amount_kobo
  where id = wr.wallet_id;
  insert into wallet_transactions (wallet_id, kind, amount_kobo, note)
  values (wr.wallet_id, 'adjustment', wr.amount_kobo, 'Withdrawal rejected, money returned');
  insert into notifications (user_id, title, body, kind)
  values (owner, 'Withdrawal rejected', coalesce(p_note, 'Your money is back in your JajiGo Wallet.'), 'withdrawal');

  insert into financial_audit_log (actor_id, action, entity, entity_id, details)
  values (
    p_admin,
    'withdrawal_' || p_action,
    'withdrawal_requests',
    p_id::text,
    jsonb_build_object('note', p_note, 'amount_kobo', wr.amount_kobo,
                       'wallet_id', wr.wallet_id, 'business_id', business)
  );
  return jsonb_build_object('status', p_action, 'withdrawal_id', p_id);
end
$function$;

-- These SECURITY DEFINER functions must only be callable by the trusted
-- server-side service role, never directly by public browser clients.
revoke all on function public.request_seller_withdrawal(uuid, bigint, text, text, text)
  from public, anon, authenticated, service_role;

-- The legacy server can still create customer withdrawal reservations, but
-- manual admin "paid" is being removed before verified Paystack transfers are
-- enabled. Fail closed so old app instances cannot reserve more customer funds
-- during the migration/deployment window. Re-enable only in a separately
-- approved payout release after the new server is deployed.
revoke all on function public.request_withdrawal(uuid, bigint, text, text, text, text)
  from public, anon, authenticated, service_role;
revoke all on function public.decide_withdrawal(uuid, uuid, text, text)
  from public, anon, authenticated;
grant execute on function public.decide_withdrawal(uuid, uuid, text, text)
  to service_role;
revoke all on function public.request_seller_withdrawal_for_business(uuid, uuid, bigint, text, text, text, text)
  from public, anon, authenticated;
grant execute on function public.request_seller_withdrawal_for_business(uuid, uuid, bigint, text, text, text, text)
  to service_role;


-- Multi-business safety: release earnings only into the wallet belonging to
-- the business's CURRENT owner. A lookup by business_id alone is ambiguous
-- after ownership changes because historical wallets are intentionally kept.
create or replace function public.release_order_earnings()
returns trigger
language plpgsql
security definer
set search_path = public
as $function$
declare
  cr public.commission_records;
  w uuid;
  rate numeric;
  comm bigint;
  pmode text;
begin
  if new.status in ('delivered','completed')
     and old.status not in ('delivered','completed') then
    select * into cr
    from public.commission_records
    where order_id = new.id
    for update;

    if found then
      if cr.mode::text = 'jajigo_collects' and not coalesce(cr.settled,false)
         and not coalesce(cr.voided,false) then
        select wa.id into w
        from public.wallet_accounts wa
        join public.businesses b
          on b.id = cr.business_id
         and b.owner_id = wa.owner_id
        where wa.business_id = cr.business_id
        for update of wa;

        if w is null then
          raise exception 'current_business_wallet_not_found';
        end if;

        update public.wallet_accounts
        set pending_kobo = pending_kobo - cr.net_kobo,
            available_kobo = available_kobo + cr.net_kobo
        where id = w
          and pending_kobo >= cr.net_kobo;

        if not found then
          raise exception 'business_pending_balance_insufficient';
        end if;

        insert into public.wallet_transactions
          (wallet_id,payment_id,kind,amount_kobo,note)
        values (w,cr.payment_id,'earning_released',cr.net_kobo,'Order delivered');

        update public.commission_records
        set settled = true
        where id = cr.id and not settled;

        if not found then
          raise exception 'commission_already_settled';
        end if;

        insert into public.financial_audit_log(action,entity,entity_id,details)
        values ('earnings_released','orders',new.id::text,
          jsonb_build_object('net',cr.net_kobo,'business_id',cr.business_id,'wallet_id',w));
      end if;
    else
      select coalesce(value #>> '{}','jajigo_collects')
      into pmode from public.platform_settings
      where key = 'payment_mode_shopping';

      if pmode = 'provider_collects' then
        select coalesce((value #>> '{}')::numeric,10)
        into rate from public.platform_settings
        where key = 'commission_percent_shopping';
        rate := coalesce(rate,10);
        comm := round(new.subtotal_kobo * rate / 100);

        insert into public.commission_records
          (order_id,business_id,gross_kobo,rate_percent,commission_kobo,net_kobo,mode)
        values (new.id,new.business_id,new.total_kobo,rate,comm,new.total_kobo-comm,'provider_collects')
        on conflict (order_id) do nothing;
      else
        insert into public.financial_audit_log(action,entity,entity_id,details)
        values ('delivered_without_payment','orders',new.id::text,
          jsonb_build_object('total',new.total_kobo));
      end if;
    end if;
  end if;
  return new;
end
$function$;

commit;
