-- Require a Paystack bank code for new seller withdrawal requests.
-- The legacy six-argument RPC stored bank_code=NULL, which cannot be used
-- safely to resolve a beneficiary or create a transfer recipient.

begin;

-- Remove the legacy owner-only RPC from every API role. It selects a shop
-- ambiguously and cannot persist the verified bank code.
do $legacy_rpc$
begin
  if to_regprocedure('public.request_seller_withdrawal(uuid,bigint,text,text,text)') is not null then
    execute 'revoke all on function public.request_seller_withdrawal(uuid,bigint,text,text,text) from public,anon,authenticated,service_role';
  end if;
end
$legacy_rpc$;

drop function if exists public.request_seller_withdrawal_for_business(
  uuid,uuid,bigint,text,text,text
);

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
  b public.businesses;
  w uuid;
  minw bigint;
  avail bigint;
  pend integer;
  wid uuid;
begin
  if p_user is null or p_business_id is null then raise exception 'owner_required'; end if;
  if p_amount is null or p_amount <= 0 or nullif(btrim(p_bank_name),'') is null
     or nullif(btrim(p_bank_code),'') is null or p_acct is null
     or p_acct !~ '^[0-9]{10}
    raise exception 'bank_details_incomplete';
  end if;

  select * into b
  from public.businesses
  where id=p_business_id and owner_id=p_user and marketplace='shopping'
  for share;
  if not found or b.verification <> 'approved' then raise exception 'no_approved_shop'; end if;

  select coalesce((value #>> '{}')::bigint,50000)
  into minw from public.platform_settings where key='min_withdrawal_kobo';
  minw := coalesce(minw,50000);
  if p_amount < minw then raise exception 'min_withdrawal'; end if;

  select id into w
  from public.wallet_accounts
  where owner_id=p_user and business_id=p_business_id
  for update;
  if w is null then raise exception 'insufficient_balance'; end if;

  select available_kobo into avail from public.wallet_accounts where id=w;
  if avail < p_amount then raise exception 'insufficient_balance'; end if;

  select count(*) into pend
  from public.withdrawal_requests
  where wallet_id=w and status='pending';
  if pend >= 3 then raise exception 'too_many_pending'; end if;

  update public.wallet_accounts
  set available_kobo=available_kobo-p_amount
  where id=w;

  insert into public.withdrawal_requests(
    wallet_id,amount_kobo,bank_name,bank_code,account_number,account_name
  ) values (
    w,p_amount,btrim(p_bank_name),btrim(p_bank_code),p_acct,btrim(p_acct_name)
  ) returning id into wid;

  insert into public.wallet_transactions(wallet_id,kind,amount_kobo,note)
  values(w,'withdrawal',-p_amount,'Withdrawal request');

  insert into public.financial_audit_log(actor_id,action,entity,entity_id,details)
  values(
    p_user,'seller_withdrawal_requested','withdrawal_requests',wid::text,
    jsonb_build_object('amount_kobo',p_amount,'business_id',p_business_id,'bank_code',p_bank_code)
  );

  return wid;
end
$function$;

revoke all on function public.request_seller_withdrawal_for_business(
  uuid,uuid,bigint,text,text,text,text
) from public,anon,authenticated;
grant execute on function public.request_seller_withdrawal_for_business(
  uuid,uuid,bigint,text,text,text,text
) to service_role;

commit;
 or nullif(btrim(p_acct_name),'') is null then
    raise exception 'bank_details_incomplete';
  end if;

  select * into b
  from public.businesses
  where id=p_business_id and owner_id=p_user and marketplace='shopping'
  for share;
  if not found or b.verification <> 'approved' then raise exception 'no_approved_shop'; end if;

  select coalesce((value #>> '{}')::bigint,50000)
  into minw from public.platform_settings where key='min_withdrawal_kobo';
  minw := coalesce(minw,50000);
  if p_amount < minw then raise exception 'min_withdrawal'; end if;

  select id into w
  from public.wallet_accounts
  where owner_id=p_user and business_id=p_business_id
  for update;
  if w is null then raise exception 'insufficient_balance'; end if;

  select available_kobo into avail from public.wallet_accounts where id=w;
  if avail < p_amount then raise exception 'insufficient_balance'; end if;

  select count(*) into pend
  from public.withdrawal_requests
  where wallet_id=w and status='pending';
  if pend >= 3 then raise exception 'too_many_pending'; end if;

  update public.wallet_accounts
  set available_kobo=available_kobo-p_amount
  where id=w;

  insert into public.withdrawal_requests(
    wallet_id,amount_kobo,bank_name,bank_code,account_number,account_name
  ) values (
    w,p_amount,btrim(p_bank_name),btrim(p_bank_code),p_acct,btrim(p_acct_name)
  ) returning id into wid;

  insert into public.wallet_transactions(wallet_id,kind,amount_kobo,note)
  values(w,'withdrawal',-p_amount,'Withdrawal request');

  insert into public.financial_audit_log(actor_id,action,entity,entity_id,details)
  values(
    p_user,'seller_withdrawal_requested','withdrawal_requests',wid::text,
    jsonb_build_object('amount_kobo',p_amount,'business_id',p_business_id,'bank_code',p_bank_code)
  );

  return wid;
end
$function$;

revoke all on function public.request_seller_withdrawal_for_business(
  uuid,uuid,bigint,text,text,text,text
) from public,anon,authenticated;
grant execute on function public.request_seller_withdrawal_for_business(
  uuid,uuid,bigint,text,text,text,text
) to service_role;

commit;
