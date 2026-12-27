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
