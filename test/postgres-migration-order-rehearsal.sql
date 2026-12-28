\set ON_ERROR_STOP on

-- Clean-database rehearsal of every candidate migration exactly once, in the
-- proposed version-map order. This is deliberately separate from the richer
-- integration suite, whose fixtures and assertions are interleaved.
\i test/fixtures/postgres-shopping-schema.sql

-- Historical production baseline: these two SECURITY DEFINER helpers exist
-- before the ACL-restriction migration. Model their actual policy semantics
-- here; the following migrations must harden and relocate them safely.
create function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, auth, public
as $legacy_is_admin$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'admin' and is_active
  );
$legacy_is_admin$;

create function public.owns_business(b uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, auth, public
as $legacy_owns_business$
  select exists (
    select 1 from public.businesses
    where id = b and owner_id = auth.uid()
  );
$legacy_owns_business$;

-- The service-booking migration is part of the 26-file release set, while the
-- shopping fixture intentionally omits service tables. Create only its base
-- pre-migration shape here and seed one legacy booking for its backfill.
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

insert into public.profiles(id, role) values
 ('10000000-0000-0000-0000-000000000901','customer');
insert into public.businesses(id,owner_id,marketplace,name) values
 ('20000000-0000-0000-0000-000000000901',
  '10000000-0000-0000-0000-000000000901','services','Migration rehearsal provider');
insert into public.service_listings(id,business_id,title,duration_minutes) values
 ('30000000-0000-0000-0000-000000000901',
  '20000000-0000-0000-0000-000000000901','Rehearsal service',60);
insert into public.service_bookings(id,business_id,service_id,scheduled_at,status) values
 ('40000000-0000-0000-0000-000000000901',
  '20000000-0000-0000-0000-000000000901',
  '30000000-0000-0000-0000-000000000901',
  '2030-01-01 10:00:00+00','requested');

-- The first candidate migration hardens two legacy withdrawal RPCs that
-- are supplied by the historical production baseline (not by this candidate
-- set). Stub their signatures here so the clean fixture models that baseline.
create function public.request_seller_withdrawal(
  uuid, bigint, text, text, text
) returns uuid language sql as $legacy_seller_withdrawal$
  select gen_random_uuid()
$legacy_seller_withdrawal$;
create function public.request_withdrawal(
  uuid, bigint, text, text, text, text
) returns uuid language sql as $legacy_withdrawal$
  select gen_random_uuid()
$legacy_withdrawal$;

-- Simulate the two hosted object owners' pre-hardening default ACLs.
do $owner_roles$
begin
  -- The CI container is initialized with jajigo as its bootstrap superuser,
  -- not postgres. Create the hosted owner role so its default ACLs can be
  -- rehearsed without changing the migration SQL.
  if not exists (select 1 from pg_roles where rolname='postgres') then
    create role postgres superuser nologin;
  end if;
  if not exists (select 1 from pg_roles where rolname='supabase_admin') then
    create role supabase_admin nologin;
  end if;
end
$owner_roles$;

alter default privileges for role postgres in schema public
  grant all on tables to public, anon, authenticated;
alter default privileges for role postgres in schema public
  grant all on sequences to public, anon, authenticated;
alter default privileges for role postgres in schema public
  grant execute on functions to public, anon, authenticated;
alter default privileges for role postgres
  grant execute on functions to public;

alter default privileges for role supabase_admin in schema public
  grant all on tables to public, anon, authenticated;
alter default privileges for role supabase_admin in schema public
  grant all on sequences to public, anon, authenticated;
alter default privileges for role supabase_admin in schema public
  grant execute on functions to public, anon, authenticated;
alter default privileges for role supabase_admin
  grant execute on functions to public;

-- 26 candidate migrations, each exactly once, in proposed manifest order.
\i migrations/20261215_enable_multiple_businesses_per_owner.sql
\i migrations/20261215_fix_payment_settlement_lock_order.sql
\i migrations/20261215_restrict_trigger_function_execution.sql
\i migrations/20261216_atomic_shopping_checkout.sql
\i migrations/20261216_atomic_shopping_checkout_credit.sql
\i migrations/20261216_cancel_shopping_order_atomic.sql
\i migrations/20261216_guard_paid_order_refund_reversal.sql
\i migrations/20261216_harden_admin_withdrawal_decisions.sql
\i migrations/20261217_paystack_withdrawal_state_machine.sql
\i migrations/20261217_verified_withdrawal_bank_details.sql
\i migrations/20261218_pending_wallet_reconciliation_report.sql
\i migrations/20261218_refund_underpaid_payments.sql
\i migrations/20261220_available_wallet_reconciliation_report.sql
\i migrations/20261221190000_revoke_unpolicyed_table_api_grants.sql
\i migrations/20261222_classify_paystack_withdrawal_returns.sql
\i migrations/20261223060000_service_booking_overlap_guard.sql
\i migrations/20261223120000_morning_rush_checkout_cap.sql
\i migrations/20261223140000_atomic_provider_schedule.sql
\i migrations/20261223160000_harden_paystack_withdrawal_events.sql
\i migrations/20261223190000_atomic_provider_commission_clear.sql
\i migrations/20261223210000_harden_financial_audit_log_privileges.sql
\i migrations/20261224200000_revoke_public_schema_api_table_grants.sql
\i migrations/20261225_correct_credit_payment_audit_amounts.sql
\i migrations/20261225110000_restrict_rls_helper_public_execution.sql
\i migrations/20261225120000_move_rls_helpers_to_private_schema.sql
\i migrations/20261226100000_fix_settlement_after_underpayment_migration.sql

-- Verify the service-booking backfill and key financial/security objects.
do $ordered_rehearsal_assertions$
begin
  if (select duration_minutes_snapshot from public.service_bookings
      where id='40000000-0000-0000-0000-000000000901') <> 60
     or (select scheduled_end_at from public.service_bookings
         where id='40000000-0000-0000-0000-000000000901')
        <> '2030-01-01 11:00:00+00'::timestamptz then
    raise exception 'ordered rehearsal failed service-booking duration backfill';
  end if;

  if to_regprocedure('public.settle_payment(text,bigint,text,jsonb)') is null
     or to_regprocedure('public.create_shopping_checkout(uuid,text,text,timestamp with time zone,uuid,uuid)') is null
     or to_regprocedure('public.get_pending_wallet_reconciliation(uuid)') is null
     or to_regprocedure('public.get_available_wallet_reconciliation(uuid)') is null
     or to_regclass('public.paystack_withdrawal_events') is null
     or to_regprocedure('private.is_admin()') is null
     or to_regprocedure('private.owns_business(uuid)') is null then
    raise exception 'ordered rehearsal is missing a required financial/security object';
  end if;

  if has_function_privilege('anon','public.settle_payment(text,bigint,text,jsonb)','EXECUTE')
     or not has_function_privilege('service_role','public.settle_payment(text,bigint,text,jsonb)','EXECUTE')
     or has_schema_privilege('anon','private','USAGE')
     or has_function_privilege('anon','private.is_admin()','EXECUTE')
     or not has_schema_privilege('authenticated','private','USAGE')
     or not has_function_privilege('authenticated','private.is_admin()','EXECUTE')
     or not has_function_privilege('authenticated','private.owns_business(uuid)','EXECUTE')
     or has_function_privilege('anon','public.is_admin()','EXECUTE')
     or has_function_privilege('anon','public.owns_business(uuid)','EXECUTE')
     or not has_function_privilege('authenticated','public.is_admin()','EXECUTE')
     or not has_function_privilege('authenticated','public.owns_business(uuid)','EXECUTE') then
    raise exception 'ordered rehearsal has unsafe settlement/private-helper privileges';
  end if;

  -- Compatibility wrappers must remain SECURITY INVOKER; only their private
  -- implementations are SECURITY DEFINER. This prevents public wrappers from
  -- becoming a second privileged execution boundary.
  if (select prosecdef from pg_proc
      where oid='public.is_admin()'::regprocedure)
     or (select prosecdef from pg_proc
         where oid='public.owns_business(uuid)'::regprocedure)
     or not (select prosecdef from pg_proc
             where oid='private.is_admin()'::regprocedure)
     or not (select prosecdef from pg_proc
             where oid='private.owns_business(uuid)'::regprocedure) then
    raise exception 'RLS helper wrapper/implementation security modes are incorrect';
  end if;
end
$ordered_rehearsal_assertions$;

-- Verify future objects owned by both hosted roles inherit no API privileges.
grant usage, create on schema public to postgres, supabase_admin;

set role postgres;
create table public.ordered_postgres_acl_probe (id bigint);
create sequence public.ordered_postgres_acl_probe_seq;
create function public.ordered_postgres_acl_probe_fn()
returns integer language sql as $postgres_probe$ select 1 $postgres_probe$;
reset role;

set role supabase_admin;
create table public.ordered_supabase_admin_acl_probe (id bigint);
create sequence public.ordered_supabase_admin_acl_probe_seq;
create function public.ordered_supabase_admin_acl_probe_fn()
returns integer language sql as $supabase_probe$ select 1 $supabase_probe$;
reset role;

do $future_acl_assertions$
begin
  if has_table_privilege('anon','public.ordered_postgres_acl_probe','SELECT')
     or has_table_privilege('authenticated','public.ordered_postgres_acl_probe','SELECT')
     or has_sequence_privilege('anon','public.ordered_postgres_acl_probe_seq','USAGE')
     or has_sequence_privilege('authenticated','public.ordered_postgres_acl_probe_seq','USAGE')
     or has_function_privilege('anon','public.ordered_postgres_acl_probe_fn()','EXECUTE')
     or has_function_privilege('authenticated','public.ordered_postgres_acl_probe_fn()','EXECUTE') then
    raise exception 'postgres-owned future object inherited API privileges';
  end if;

  if has_table_privilege('anon','public.ordered_supabase_admin_acl_probe','SELECT')
     or has_table_privilege('authenticated','public.ordered_supabase_admin_acl_probe','SELECT')
     or has_sequence_privilege('anon','public.ordered_supabase_admin_acl_probe_seq','USAGE')
     or has_sequence_privilege('authenticated','public.ordered_supabase_admin_acl_probe_seq','USAGE')
     or has_function_privilege('anon','public.ordered_supabase_admin_acl_probe_fn()','EXECUTE')
     or has_function_privilege('authenticated','public.ordered_supabase_admin_acl_probe_fn()','EXECUTE') then
    raise exception 'supabase_admin-owned future object inherited API privileges';
  end if;
end
$future_acl_assertions$;

drop function public.ordered_postgres_acl_probe_fn();
drop sequence public.ordered_postgres_acl_probe_seq;
drop table public.ordered_postgres_acl_probe;
drop function public.ordered_supabase_admin_acl_probe_fn();
drop sequence public.ordered_supabase_admin_acl_probe_seq;
drop table public.ordered_supabase_admin_acl_probe;

-- Exercise the relocated helpers through actual RLS policy evaluation. The
-- earlier ACL checks prove who may call the helpers; these checks prove the
-- helpers still return the right answer for an authenticated JWT subject.
insert into public.profiles(id, role) values
 ('10000000-0000-0000-0000-000000000902','admin'),
 ('10000000-0000-0000-0000-000000000903','customer'),
 ('10000000-0000-0000-0000-000000000904','customer');
insert into public.businesses(id,owner_id,marketplace,name) values
 ('20000000-0000-0000-0000-000000000902',
  '10000000-0000-0000-0000-000000000903','services','RLS owner business'),
 ('20000000-0000-0000-0000-000000000903',
  '10000000-0000-0000-0000-000000000904','services','Other owner business');

create table public.rls_helper_probe (
  business_id uuid primary key references public.businesses(id)
);
insert into public.rls_helper_probe(business_id) values
 ('20000000-0000-0000-0000-000000000902'),
 ('20000000-0000-0000-0000-000000000903');
alter table public.rls_helper_probe enable row level security;
grant select on public.rls_helper_probe to authenticated;
create policy rls_helper_probe_policy on public.rls_helper_probe
  for select to authenticated
  using (public.is_admin() or public.owns_business(business_id));

do $rls_helper_behavior_assertions$
declare
  visible_rows integer;
begin
  perform set_config('role','authenticated',true);
  perform set_config('request.jwt.claim.sub',
    '10000000-0000-0000-0000-000000000903',true);
  select count(*) into visible_rows from public.rls_helper_probe;
  if visible_rows <> 1 then
    raise exception 'owns_business helper RLS behavior failed: expected 1 row, got %', visible_rows;
  end if;

  perform set_config('request.jwt.claim.sub',
    '10000000-0000-0000-0000-000000000904',true);
  select count(*) into visible_rows from public.rls_helper_probe;
  if visible_rows <> 1 then
    raise exception 'second owner RLS isolation failed: expected 1 row, got %', visible_rows;
  end if;

  perform set_config('request.jwt.claim.sub',
    '10000000-0000-0000-0000-000000000902',true);
  select count(*) into visible_rows from public.rls_helper_probe;
  if visible_rows <> 2 then
    raise exception 'is_admin helper RLS behavior failed: expected 2 rows, got %', visible_rows;
  end if;

  perform set_config('request.jwt.claim.sub',
    '10000000-0000-0000-0000-000000000901',true);
  select count(*) into visible_rows from public.rls_helper_probe;
  if visible_rows <> 0 then
    raise exception 'ordinary customer RLS behavior failed: expected 0 rows, got %', visible_rows;
  end if;
  perform set_config('role','none',true);
end
$rls_helper_behavior_assertions$;
drop table public.rls_helper_probe;
