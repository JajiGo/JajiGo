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
  values (w, p_amount, p_bank_name, null, p_acct, p_acct_name)
  returning id into wid;

  insert into wallet_transactions (wallet_id, kind, amount_kobo, note)
  values (w, 'withdrawal', -p_amount, 'Withdrawal request');

  insert into financial_audit_log (actor_id, action, entity, entity_id, details)
  values (p_user, 'seller_withdrawal_requested', 'withdrawal_requests', wid::text,
          jsonb_build_object('amount', p_amount, 'business', p_business_id));

  return wid;
end
$function$;

-- These SECURITY DEFINER functions must only be callable by the trusted
-- server-side service role, never directly by public browser clients.
revoke all on function public.request_seller_withdrawal(uuid, bigint, text, text, text)
  from public, anon, authenticated;
revoke all on function public.request_seller_withdrawal_for_business(uuid, uuid, bigint, text, text, text)
  from public, anon, authenticated;
grant execute on function public.request_seller_withdrawal_for_business(uuid, uuid, bigint, text, text, text)
  to service_role;

commit;
