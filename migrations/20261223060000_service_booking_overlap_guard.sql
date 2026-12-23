-- Prevent overlapping appointments for the same service provider.
-- Duration is snapshotted when a booking is created so later catalogue edits
-- cannot silently change an already-booked appointment.
begin;

create extension if not exists btree_gist;

alter table public.service_bookings
  add column if not exists duration_minutes_snapshot integer,
  add column if not exists scheduled_end_at timestamptz;

-- Backfill from the service definition. Do not guess a duration for legacy
-- bookings: an unknown duration makes overlap protection mathematically unsafe.
update public.service_bookings b
set duration_minutes_snapshot = s.duration_minutes
from public.service_listings s
where s.id = b.service_id
  and b.duration_minutes_snapshot is null;

do $booking_duration_backfill_guard$
declare missing_count bigint;
begin
  select count(*) into missing_count
  from public.service_bookings
  where duration_minutes_snapshot is null
     or duration_minutes_snapshot < 5
     or duration_minutes_snapshot > 1440;

  if missing_count > 0 then
    raise exception
      'Cannot enable appointment overlap protection: % existing booking(s) have no valid service duration. Set service_listings.duration_minutes (5..1440) and resolve orphaned bookings, then rerun this migration.',
      missing_count;
  end if;
end
$booking_duration_backfill_guard$;

alter table public.service_bookings
  alter column duration_minutes_snapshot set not null;

-- Materialize the appointment end once. Adding an interval to timestamptz is
-- timezone-sensitive and therefore cannot appear in an immutable index expression.
update public.service_bookings
set scheduled_end_at = scheduled_at + make_interval(mins => duration_minutes_snapshot)
where scheduled_at is not null
  and scheduled_end_at is null;

alter table public.service_bookings
  add constraint service_bookings_duration_snapshot_range
  check (duration_minutes_snapshot between 5 and 1440);

create or replace function public.set_service_booking_duration_snapshot()
returns trigger
language plpgsql
set search_path = public
as $booking_duration_snapshot$
declare service_duration integer;
begin
  if tg_op = 'INSERT' then
    if new.service_id is null then
      raise exception 'service_booking_requires_service_id';
    end if;

    select duration_minutes
      into service_duration
    from public.service_listings
    where id = new.service_id;

    if service_duration is null
       or service_duration < 5
       or service_duration > 1440 then
      raise exception 'service_duration_required_for_booking';
    end if;

    new.duration_minutes_snapshot := service_duration;
  elsif new.service_id is distinct from old.service_id then
    if new.service_id is null then
      raise exception 'service_booking_requires_service_id';
    end if;

    select duration_minutes
      into service_duration
    from public.service_listings
    where id = new.service_id;

    if service_duration is null
       or service_duration < 5
       or service_duration > 1440 then
      raise exception 'service_duration_required_for_booking';
    end if;

    new.duration_minutes_snapshot := service_duration;
  else
    -- Preserve the original duration even if a privileged caller attempts
    -- to rewrite the snapshot independently of the service selection.
    new.duration_minutes_snapshot := old.duration_minutes_snapshot;
  end if;

  if new.scheduled_at is null then
    new.scheduled_end_at := null;
  else
    new.scheduled_end_at := new.scheduled_at
      + make_interval(mins => new.duration_minutes_snapshot);
  end if;

  return new;
end
$booking_duration_snapshot$;

create trigger service_bookings_set_duration_snapshot
before insert or update
on public.service_bookings
for each row
execute function public.set_service_booking_duration_snapshot();

revoke execute on function public.set_service_booking_duration_snapshot()
  from public, anon, authenticated;

-- Fail with a clear diagnostic before PostgreSQL creates the exclusion
-- constraint if historical active appointments already overlap.
do $booking_overlap_preflight$
declare conflicting_a uuid; conflicting_b uuid;
begin
  select a.id, b.id
    into conflicting_a, conflicting_b
  from public.service_bookings a
  join public.service_bookings b
    on b.business_id = a.business_id
   and b.id > a.id
   and b.scheduled_at is not null
   and b.status::text in (
     'requested','quoted','accepted','provider_on_the_way','in_progress','scheduled'
   )
   and tstzrange(b.scheduled_at, b.scheduled_end_at, '[)')
       && tstzrange(a.scheduled_at, a.scheduled_end_at, '[)')
  where a.scheduled_at is not null
    and a.status::text in (
      'requested','quoted','accepted','provider_on_the_way','in_progress','scheduled'
    )
  limit 1;

  if conflicting_a is not null then
    raise exception
      'Cannot enable appointment overlap protection: active bookings % and % overlap for the same provider. Resolve the existing schedule before rerunning.',
      conflicting_a, conflicting_b;
  end if;
end
$booking_overlap_preflight$;

alter table public.service_bookings
  add constraint service_bookings_no_active_time_overlap
  exclude using gist (
    business_id with =,
    tstzrange(scheduled_at, scheduled_end_at, '[)') with &&
  )
  where (
    scheduled_at is not null
    and status::text in (
      'requested','quoted','accepted','provider_on_the_way','in_progress','scheduled'
    )
  );

commit;
