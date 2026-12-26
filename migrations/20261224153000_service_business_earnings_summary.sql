-- Aggregate provider earnings and booking counts without the Supabase
-- REST row cap. Scope the report to the verified owner and Services business.
begin;

create or replace function public.get_service_business_earnings_summary(
  p_owner uuid,
  p_business uuid
) returns table (
  jobs_completed bigint,
  jobs_open bigint,
  total_earned_kobo bigint,
  commission_owed_kobo bigint,
  commission_cleared_kobo bigint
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
      and b.marketplace::text = 'services'
  ) then
    raise exception using message = 'SERVICE_EARNINGS_FORBIDDEN', errcode = '42501';
  end if;

  return query
  select
    (select count(*) from public.service_bookings sb
      where sb.business_id = p_business and sb.status::text = 'completed')::bigint,
    (select count(*) from public.service_bookings sb
      where sb.business_id = p_business
        and sb.status::text in ('requested','quoted','accepted','provider_on_the_way','in_progress'))::bigint,
    coalesce(sum(cr.gross_kobo), 0)::bigint,
    coalesce(sum(cr.commission_kobo) filter (
      where cr.mode::text = 'provider_collects'
        and not coalesce(cr.settled, false)
    ), 0)::bigint,
    coalesce(sum(cr.commission_kobo) filter (
      where cr.mode::text = 'provider_collects'
        and coalesce(cr.settled, false)
    ), 0)::bigint
  from public.commission_records cr
  join public.service_bookings sb
    on sb.id = cr.booking_id
   and sb.business_id = cr.business_id
   and sb.status::text = 'completed'
  where cr.business_id = p_business
    and cr.booking_id is not null
    and not coalesce(cr.voided, false);
end
$function$;

revoke all on function public.get_service_business_earnings_summary(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.get_service_business_earnings_summary(uuid, uuid)
  to service_role;

commit;
