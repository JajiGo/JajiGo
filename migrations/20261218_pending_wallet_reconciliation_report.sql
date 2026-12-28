-- Read-only reconciliation of provider pending balances against unsettled
-- JajiGo-collected commission records. This reports drift; it never repairs balances.

begin;

create or replace function public.get_pending_wallet_reconciliation(p_admin uuid)
returns table (
  business_id uuid,
  business_name text,
  owner_id uuid,
  wallet_id uuid,
  actual_pending_kobo bigint,
  expected_pending_kobo bigint,
  variance_kobo bigint,
  issue text
)
language plpgsql
security definer
set search_path = public
as $function$
begin
  if p_admin is null or not exists (
    select 1 from profiles p
    where p.id = p_admin
      and p.role::text = 'admin'
      and coalesce(p.is_active, false)
  ) then
    raise exception using message = 'WALLET_RECONCILIATION_FORBIDDEN', errcode = '42501';
  end if;

  return query
  with expected as (
    select
      cr.business_id,
      coalesce(sum(cr.net_kobo), 0)::bigint as expected_pending_kobo
    from commission_records cr
    where cr.mode::text = 'jajigo_collects'
      and not coalesce(cr.settled, false)
      and not coalesce(cr.voided, false)
    group by cr.business_id
  )
  select
    b.id as business_id,
    b.name as business_name,
    b.owner_id,
    wa.id as wallet_id,
    coalesce(wa.pending_kobo, 0)::bigint as actual_pending_kobo,
    coalesce(e.expected_pending_kobo, 0)::bigint as expected_pending_kobo,
    (coalesce(wa.pending_kobo, 0) - coalesce(e.expected_pending_kobo, 0))::bigint as variance_kobo,
    case when wa.id is null then 'missing_business_wallet' else 'pending_balance_mismatch' end as issue
  from businesses b
  left join wallet_accounts wa
    on wa.business_id = b.id
   and wa.owner_id = b.owner_id
  left join expected e on e.business_id = b.id
  where coalesce(wa.pending_kobo, 0) <> coalesce(e.expected_pending_kobo, 0)

  union all

  -- Ownership changes must not leave pending funds stranded in a wallet
  -- that belongs to a former owner of the same business.
  select
    b.id as business_id,
    b.name as business_name,
    b.owner_id,
    wa.id as wallet_id,
    wa.pending_kobo::bigint as actual_pending_kobo,
    0::bigint as expected_pending_kobo,
    wa.pending_kobo::bigint as variance_kobo,
    'wallet_owner_mismatch'::text as issue
  from businesses b
  join wallet_accounts wa on wa.business_id = b.id
  where wa.owner_id <> b.owner_id
    and wa.pending_kobo <> 0
  order by 2, 1, 8;
end
$function$;

revoke all on function public.get_pending_wallet_reconciliation(uuid)
  from public, anon, authenticated;
grant execute on function public.get_pending_wallet_reconciliation(uuid)
  to service_role;

commit;
