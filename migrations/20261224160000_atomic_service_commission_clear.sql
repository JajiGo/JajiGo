-- Clear provider-collected Services commissions as one audited transaction.
begin;

create or replace function public.clear_service_business_commission(
  p_admin uuid,
  p_business uuid
) returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  business_owner uuid;
  cleared_count bigint;
  cleared_total bigint;
begin
  if p_admin is null or not exists (
    select 1 from public.profiles p where p.id = p_admin and p.role::text = 'admin'
  ) then
    raise exception using message = 'COMMISSION_CLEAR_FORBIDDEN', errcode = '42501';
  end if;

  select b.owner_id into business_owner
  from public.businesses b
  where b.id = p_business and b.marketplace::text = 'services'
  for update;

  if not found then
    raise exception 'commission_business_not_found';
  end if;

  with changed as (
    update public.commission_records cr
    set settled = true
    from public.service_bookings sb
    where sb.id = cr.booking_id
      and sb.business_id = cr.business_id
      and sb.status::text = 'completed'
      and cr.business_id = p_business
      and cr.mode::text = 'provider_collects'
      and not coalesce(cr.settled, false)
      and not coalesce(cr.voided, false)
    returning cr.commission_kobo
  )
  select count(*)::bigint, coalesce(sum(commission_kobo), 0)::bigint
  into cleared_count, cleared_total
  from changed;

  if cleared_count = 0 then
    raise exception 'commission_nothing_owed';
  end if;

  insert into public.financial_audit_log(actor_id,action,entity,entity_id,details)
  values (
    p_admin,'commission_cleared','businesses',p_business::text,
    jsonb_build_object('records',cleared_count,'total_kobo',cleared_total)
  );

  insert into public.notifications(user_id,title,body,kind)
  values (
    business_owner,'Commission cleared',
    'JajiGo received ₦' || to_char(cleared_total::numeric / 100, 'FM999,999,999,990.00') || '. Thank you!',
    'commission'
  );

  return jsonb_build_object('ok',true,'total_kobo',cleared_total,'records',cleared_count);
end
$function$;

revoke all on function public.clear_service_business_commission(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.clear_service_business_commission(uuid, uuid)
  to service_role;

commit;
