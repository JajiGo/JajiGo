-- Minimal PostgreSQL 17 integration schema for the Shopping checkout/refund migrations.
create schema if not exists extensions;
create schema if not exists auth;
create or replace function auth.uid()
returns uuid
language sql
stable
as $auth_uid_fixture$
  select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid
$auth_uid_fixture$;
create extension if not exists pgcrypto with schema extensions;

do $$ begin
  create role anon nologin;
exception when duplicate_object then null; end $$;
do $$ begin
  create role authenticated nologin;
exception when duplicate_object then null; end $$;
do $$ begin
  create role service_role nologin bypassrls;
exception when duplicate_object then null; end $$;

do $$ begin create type public.marketplace as enum ('shopping','services'); exception when duplicate_object then null; end $$;
do $$ begin create type public.verify_status as enum ('pending','under_review','approved','rejected','suspended'); exception when duplicate_object then null; end $$;
do $$ begin create type public.fulfil_type as enum ('delivery','pickup'); exception when duplicate_object then null; end $$;
do $$ begin create type public.order_status as enum ('pending','accepted','preparing','ready','picked_up','on_the_way','delivered','completed','rejected','cancelled'); exception when duplicate_object then null; end $$;
do $type$ begin create type public.pay_mode as enum ('jajigo_collects','provider_collects'); exception when duplicate_object then null; end $type$;
do $type$ begin create type public.pay_status as enum ('initialized','success','failed','refunded','partially_refunded'); exception when duplicate_object then null; end $type$;

create table public.profiles (id uuid primary key, full_name text not null default 'Test User', role text not null default 'customer', is_active boolean not null default true);

-- Minimal self-role helper so the production ACL migration can be exercised
-- in this isolated fixture. The integration test checks its grants, not auth.
create or replace function public.current_role_of_user()
returns text language sql stable as $role_fixture$
  select null::text
$role_fixture$;

create table public.businesses (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null,
  marketplace public.marketplace not null,
  name text not null,
  verification public.verify_status not null default 'approved',
  morning_max_orders integer,
  constraint one_business_per_owner unique (owner_id),
  constraint businesses_owner_id_marketplace_key unique (owner_id, marketplace)
);
create table public.provider_availability (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id),
  weekday integer not null check (weekday between 0 and 6),
  start_time time not null,
  end_time time not null,
  unique (business_id, weekday)
);
create table public.provider_days_off (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id),
  day date not null,
  unique (business_id, day)
);
create table public.products (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id),
  name text not null,
  price_kobo bigint not null,
  discount_percent integer default 0,
  stock integer not null default 0,
  is_available boolean default true,
  is_approved boolean default true,
  is_morning_rush boolean default false
);
create table public.shopping_cart_items (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references public.profiles(id),
  product_id uuid not null references public.products(id),
  quantity integer not null
);
create table public.platform_settings (key text primary key, value jsonb not null);
create table public.promotion_events (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id),
  product_id uuid not null references public.products(id),
  visitor_key uuid not null,
  event_type text not null,
  order_id uuid,
  event_day date not null default current_date,
  created_at timestamptz not null default now()
);
create unique index promotion_purchase_once_idx
  on public.promotion_events(product_id, order_id)
  where event_type = 'purchase' and order_id is not null;

create table public.orders (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references public.profiles(id),
  business_id uuid not null references public.businesses(id),
  status public.order_status not null default 'pending',
  fulfilment public.fulfil_type not null,
  is_morning_rush boolean default false,
  scheduled_for timestamptz,
  subtotal_kobo bigint not null,
  delivery_fee_kobo bigint not null default 0,
  packaging_fee_kobo bigint not null default 0,
  discount_kobo bigint not null default 0,
  total_kobo bigint not null,
  promo_code text,
  delivery_address text,
  delivery_code text,
  cancel_reason text,
  payment_status text not null default 'unpaid',
  credit_applied_kobo bigint not null default 0,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);
