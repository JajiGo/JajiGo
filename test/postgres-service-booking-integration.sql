\set ON_ERROR_STOP on

-- Minimal service schema for exercising the production booking migration.
insert into profiles(id) values ('10000000-0000-0000-0000-000000000221')
on conflict do nothing;
insert into businesses(id, owner_id, marketplace, name) values
 ('20000000-0000-0000-0000-000000000221','10000000-0000-0000-0000-000000000221','services','Booking Guard Test')
on conflict do nothing;

create table public.service_listings (
  id uuid primary key,
  business_id uuid not null references public.businesses(id),
  title text not null,
  duration_minutes integer
);

create table public.service_bookings (
  id uuid primary key,
  business_id uuid not null references public.businesses(id),
  service_id uuid references public.service_listings(id),
  scheduled_at timestamptz,
  status text not null
);

insert into public.service_listings(id,business_id,title,duration_minutes) values
 ('30000000-0000-0000-0000-000000000221','20000000-0000-0000-0000-000000000221','One-hour service',60),
 ('30000000-0000-0000-0000-000000000222','20000000-0000-0000-0000-000000000221','Unconfigured service',null);

\i migrations/20261223060000_service_booking_overlap_guard.sql

-- The duration is copied from the listing and is not changed by later edits.
insert into service_bookings(id,business_id,service_id,scheduled_at,status) values
 ('40000000-0000-0000-0000-000000000221','20000000-0000-0000-0000-000000000221','30000000-0000-0000-0000-000000000221','2030-01-01 10:00:00+00','requested');

do $assert_booking_overlap$
begin
  begin
    insert into service_bookings(id,business_id,service_id,scheduled_at,status) values
     ('40000000-0000-0000-0000-000000000222','20000000-0000-0000-0000-000000000221','30000000-0000-0000-0000-000000000221','2030-01-01 10:30:00+00','requested');
    raise exception 'overlapping active booking was accepted';
  exception when exclusion_violation then
    null;
  end;

  -- Half-open intervals allow the next appointment to start exactly at the
  -- previous appointment's end.
  insert into service_bookings(id,business_id,service_id,scheduled_at,status) values
   ('40000000-0000-0000-0000-000000000223','20000000-0000-0000-0000-000000000221','30000000-0000-0000-0000-000000000221','2030-01-01 11:00:00+00','requested');

  -- Terminal bookings release their time.
  insert into service_bookings(id,business_id,service_id,scheduled_at,status) values
   ('40000000-0000-0000-0000-000000000224','20000000-0000-0000-0000-000000000221','30000000-0000-0000-0000-000000000221','2030-01-01 10:30:00+00','cancelled');

  update service_listings set duration_minutes=90
  where id='30000000-0000-0000-0000-000000000221';
  update service_bookings set status='accepted'
  where id='40000000-0000-0000-0000-000000000221';
  if (select duration_minutes_snapshot from service_bookings
      where id='40000000-0000-0000-0000-000000000221') <> 60 then
    raise exception 'booking duration snapshot changed after catalogue edit';
  end if;
  if (select scheduled_end_at from service_bookings
      where id='40000000-0000-0000-0000-000000000221') <> '2030-01-01 11:00:00+00'::timestamptz then
    raise exception 'stored appointment end is incorrect or changed after catalogue edit';
  end if;

  begin
    insert into service_bookings(id,business_id,service_id,scheduled_at,status) values
     ('40000000-0000-0000-0000-000000000225','20000000-0000-0000-0000-000000000221','30000000-0000-0000-0000-000000000222','2030-01-02 10:00:00+00','requested');
    raise exception 'booking without configured duration was accepted';
  exception when raise_exception then
    if sqlerrm <> 'service_duration_required_for_booking' then raise; end if;
  end;
end
$assert_booking_overlap$;


-- Exercise the production service-commission trigger lifecycle as part of the
-- booking integration suite. The production function is SECURITY DEFINER and
-- must remain trigger-callable while direct RPC execution is denied.
alter table public.service_bookings
  add column quoted_price_kobo bigint,
  add column final_price_kobo bigint;

create unique index service_booking_commission_once_test
  on public.commission_records(booking_id);

insert into public.platform_settings(key,value)
values ('commission_percent_services','10'::jsonb)
on conflict (key) do update set value=excluded.value;

create or replace function public.record_service_commission()
returns trigger
language plpgsql
security definer
set search_path = public
as $service_commission$
declare
  gross bigint;
  rate numeric;
  comm bigint;
