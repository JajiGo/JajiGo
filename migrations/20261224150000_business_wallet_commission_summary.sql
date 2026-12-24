-- Aggregate seller wallet commission totals in PostgreSQL so the dashboard
-- is not silently capped by the Supabase REST row limit. Voided sales are
-- excluded from sales and commission totals.
begin;

create or replace function public.get_business_wallet_commission_summary(
  p_owner uuid,
  p_business uuid
) returns table (
  total_sales_kobo bigint,
  commission_paid_kobo bigint,
  commission_owed_kobo bigint
)
language plpgsql
security definer
set search_path = public
as $function$
begin
  if p_owner is null or p_business is null or not exists (
    select 1
    from public.businesses b
    where b.id = p_business
      and b.owner_id = p_owner
      and b.marketplace::text = 'shopping'
  ) then
    raise exception using message = 'BUSINESS_WALLET_FORBIDDEN', errcode = '42501';
  end if;

  return query
  select
    coalesce(sum(cr.gross_kobo), 0)::bigint,
    coalesce(sum(cr.commission_kobo) filter (
      where cr.mode::text = 'jajigo_collects'
         or (cr.mode::text = 'provider_collects' and coalesce(cr.settled, false))
    ), 0)::bigint,
    coalesce(sum(cr.commission_kobo) filter (
      where cr.mode::text = 'provider_collects'
        and not coalesce(cr.settled, false)
    ), 0)::bigint
  from public.commission_records cr
  where cr.business_id = p_business
    and not coalesce(cr.voided, false);
end
$function$;

revoke all on function public.get_business_wallet_commission_summary(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.get_business_wallet_commission_summary(uuid, uuid)
  to service_role;

commit;