create table public.order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id),
  product_id uuid references public.products(id),
  name text not null,
  unit_price_kobo bigint not null,
  quantity integer not null
);
create table public.shopping_checkout_requests (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references public.profiles(id) on delete cascade,
  request_key uuid not null,
  response jsonb,
  created_at timestamptz not null default now(),
  unique(customer_id, request_key)
);

create table public.wallet_accounts (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null,
  business_id uuid,
  pending_kobo bigint not null default 0,
  available_kobo bigint not null default 0
);
create unique index wallet_customer_unique_idx on public.wallet_accounts(owner_id) where business_id is null;
create unique index wallet_business_unique_idx on public.wallet_accounts(owner_id, business_id);
create table public.wallet_transactions (
  id uuid primary key default gen_random_uuid(),
  wallet_id uuid not null references public.wallet_accounts(id),
  payment_id uuid,
  kind text not null,
  amount_kobo bigint not null,
  note text,
  created_at timestamptz default now()
);
create table public.commission_records (
  id uuid primary key default gen_random_uuid(),
  payment_id uuid,
  business_id uuid not null,
  gross_kobo bigint not null,
  rate_percent numeric not null,
  commission_kobo bigint not null,
  net_kobo bigint not null,
  mode public.pay_mode not null,
  settled boolean default false,
  created_at timestamptz default now(),
  order_id uuid,
  voided boolean not null default false,
  booking_id uuid
);
create table public.payment_records (
  id uuid primary key default gen_random_uuid(),
  reference text not null unique,
  marketplace public.marketplace not null,
  order_id uuid,
  customer_id uuid not null,
  amount_kobo bigint not null,
  status public.pay_status not null default 'success',
  mode public.pay_mode not null,
  channel text,
  verified_at timestamptz,
  raw_response jsonb,
  created_at timestamptz default now()
);
create table public.customer_refunds (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references public.profiles(id),
  order_id uuid references public.orders(id),
  payment_id uuid references public.payment_records(id),
  amount_kobo bigint not null check (amount_kobo > 0),
  kind text not null check (kind = any (array[
    'order_cancelled'::text,
    'late_payment'::text,
    'duplicate_payment'::text,
    'payment_mismatch'::text
  ])),
  reason text,
  created_at timestamptz not null default now()
);
create index customer_refunds_customer_id_created_at_idx
  on public.customer_refunds(customer_id, created_at);
create unique index one_refund_per_cancelled_order
  on public.customer_refunds(order_id) where kind='order_cancelled';
create unique index one_refund_per_payment
  on public.customer_refunds(payment_id)
  where payment_id is not null and kind <> 'order_cancelled';

create table public.financial_audit_log (
  id bigserial primary key,
  actor_id uuid,
  action text not null,
  entity text not null,
  entity_id text not null,
  details jsonb,
  created_at timestamptz default now()
);

create or replace function public.block_changes()
returns trigger language plpgsql as $audit_immutable$
begin
  raise exception 'Table % is append-only', tg_table_name;
end
$audit_immutable$;

create trigger audit_immutable
before update or delete on public.financial_audit_log
for each row execute function public.block_changes();

alter table public.financial_audit_log enable row level security;
create policy "admin audit" on public.financial_audit_log
  for select using (false);

create table public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null,
  title text not null,
  body text not null,
  kind text not null,
  created_at timestamptz not null default now()
);

create table public.withdrawal_requests (
  id uuid primary key default gen_random_uuid(),
  wallet_id uuid not null references public.wallet_accounts(id),
  amount_kobo bigint not null,
  bank_name text not null default 'Test Bank',
  bank_code text,
  account_number text not null default '0000000000',
  account_name text not null default 'Test Account',
  status text not null default 'pending',
  admin_note text,
  created_at timestamptz not null default now(),
  paid_at timestamptz
);

create or replace function public.customer_wallet_id(p_customer_id uuid)
returns uuid language sql stable as $$
  select id from public.wallet_accounts where owner_id = p_customer_id and business_id is null limit 1
