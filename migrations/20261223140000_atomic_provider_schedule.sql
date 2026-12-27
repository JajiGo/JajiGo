-- Replace a provider's weekly availability and days off atomically.
-- The API resolves and authorizes the business before invoking this service-role RPC.
begin;

create or replace function public.save_provider_schedule(
  p_business_id uuid,
  p_days jsonb,
  p_days_off date[]
) returns void
language plpgsql
security definer
set search_path = public
as $function$
begin
  if p_business_id is null or coalesce(jsonb_typeof(p_days), 'null') <> 'array' then
    raise exception 'invalid_provider_schedule';
  end if;

  if not exists (select 1 from public.businesses where id = p_business_id) then
    raise exception 'provider_business_not_found';
  end if;

  delete from public.provider_availability pa
  where pa.business_id = p_business_id
    and not exists (
      select 1
      from jsonb_to_recordset(p_days) as d(weekday integer)
      where d.weekday = pa.weekday
    );

  insert into public.provider_availability (business_id, weekday, start_time, end_time)
  select p_business_id, d.weekday, d.start_time, d.end_time
  from jsonb_to_recordset(p_days) as d(
    weekday integer,
    start_time time,
    end_time time
  )
  on conflict (business_id, weekday)
  do update set start_time = excluded.start_time, end_time = excluded.end_time;

  delete from public.provider_days_off
  where business_id = p_business_id
    and not (day = any(coalesce(p_days_off, '{}'::date[])));

  insert into public.provider_days_off (business_id, day)
  select p_business_id, distinct_days.day
  from (
    select distinct unnest(coalesce(p_days_off, '{}'::date[])) as day
  ) as distinct_days
  on conflict (business_id, day) do nothing;
end
$function$;

revoke all on function public.save_provider_schedule(uuid, jsonb, date[])
  from public, anon, authenticated;
grant execute on function public.save_provider_schedule(uuid, jsonb, date[])
  to service_role;

commit;
