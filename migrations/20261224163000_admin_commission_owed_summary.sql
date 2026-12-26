-- Complete admin commission-owed report; avoid REST row caps and partial totals.
begin;

create or replace function public.get_admin_commission_owed_summary(p_admin uuid)
returns table (
  business_id uuid,
  name text,
  marketplace text,
  phone text,
  owed_kobo bigint,
  jobs bigint
)
language plpgsql
security definer
set search_path = public
as $function$
begin
  if p_admin is null or not exists (
    select 1 from public.profiles p where p.id = p_admin and p.role::text = 'admin'
  ) then
    raise exception using message = 'COMMISSION_REPORT_FORBIDDEN', errcode = '42501';
  end if;

  return query
  select cr.business_id, b.name::text, b.marketplace::text, null::text,
    coalesce(sum(cr.commission_kobo),0)::bigint,
    count(*)::bigint
  from public.commission_records cr
  join public.businesses b on b.id = cr.business_id
  where cr.mode::text = 'provider_collects'
    and not coalesce(cr.settled,false)
    and not coalesce(cr.voided,false)
    and (
      b.marketplace::text <> 'services'
      or exists (
        select 1 from public.service_bookings sb
        where sb.id = cr.booking_id
          and sb.business_id = cr.business_id
          and sb.status::text = 'completed'
      )
    )
  group by cr.business_id,b.name,b.marketplace
  order by sum(cr.commission_kobo) desc, cr.business_id;
end
$function$;

revoke all on function public.get_admin_commission_owed_summary(uuid)
  from public, anon, authenticated;
grant execute on function public.get_admin_commission_owed_summary(uuid)
  to service_role;

commit;