begin
  if new.status = 'completed' and old.status <> 'completed' then
    gross := coalesce(new.final_price_kobo, new.quoted_price_kobo);
    if gross is null or gross <= 0 then
      insert into financial_audit_log(action,entity,entity_id,details)
      values ('service_completed_without_price','service_bookings',new.id::text,'{}'::jsonb);
      return new;
    end if;

    select coalesce((value #>> '{}')::numeric,10)
      into rate
    from platform_settings
    where key='commission_percent_services';
    rate := coalesce(rate,10);
    comm := round(gross * rate / 100);

    insert into commission_records(
      booking_id,business_id,gross_kobo,rate_percent,
      commission_kobo,net_kobo,mode
    )
    values (
      new.id,new.business_id,gross,rate,
      comm,gross-comm,'provider_collects'
    )
    on conflict (booking_id) do nothing;

    insert into financial_audit_log(action,entity,entity_id,details)
    values (
      'service_commission_recorded',
      'service_bookings',
      new.id::text,
      jsonb_build_object('gross',gross,'commission',comm)
    );
  end if;
  return new;
end
$service_commission$;

create trigger service_bookings_commission
after update of status on public.service_bookings
for each row execute function public.record_service_commission();

revoke all on function public.record_service_commission()
  from public,anon,authenticated,service_role;

insert into service_bookings(
  id,business_id,service_id,scheduled_at,status,quoted_price_kobo
) values (
  '40000000-0000-0000-0000-000000000226',
  '20000000-0000-0000-0000-000000000221',
  '30000000-0000-0000-0000-000000000221',
  '2030-01-02 10:00:00+00',
  'in_progress',
  10000
);

do $service_commission_acl$
begin
  if has_function_privilege('anon','public.record_service_commission()','EXECUTE')
     or has_function_privilege('authenticated','public.record_service_commission()','EXECUTE')
     or has_function_privilege('service_role','public.record_service_commission()','EXECUTE') then
    raise exception 'service commission trigger function is directly executable';
  end if;
end
$service_commission_acl$;

-- The minimal local fixture does not inherit Supabase's hosted service_role
-- table grants. Recreate that backend access explicitly; the migration under
-- test intentionally revokes table privileges only from public/anon/authenticated.
grant all privileges on all tables in schema public to service_role;

-- The service role cannot call the trigger function as an RPC, but a legitimate
-- booking status update still invokes it through PostgreSQL's trigger system.
set role service_role;
update public.service_bookings
set status='completed',final_price_kobo=12000
where id='40000000-0000-0000-0000-000000000226';
reset role;

do $service_commission_result$
begin
  if (select count(*) from public.commission_records
      where booking_id='40000000-0000-0000-0000-000000000226') <> 1 then
    raise exception 'completed service booking did not create exactly one commission';
  end if;

  if not exists (
    select 1 from public.commission_records
    where booking_id='40000000-0000-0000-0000-000000000226'
      and business_id='20000000-0000-0000-0000-000000000221'
      and gross_kobo=12000
      and rate_percent=10
      and commission_kobo=1200
      and net_kobo=10800
      and mode='provider_collects'
  ) then
    raise exception 'service commission amount, business ownership or collection mode is incorrect';
  end if;

  if (select count(*) from public.financial_audit_log
      where action='service_commission_recorded'
        and entity='service_bookings'
        and entity_id='40000000-0000-0000-0000-000000000226') <> 1 then
    raise exception 'service commission audit event missing or duplicated';
  end if;
end
$service_commission_result$;

-- Repeated completion updates must not create another commission or audit event.
set role service_role;
update public.service_bookings
set status='completed',final_price_kobo=13000
where id='40000000-0000-0000-0000-000000000226';
reset role;

do $service_commission_idempotency$
begin
  if (select count(*) from public.commission_records
      where booking_id='40000000-0000-0000-0000-000000000226') <> 1
     or (select count(*) from public.financial_audit_log
         where action='service_commission_recorded'
           and entity='service_bookings'
           and entity_id='40000000-0000-0000-0000-000000000226') <> 1 then
    raise exception 'repeated completion update duplicated service commission evidence';
  end if;
end
$service_commission_idempotency$;

insert into service_bookings(
  id,business_id,service_id,scheduled_at,status
) values (
  '40000000-0000-0000-0000-000000000227',
  '20000000-0000-0000-0000-000000000221',
  '30000000-0000-0000-0000-000000000221',
  '2030-01-03 10:00:00+00',
  'in_progress'
);

set role service_role;
update public.service_bookings
set status='completed'
where id='40000000-0000-0000-0000-000000000227';
reset role;

do $service_commission_missing_price$
begin
  if exists (
    select 1 from public.commission_records
    where booking_id='40000000-0000-0000-0000-000000000227'
  ) then
    raise exception 'service commission was fabricated for a booking without a price';
  end if;
  if not exists (
    select 1 from public.financial_audit_log
    where action='service_completed_without_price'
      and entity='service_bookings'
      and entity_id='40000000-0000-0000-0000-000000000227'
  ) then
    raise exception 'missing-price service completion was not audited';
  end if;
end
$service_commission_missing_price$;