$$;

create or replace function public.refund_to_wallet(
  p_customer_id uuid, p_amount bigint, p_order_id uuid, p_payment_id uuid,
  p_kind text, p_note text
) returns void language plpgsql as $fixture$
declare
  v_wallet_id uuid;
begin
  if p_amount is null or p_amount <= 0 then
    raise exception 'refund amount must be positive';
  end if;
  select id into v_wallet_id
  from public.wallet_accounts
  where owner_id = p_customer_id and business_id is null
  for update;
  if not found then raise exception 'customer wallet not found'; end if;
  update public.wallet_accounts set available_kobo = available_kobo + p_amount where id = v_wallet_id;
  insert into public.wallet_transactions (wallet_id, payment_id, kind, amount_kobo, note)
  values (v_wallet_id, p_payment_id, 'refund', p_amount, p_note);
  insert into public.customer_refunds (customer_id, order_id, payment_id, amount_kobo, kind, reason)
  values (p_customer_id, p_order_id, p_payment_id, p_amount, p_kind, p_note);
end;
$fixture$;

create or replace function public.apply_settlement(p_payment uuid)
returns void language plpgsql as $fixture$
declare pr public.payment_records; o public.orders; b public.businesses;
  rate numeric; comm bigint; net bigint; w uuid;
begin
  select * into pr from public.payment_records where id = p_payment;
  select * into o from public.orders where id = pr.order_id;
  select * into b from public.businesses where id = o.business_id;
  update public.orders set payment_status = 'paid', updated_at = now() where id = o.id;
  select coalesce((value #>> '{}')::numeric, 10) into rate from public.platform_settings where key = 'commission_percent_shopping';
  rate := coalesce(rate, 10);
  comm := round(o.subtotal_kobo * rate / 100);
  net := o.total_kobo - comm;
  if pr.mode = 'jajigo_collects' then
    insert into public.wallet_accounts(owner_id, business_id) values (b.owner_id, b.id)
    on conflict (owner_id, business_id) do nothing;
    select id into w from public.wallet_accounts where owner_id = b.owner_id and business_id = b.id;
    update public.wallet_accounts set pending_kobo = pending_kobo + net where id = w;
    insert into public.wallet_transactions(wallet_id, payment_id, kind, amount_kobo, note)
    values (w, pr.id, 'earning_pending', net, 'Order total ' || o.total_kobo || ' less commission ' || comm);
  end if;
  insert into public.commission_records(payment_id, order_id, business_id, gross_kobo, rate_percent, commission_kobo, net_kobo, mode)
  values (pr.id, o.id, b.id, o.total_kobo, rate, comm, net, pr.mode);
  insert into public.financial_audit_log(action, entity, entity_id, details)
  values ('payment_settled', 'payment_records', pr.id::text,
    jsonb_build_object('order_id', o.id, 'total', o.total_kobo, 'cash', pr.amount_kobo, 'credit', o.credit_applied_kobo, 'commission', comm, 'net', net));
end;
$fixture$;

create or replace function public.settle_credit_order(p_order uuid, p_customer uuid)
returns jsonb language plpgsql as $fixture$
declare o public.orders; pid uuid;
begin
  select * into o from public.orders where id = p_order and customer_id = p_customer for update;
  if o.total_kobo = 7777 then raise exception 'TEST_SETTLEMENT_FAILURE'; end if;
  if not found or o.payment_status <> 'unpaid' or o.credit_applied_kobo <> o.total_kobo then
    raise exception 'credit does not cover this order';
  end if;
  insert into public.payment_records(reference, marketplace, order_id, customer_id, amount_kobo, status, mode, channel, verified_at)
  values ('CR-' || replace(o.id::text, '-', ''), 'shopping', o.id, p_customer, o.total_kobo, 'success', 'jajigo_collects', 'jajigo_credit', now())
  returning id into pid;
  perform public.apply_settlement(pid);
  return jsonb_build_object('status','settled','order_id',o.id);
end;
$fixture$;

create or replace function public.apply_morning_packaging()
returns trigger language plpgsql as $$ begin return new; end $$;
create or replace function public.orders_cancel_money()
returns trigger language plpgsql as $$ begin return new; end $$;

create or replace function public.business_approved_notice()
returns trigger language plpgsql as $trigger_stub$ begin return new; end $trigger_stub$;
create or replace function public.business_id_default()
returns trigger language plpgsql as $trigger_stub$ begin return new; end $trigger_stub$;
create or replace function public.profile_welcome()
returns trigger language plpgsql as $trigger_stub$ begin return new; end $trigger_stub$;
create or replace function public.record_service_commission()
returns trigger language plpgsql as $trigger_stub$ begin return new; end $trigger_stub$;
create or replace function public.sync_id_on_file()
returns trigger language plpgsql as $trigger_stub$ begin return new; end $trigger_stub$;

create trigger orders_cancel_money_trg
after update of status on public.orders
for each row execute function public.orders_cancel_money();

create table if not exists public.banners (id uuid primary key default gen_random_uuid());
create table if not exists public.complaint_events (id uuid primary key default gen_random_uuid());
create table if not exists public.complaint_messages (id uuid primary key default gen_random_uuid());
create table if not exists public.complaint_photos (id uuid primary key default gen_random_uuid());
create table if not exists public.complaints (id uuid primary key default gen_random_uuid());
create table if not exists public.moderation_log (id uuid primary key default gen_random_uuid());
create table if not exists public.product_reviews (id uuid primary key default gen_random_uuid());
create table if not exists public.provider_days_off (id uuid primary key default gen_random_uuid());
create table if not exists public.review_photos (id uuid primary key default gen_random_uuid());
create table if not exists public.review_replies (id uuid primary key default gen_random_uuid());
create table if not exists public.review_reports (id uuid primary key default gen_random_uuid());
create table if not exists public.review_votes (id uuid primary key default gen_random_uuid());
create table if not exists public.service_review_photos (id uuid primary key default gen_random_uuid());
create table if not exists public.service_review_replies (id uuid primary key default gen_random_uuid());
create table if not exists public.service_review_reports (id uuid primary key default gen_random_uuid());
create table if not exists public.service_reviews (id uuid primary key default gen_random_uuid());
create table if not exists public.shop_review_photos (id uuid primary key default gen_random_uuid());
create table if not exists public.shop_review_replies (id uuid primary key default gen_random_uuid());
create table if not exists public.shop_review_reports (id uuid primary key default gen_random_uuid());
create table if not exists public.user_identity (id uuid primary key default gen_random_uuid());
create table if not exists public.verification_documents (id uuid primary key default gen_random_uuid());

do $unpolicyed_table_fixture$
declare t text;
begin
  foreach t in array array['banners', 'businesses', 'complaint_events', 'complaint_messages', 'complaint_photos', 'complaints', 'customer_refunds', 'moderation_log', 'product_reviews', 'promotion_events', 'provider_days_off', 'review_photos', 'review_replies', 'review_reports', 'review_votes', 'service_review_photos', 'service_review_replies', 'service_review_reports', 'service_reviews', 'shop_review_photos', 'shop_review_replies', 'shop_review_reports', 'shopping_cart_items', 'user_identity', 'verification_documents'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('grant all privileges on table public.%I to public, anon, authenticated, service_role', t);
  end loop;
end
$unpolicyed_table_fixture$;

-- Match Supabase's server-side service_role access across the complete fixture.
-- API-role revocation migrations must never remove these backend grants.
do $service_role_fixture_grants$
declare t text;
begin
  for t in select tablename from pg_tables where schemaname='public' loop
    execute format('grant all privileges on table public.%I to service_role',t);
  end loop;
  for t in select sequence_name from information_schema.sequences where sequence_schema='public' loop
    execute format('grant all privileges on sequence public.%I to service_role',t);
  end loop;
end
$service_role_fixture_grants$;
