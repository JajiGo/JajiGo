\set ON_ERROR_STOP on
\i test/fixtures/postgres-shopping-schema.sql

-- Production also creates public objects as supabase_admin. Seed permissive
-- defaults for that owner so the migration test proves it removes them.
do $supabase_admin_role_fixture$
begin
  if not exists (select 1 from pg_roles where rolname = 'supabase_admin') then
    create role supabase_admin nologin;
  end if;
end
$supabase_admin_role_fixture$;

alter default privileges for role supabase_admin in schema public
  grant all on tables to public, anon, authenticated;
alter default privileges for role supabase_admin in schema public
  grant all on sequences to public, anon, authenticated;
alter default privileges for role supabase_admin in schema public
  grant execute on functions to public, anon, authenticated;
-- Reproduce PostgreSQL's global default PUBLIC EXECUTE grant explicitly.
alter default privileges for role supabase_admin
  grant execute on functions to public;

-- Exercise future-object defaults for the hosted postgres migration owner.
do $postgres_role_fixture$
begin
  if not exists (select 1 from pg_roles where rolname = 'postgres') then
    create role postgres nologin;
  end if;
end
$postgres_role_fixture$;
alter default privileges for role postgres in schema public
  grant all on tables to public, anon, authenticated;
alter default privileges for role postgres in schema public
  grant all on sequences to public, anon, authenticated;
alter default privileges for role postgres in schema public
  grant execute on functions to public, anon, authenticated;
alter default privileges for role postgres
  grant execute on functions to public;

-- Minimal RLS-helper fixtures so the ACL migration can assert the same
-- caller grants as production without requiring production policy data.
create or replace function public.is_admin()
returns boolean language sql stable security definer
set search_path to 'public' as $fixture$
  select false;
$fixture$;

create or replace function public.owns_business(b uuid)
returns boolean language sql stable security definer
set search_path to 'public' as $fixture$
  select false;
$fixture$;

-- Policies are created against the legacy public helpers; the migration must
-- preserve their expressions and access behavior through invoker wrappers.
insert into public.profiles(id,role) values
 ('10000000-0000-0000-0000-000000000201','customer'),
 ('10000000-0000-0000-0000-000000000202','admin'),
 ('10000000-0000-0000-0000-000000000203','customer'),
 ('10000000-0000-0000-0000-000000000204','customer')
on conflict (id) do update set role=excluded.role, is_active=true;

insert into public.businesses(id,owner_id,marketplace,name) values
 ('20000000-0000-0000-0000-000000000201','10000000-0000-0000-0000-000000000201','shopping','RLS owner fixture'),
 ('20000000-0000-0000-0000-000000000202','10000000-0000-0000-0000-000000000203','shopping','RLS other fixture')
on conflict (id) do nothing;

insert into public.products(id,business_id,name,price_kobo,is_available,is_approved) values
 ('30000000-0000-0000-0000-000000000201','20000000-0000-0000-0000-000000000201','Owner private fixture',100,false,false),
 ('30000000-0000-0000-0000-000000000202','20000000-0000-0000-0000-000000000202','Other private fixture',100,false,false)
on conflict (id) do nothing;

alter table public.profiles enable row level security;
alter table public.products enable row level security;
create policy test_admin_profiles on public.profiles
  for select using (id = auth.uid() or is_admin());
create policy test_qualified_admin_profiles on public.profiles
  for select using (public.is_admin());
create policy test_business_owner_products on public.products
  for select using (owns_business(business_id) or is_admin());
create policy test_qualified_business_owner_products on public.products
  for select using (public.owns_business(business_id));
create policy test_helper_name_text_is_literal on public.profiles
  for select using (
    id = auth.uid()
    or is_admin()
    or 'owns_business(business_id)' = 'is_admin()'
  );


-- The multi-business migration revokes the legacy withdrawal RPC. The base
-- fixture does not need its implementation, but defines the old signature so
-- the migration's privilege change is exercised as it is in production.
create or replace function public.request_seller_withdrawal(
  p_user uuid, p_amount bigint, p_bank_name text, p_acct text, p_acct_name text
) returns uuid language sql as $fixture_stub$
  select null::uuid
$fixture_stub$;
-- Match production: the legacy RPC had an explicit service_role grant.
grant execute on function public.request_seller_withdrawal(uuid,bigint,text,text,text) to service_role;

create or replace function public.request_withdrawal(
  p_user uuid, p_amount bigint, p_bank_name text, p_bank_code text, p_acct text, p_acct_name text
) returns uuid language sql as $fixture_customer_withdrawal_stub$
  select null::uuid
$fixture_customer_withdrawal_stub$;
grant execute on function public.request_withdrawal(uuid,bigint,text,text,text,text) to service_role;

\i migrations/20261215_enable_multiple_businesses_per_owner.sql

do $legacy_seller_rpc_is_disabled$
begin
  if has_function_privilege('service_role',
      'public.request_seller_withdrawal(uuid,bigint,text,text,text)','EXECUTE') then
    raise exception 'legacy seller withdrawal RPC remains executable by service_role';
  end if;
  if has_function_privilege('service_role',
      'public.request_withdrawal(uuid,bigint,text,text,text,text)','EXECUTE') then
    raise exception 'customer withdrawal RPC remains executable before verified payout release';
  end if;
end
$legacy_seller_rpc_is_disabled$;

-- The first multi-business migration must already reject manual paid status;
-- there must be no unsafe window before the later Paystack state-machine file.
insert into profiles(id,role,is_active) values ('10000000-0000-0000-0000-000000000099','admin',true)
on conflict (id) do update set role='admin',is_active=true;
insert into wallet_accounts(id,owner_id,business_id,pending_kobo,available_kobo) values
 ('50000000-0000-0000-0000-000000000094',
  '10000000-0000-0000-0000-000000000099',null,0,2000);
insert into withdrawal_requests(id,wallet_id,amount_kobo,status)
values(
 '80000000-0000-0000-0000-000000000094',
 '50000000-0000-0000-0000-000000000094',1000,'pending'
);
do $first_migration_paid_guard$
begin
  begin
    perform public.decide_withdrawal(
      '80000000-0000-0000-0000-000000000094',
      '10000000-0000-0000-0000-000000000099',
      'paid',null
    );
    raise exception 'first multi-business migration allowed manual payout completion';
  exception when others then
    if sqlerrm <> 'payout_transfer_required' then raise; end if;
  end;
  if (select status from withdrawal_requests where id='80000000-0000-0000-0000-000000000094') <> 'pending'
     or (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000094') <> 2000 then
    raise exception 'manual payout guard changed withdrawal or wallet state';
  end if;
end
$first_migration_paid_guard$;

\i migrations/20261215_fix_payment_settlement_lock_order.sql
\i migrations/20261215_restrict_trigger_function_execution.sql
\i migrations/20261216_atomic_shopping_checkout.sql
\i migrations/20261223120000_morning_rush_checkout_cap.sql
\i migrations/20261216_atomic_shopping_checkout_credit.sql
\i migrations/20261225_correct_credit_payment_audit_amounts.sql
\i migrations/20261216_cancel_shopping_order_atomic.sql
\i migrations/20261216_guard_paid_order_refund_reversal.sql
\i migrations/20261216_harden_admin_withdrawal_decisions.sql

-- Seed a legacy paid withdrawal before adding transfer evidence columns.
insert into withdrawal_requests(
  id,wallet_id,amount_kobo,status,bank_code,account_number
) values (
  '80000000-0000-0000-0000-000000000096',
  '50000000-0000-0000-0000-000000000094',
  500,'paid',null,'0123456789'
);


\i migrations/20261217_paystack_withdrawal_state_machine.sql

-- Approved legacy withdrawals can still be safely rejected before a transfer starts.
insert into profiles(id) values ('10000000-0000-0000-0000-000000000097')
on conflict do nothing;
insert into wallet_accounts(id,owner_id,business_id,available_kobo,pending_kobo)
values ('50000000-0000-0000-0000-0000000000b2',
        '10000000-0000-0000-0000-000000000097',null,500,0);
insert into withdrawal_requests(id,wallet_id,amount_kobo,status)
values ('80000000-0000-0000-0000-000000000097',
        '50000000-0000-0000-0000-0000000000b2',500,'approved');
insert into wallet_transactions(wallet_id,kind,amount_kobo,note)
values ('50000000-0000-0000-0000-0000000000b2','withdrawal',-500,'Approved withdrawal reservation');

do $approved_withdrawal_rejection$
declare result jsonb;
begin
  result := public.decide_withdrawal(
    '80000000-0000-0000-0000-000000000097',
    '10000000-0000-0000-0000-000000000099',
    'reject','approved legacy withdrawal rejected'
  );
  if result->>'status' <> 'reject' then
    raise exception 'approved withdrawal could not be rejected: %',result;
  end if;
  if (select status from withdrawal_requests where id='80000000-0000-0000-0000-000000000097') <> 'rejected'
     or (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-0000000000b2') <> 1000
     or (select count(*) from wallet_transactions
         where wallet_id='50000000-0000-0000-0000-0000000000b2'
           and kind='adjustment' and amount_kobo=500) <> 1 then
    raise exception 'approved withdrawal rejection did not return the reservation exactly once';
  end if;
  begin
    perform public.decide_withdrawal(
      '80000000-0000-0000-0000-000000000097',
      '10000000-0000-0000-0000-000000000099',
      'reject','duplicate rejection'
    );
    raise exception 'approved withdrawal rejection was not idempotent';
  exception when others then
    if sqlerrm <> 'already_decided' then raise; end if;
  end;
  if (select count(*) from wallet_transactions
      where wallet_id='50000000-0000-0000-0000-0000000000b2'
        and kind='adjustment' and amount_kobo=500) <> 1 then
    raise exception 'repeated approved withdrawal rejection duplicated the refund';
  end if;
end
$approved_withdrawal_rejection$;

\i migrations/20261217_verified_withdrawal_bank_details.sql
\i migrations/20261218_pending_wallet_reconciliation_report.sql
\i migrations/20261218_refund_underpaid_payments.sql
\i migrations/20261226100000_fix_settlement_after_underpayment_migration.sql
\i migrations/20261220_available_wallet_reconciliation_report.sql
\i migrations/20261221190000_revoke_unpolicyed_table_api_grants.sql
\i migrations/20261222_classify_paystack_withdrawal_returns.sql

do $unpolicyed_table_acl$
declare t text;
begin
  foreach t in array array['banners', 'businesses', 'complaint_events', 'complaint_messages', 'complaint_photos', 'complaints', 'customer_refunds', 'moderation_log', 'product_reviews', 'promotion_events', 'provider_days_off', 'review_photos', 'review_replies', 'review_reports', 'review_votes', 'service_review_photos', 'service_review_replies', 'service_review_reports', 'service_reviews', 'shop_review_photos', 'shop_review_replies', 'shop_review_reports', 'shopping_cart_items', 'user_identity', 'verification_documents'] loop
    if has_table_privilege('anon', format('public.%I',t), 'SELECT')
       or has_table_privilege('anon', format('public.%I',t), 'INSERT')
       or has_table_privilege('anon', format('public.%I',t), 'UPDATE')
       or has_table_privilege('anon', format('public.%I',t), 'DELETE')
       or has_table_privilege('anon', format('public.%I',t), 'TRUNCATE')
       or has_table_privilege('anon', format('public.%I',t), 'TRIGGER')
       or has_table_privilege('anon', format('public.%I',t), 'REFERENCES')
       or has_table_privilege('authenticated', format('public.%I',t), 'SELECT')
       or has_table_privilege('authenticated', format('public.%I',t), 'INSERT')
       or has_table_privilege('authenticated', format('public.%I',t), 'UPDATE')
       or has_table_privilege('authenticated', format('public.%I',t), 'DELETE')
       or has_table_privilege('authenticated', format('public.%I',t), 'TRUNCATE')
       or has_table_privilege('authenticated', format('public.%I',t), 'TRIGGER')
       or has_table_privilege('authenticated', format('public.%I',t), 'REFERENCES') then
      raise exception 'unpolicyed table still grants direct API access: %', t;
    end if;
    if not has_table_privilege('service_role', format('public.%I',t), 'SELECT') then
      raise exception 'service_role access was unexpectedly removed: %', t;
    end if;
  end loop;
end
$unpolicyed_table_acl$;

do $legacy_withdrawal_metadata_only$
begin
  if (select status from withdrawal_requests where id='80000000-0000-0000-0000-000000000096') <> 'paid'
     or (select transfer_status from withdrawal_requests where id='80000000-0000-0000-0000-000000000096') <> 'unknown'
     or (select funds_released_at from withdrawal_requests where id='80000000-0000-0000-0000-000000000096') is not null
     or (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000094') <> 2000 then
    raise exception 'legacy paid withdrawal migration changed money/status or failed to mark evidence unknown';
  end if;
  if to_regprocedure('public.request_seller_withdrawal_for_business(uuid,uuid,bigint,text,text,text)') is not null
     or to_regprocedure('public.request_seller_withdrawal_for_business(uuid,uuid,bigint,text,text,text,text)') is null then
    raise exception 'seller withdrawal migration did not replace the legacy RPC with bank-code signature';
  end if;
end
$legacy_withdrawal_metadata_only$;

-- Seed one customer and two approved Shopping businesses.
insert into profiles(id) values ('10000000-0000-0000-0000-000000000001');
insert into businesses(id, owner_id, marketplace, name) values
 ('20000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000001','shopping','Shop One'),
 ('20000000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000001','shopping','Shop Two');
insert into platform_settings(key,value) values ('base_delivery_fee_kobo','250'::jsonb);
insert into products(id,business_id,name,price_kobo,stock) values
 ('30000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000001','Rice',10000,10),
 ('30000000-0000-0000-0000-000000000002','20000000-0000-0000-0000-000000000002','Beans',5000,8);
insert into shopping_cart_items(customer_id,product_id,quantity) values
 ('10000000-0000-0000-0000-000000000001','30000000-0000-0000-0000-000000000001',2),
 ('10000000-0000-0000-0000-000000000001','30000000-0000-0000-0000-000000000002',1);

-- Two businesses produce two orders, but one atomic checkout.
select public.create_shopping_checkout(
 '10000000-0000-0000-0000-000000000001','delivery','Test delivery address',
 null,null,'40000000-0000-0000-0000-000000000001'
);
do $$
begin
  if (select count(*) from orders) <> 2 then raise exception 'expected two business orders'; end if;
  if (select stock from products where id='30000000-0000-0000-0000-000000000001') <> 8 then raise exception 'stock deduction failed'; end if;
  if exists(select 1 from shopping_cart_items) then raise exception 'cart was not cleared'; end if;
end $$;

-- Same idempotency key must replay existing orders without a second stock deduction.
select public.create_shopping_checkout(
 '10000000-0000-0000-0000-000000000001','delivery','Test delivery address',
 null,null,'40000000-0000-0000-0000-000000000001'
);
do $$
begin
  if (select count(*) from orders) <> 2 then raise exception 'idempotent replay created duplicate orders'; end if;
  if (select stock from products where id='30000000-0000-0000-0000-000000000001') <> 8 then raise exception 'idempotent replay deducted stock twice'; end if;
end $$;

-- Customer cancellation restores stock in the same transaction.
select public.cancel_shopping_order_atomic(
 (select id from orders where business_id='20000000-0000-0000-0000-000000000001'),
 '10000000-0000-0000-0000-000000000001',null,'pending','cancelled','customer test'
);
do $$
begin
  if (select stock from products where id='30000000-0000-0000-0000-000000000001') <> 10 then raise exception 'cancel did not restore stock'; end if;
end $$;

-- A late invalid line must roll back earlier stock deductions and preserve the cart.
insert into shopping_cart_items(customer_id,product_id,quantity) values
 ('10000000-0000-0000-0000-000000000001','30000000-0000-0000-0000-000000000001',1),
 ('10000000-0000-0000-0000-000000000001','30000000-0000-0000-0000-000000000002',99);
do $rollback$
begin
  begin
    perform public.create_shopping_checkout(
      '10000000-0000-0000-0000-000000000001','pickup',null,
      null,null,'40000000-0000-0000-0000-000000000002'
    );
    raise exception 'expected invalid quantity failure';
  exception when others then
    if sqlerrm not like 'CHECKOUT_INVALID:%' then raise; end if;
  end;
  if (select stock from products where id='30000000-0000-0000-0000-000000000001') <> 10 then
    raise exception 'failed checkout did not roll back earlier stock deduction';
  end if;
  if (select count(*) from shopping_cart_items) <> 2 then
    raise exception 'failed checkout removed cart lines';
  end if;
  if (select count(*) from orders) <> 2 then
    raise exception 'failed checkout left partial orders';
  end if;
  if exists(select 1 from shopping_checkout_requests where request_key='40000000-0000-0000-0000-000000000002') then
    raise exception 'failed checkout retained idempotency request';
  end if;
end $rollback$;
delete from shopping_cart_items;

-- Wallet credit allocation across multiple shop orders is one atomic transaction.
insert into wallet_accounts(id,owner_id,business_id,pending_kobo,available_kobo)
values ('50000000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000001',null,0,9000);
insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values
 ('61000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000001','pending','pickup',5000,5000,'unpaid'),
 ('61000000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000002','pending','pickup',7000,7000,'unpaid');
select public.apply_shopping_checkout_credit(
 '10000000-0000-0000-0000-000000000001',
 array['61000000-0000-0000-0000-000000000001'::uuid,'61000000-0000-0000-0000-000000000002'::uuid]
);
do $credit_check$
begin
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000002') <> 0 then
    raise exception 'wallet balance was not allocated correctly';
  end if;
  if (select payment_status from orders where id='61000000-0000-0000-0000-000000000001') <> 'paid' then
    raise exception 'fully credited order was not settled';
  end if;
  if (select credit_applied_kobo from orders where id='61000000-0000-0000-0000-000000000002') <> 4000 then
    raise exception 'partial wallet credit was not allocated to second order';
  end if;
  if (select payment_status from orders where id='61000000-0000-0000-0000-000000000002') <> 'unpaid' then
    raise exception 'partially credited order should remain unpaid for cash balance';
  end if;
  if (select pending_kobo from wallet_accounts where business_id='20000000-0000-0000-0000-000000000001') <> 4500 then
    raise exception 'fully wallet-paid order did not create seller pending earnings';
  end if;
  if (select count(*) from commission_records where order_id='61000000-0000-0000-0000-000000000001') <> 1 then
    raise exception 'fully wallet-paid order did not create commission record';
  end if;
  if not exists (
    select 1 from financial_audit_log
    where action='payment_settled'
      and entity='payment_records'
      and entity_id=(select id::text from payment_records
                     where order_id='61000000-0000-0000-0000-000000000001')
      and details->>'cash'='0'
      and details->>'credit'='5000'
      and details->>'payment_channel'='jajigo_credit'
  ) then
    raise exception 'wallet-credit settlement audit did not separate external cash from wallet credit';
  end if;
end $credit_check$;

-- Releasing a partial credit restores the balance atomically.
select public.apply_shopping_checkout_credit(
 '10000000-0000-0000-0000-000000000001',
 array['61000000-0000-0000-0000-000000000002'::uuid], false
);
do $credit_release$
begin
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000002') <> 4000 then
    raise exception 'released wallet credit was not restored';
  end if;
  if (select credit_applied_kobo from orders where id='61000000-0000-0000-0000-000000000002') <> 0 then
    raise exception 'order credit was not released';
  end if;
end $credit_release$;

-- If a later fully-credited order fails settlement, earlier wallet debits and settlements roll back.
update wallet_accounts set available_kobo=15000 where id='50000000-0000-0000-0000-000000000002';
insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values
 ('62000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000001','pending','pickup',5000,5000,'unpaid'),
 ('62000000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000002','pending','pickup',7777,7777,'unpaid');
do $credit_rollback$
begin
  begin
    perform public.apply_shopping_checkout_credit(
      '10000000-0000-0000-0000-000000000001',
      array['62000000-0000-0000-0000-000000000001'::uuid,'62000000-0000-0000-0000-000000000002'::uuid]
    );
    raise exception 'expected settlement failure';
  exception when others then
    if sqlerrm <> 'TEST_SETTLEMENT_FAILURE' then raise; end if;
  end;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000002') <> 15000 then
    raise exception 'failed multi-order credit changed wallet balance';
  end if;
  if exists(select 1 from orders where id in ('62000000-0000-0000-0000-000000000001','62000000-0000-0000-0000-000000000002') and (credit_applied_kobo <> 0 or payment_status <> 'unpaid')) then
    raise exception 'failed multi-order credit left partial order settlement';
  end if;
  if (select pending_kobo from wallet_accounts where business_id='20000000-0000-0000-0000-000000000001') <> 4500 then
    raise exception 'failed multi-order credit changed seller pending earnings';
  end if;
  if exists(select 1 from payment_records where order_id in ('62000000-0000-0000-0000-000000000001','62000000-0000-0000-0000-000000000002')) then
    raise exception 'failed multi-order credit left payment records behind';
  end if;
end $credit_rollback$;

-- Paid cancellation must roll back when seller pending earnings cannot be reversed.
insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values ('60000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000002','accepted','pickup',5000,5000,'paid');
insert into order_items(order_id,product_id,name,unit_price_kobo,quantity)
values ('60000000-0000-0000-0000-000000000001','30000000-0000-0000-0000-000000000002','Beans',5000,1);
insert into commission_records(id,business_id,gross_kobo,rate_percent,commission_kobo,net_kobo,mode,settled,order_id)
values ('70000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000002',5000,10,500,4500,'jajigo_collects',false,'60000000-0000-0000-0000-000000000001');
do $$
begin
  begin
    perform public.cancel_shopping_order_atomic(
      '60000000-0000-0000-0000-000000000001',null,
      '20000000-0000-0000-0000-000000000002','accepted','cancelled','seller cancellation test'
    );
    raise exception 'expected refund reversal failure';
  exception when others then
    if sqlerrm not like 'REFUND_REVERSAL_FAILED:%' then raise; end if;
  end;
  if (select status from orders where id='60000000-0000-0000-0000-000000000001') <> 'accepted' then
    raise exception 'failed refund did not roll back order status';
  end if;
  if (select count(*) from commission_records where id='70000000-0000-0000-0000-000000000001' and not voided) <> 1 then
    raise exception 'failed refund voided commission record';
  end if;
end $$;


-- A paid order without an active commission record has unknown collection
-- ownership and seller liability; cancellation must fail closed.
insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values ('60000000-0000-0000-0000-000000000005',
        '10000000-0000-0000-0000-000000000001',
        '20000000-0000-0000-0000-000000000002',
        'accepted','pickup',5000,5000,'paid');

do $missing_commission_refund_guard$
begin
  begin
    perform public.cancel_shopping_order_atomic(
      '60000000-0000-0000-0000-000000000005',null,
      '20000000-0000-0000-0000-000000000002','accepted','cancelled','missing commission test'
    );
    raise exception 'expected missing commission reversal failure';
  exception when others then
    if sqlerrm not like 'REFUND_REVERSAL_FAILED:%no active commission record%' then raise; end if;
  end;
  if (select status from orders where id='60000000-0000-0000-0000-000000000005') <> 'accepted' then
    raise exception 'missing commission failure did not roll back order status';
  end if;
  if exists (select 1 from customer_refunds where order_id='60000000-0000-0000-0000-000000000005') then
    raise exception 'missing commission case created an unsupported customer refund';
  end if;
end
$missing_commission_refund_guard$;

-- Settled JajiGo earnings must not be refunded without a verified seller clawback.
insert into wallet_accounts(id,owner_id,business_id,pending_kobo,available_kobo)
values ('50000000-0000-0000-0000-000000000003',
        '10000000-0000-0000-0000-000000000001',
        '20000000-0000-0000-0000-000000000002',0,4500)
on conflict (owner_id,business_id) do update
set pending_kobo = 0, available_kobo = 4500;

insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values ('60000000-0000-0000-0000-000000000002',
        '10000000-0000-0000-0000-000000000001',
        '20000000-0000-0000-0000-000000000002',
        'accepted','pickup',5000,5000,'paid');
insert into commission_records(id,business_id,gross_kobo,rate_percent,commission_kobo,net_kobo,mode,settled,order_id)
values ('70000000-0000-0000-0000-000000000002',
        '20000000-0000-0000-0000-000000000002',5000,10,500,4500,
        'jajigo_collects',true,'60000000-0000-0000-0000-000000000002');

do $settled_refund_guard$
begin
  begin
    perform public.cancel_shopping_order_atomic(
      '60000000-0000-0000-0000-000000000002',null,
      '20000000-0000-0000-0000-000000000002','accepted','cancelled','settled earnings test'
    );
    raise exception 'expected settled earnings reversal failure';
  exception when others then
    if sqlerrm not like 'REFUND_REVERSAL_FAILED:%settled%' then raise; end if;
  end;
  if (select status from orders where id='60000000-0000-0000-0000-000000000002') <> 'accepted' then
    raise exception 'settled earnings failure did not roll back order status';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000003') <> 4500 then
    raise exception 'settled earnings failure changed seller available balance';
  end if;
  if (select count(*) from commission_records where id='70000000-0000-0000-0000-000000000002' and not voided) <> 1 then
    raise exception 'settled earnings failure voided commission record';
  end if;
end
$settled_refund_guard$;

-- A second initialized Paystack attempt must remain settleable after a paid order
-- is cancelled; its later verified charge must be refunded and audited exactly once.
insert into wallet_accounts(id,owner_id,business_id,pending_kobo,available_kobo)
values ('50000000-0000-0000-0000-000000000003',
        '10000000-0000-0000-0000-000000000001',
        '20000000-0000-0000-0000-000000000002',4500,0)
on conflict (owner_id,business_id) do update
set pending_kobo=4500,available_kobo=0;

insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values ('60000000-0000-0000-0000-000000000006',
        '10000000-0000-0000-0000-000000000001',
        '20000000-0000-0000-0000-000000000002',
        'accepted','pickup',5000,5000,'paid');

do $paid_order_abandoned_attempt_late_payment$
declare
  abandoned_payment uuid;
  settled_payment uuid;
  wallet_before bigint;
  result jsonb;
begin
  insert into payment_records(reference,marketplace,order_id,customer_id,amount_kobo,status,mode)
  values ('PAID-CANCEL-ABANDONED-1','shopping','60000000-0000-0000-0000-000000000006',
          '10000000-0000-0000-0000-000000000001',5000,'initialized','jajigo_collects')
  returning id into abandoned_payment;

  insert into payment_records(reference,marketplace,order_id,customer_id,amount_kobo,status,mode)
  values ('PAID-CANCEL-SETTLED-2','shopping','60000000-0000-0000-0000-000000000006',
          '10000000-0000-0000-0000-000000000001',5000,'success','jajigo_collects')
  returning id into settled_payment;

  insert into commission_records(id,business_id,payment_id,gross_kobo,rate_percent,commission_kobo,net_kobo,mode,settled,voided,order_id)
  values ('70000000-0000-0000-0000-000000000006',
          '20000000-0000-0000-0000-000000000002',settled_payment,5000,10,500,4500,
          'jajigo_collects',false,false,'60000000-0000-0000-0000-000000000006');

  select available_kobo into wallet_before from wallet_accounts
  where id='50000000-0000-0000-0000-000000000002';

  perform public.cancel_shopping_order_atomic(
    '60000000-0000-0000-0000-000000000006',
    '10000000-0000-0000-0000-000000000001',
    '20000000-0000-0000-0000-000000000002',
    'accepted','cancelled','paid order cancellation with abandoned attempt'
  );

  if (select status from payment_records where id=abandoned_payment) <> 'initialized' then
    raise exception 'cancellation incorrectly marked an uncharged attempt refunded';
  end if;
  if (select status from payment_records where id=settled_payment) <> 'refunded' then
    raise exception 'cancellation did not close the actually settled payment';
  end if;

  result := public.settle_payment('PAID-CANCEL-ABANDONED-1',5000,'test','{"amount":5000}'::jsonb);
  if result->>'status' <> 'refunded_to_wallet' then
    raise exception 'late abandoned attempt was not refunded: %',result;
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000002') <> wallet_before + 10000 then
    raise exception 'cancellation refund plus late-attempt refund did not reconcile';
  end if;
  if (select count(*) from customer_refunds cr
      where cr.payment_id=abandoned_payment and cr.order_id='60000000-0000-0000-0000-000000000006'
        and cr.kind='late_payment' and cr.amount_kobo=5000) <> 1 then
    raise exception 'late abandoned attempt did not create exactly one late_payment refund';
  end if;
  if (select count(*) from financial_audit_log
      where action='payment_refunded_to_wallet' and entity='payment_records'
        and entity_id=abandoned_payment::text) <> 1 then
    raise exception 'late abandoned attempt did not create exactly one audit event';
  end if;

  result := public.settle_payment('PAID-CANCEL-ABANDONED-1',5000,'test','{"amount":5000}'::jsonb);
  if result->>'status' <> 'already_settled' then
    raise exception 'late abandoned attempt replay was not idempotent: %',result;
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000002') <> wallet_before + 10000 then
    raise exception 'late abandoned attempt replay duplicated the wallet refund';
  end if;
end
$paid_order_abandoned_attempt_late_payment$;

-- Cancellation must reverse pending earnings only from the business's current owner's wallet.
-- A former owner's historical wallet for the same business must remain untouched.
insert into profiles(id) values ('10000000-0000-0000-0000-000000000090')
on conflict do nothing;
insert into businesses(id,owner_id,marketplace,name,verification)
values ('20000000-0000-0000-0000-000000000004',
        '10000000-0000-0000-0000-000000000001','shopping',
        'Cancellation Owner Isolation Shop','approved');
insert into wallet_accounts(id,owner_id,business_id,pending_kobo,available_kobo) values
 ('50000000-0000-0000-0000-0000000000f0','10000000-0000-0000-0000-000000000090','20000000-0000-0000-0000-000000000004',9999,0),
 ('50000000-0000-0000-0000-0000000000f1','10000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000004',4500,0);
insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values ('60000000-0000-0000-0000-000000000004',
        '10000000-0000-0000-0000-000000000001',
        '20000000-0000-0000-0000-000000000004',
        'accepted','pickup',5000,5000,'paid');
insert into commission_records(id,business_id,gross_kobo,rate_percent,commission_kobo,net_kobo,mode,settled,order_id)
values ('70000000-0000-0000-0000-000000000004',
        '20000000-0000-0000-0000-000000000004',5000,10,500,4500,
        'jajigo_collects',false,'60000000-0000-0000-0000-000000000004');

select public.cancel_shopping_order_atomic(
  '60000000-0000-0000-0000-000000000004',null,
  '20000000-0000-0000-0000-000000000004','accepted','cancelled','current-owner reversal test'
);

do $current_owner_refund_isolation$
begin
  if (select pending_kobo from wallet_accounts where id='50000000-0000-0000-0000-0000000000f1') <> 0 then
    raise exception 'cancellation did not reverse current owner pending earnings';
  end if;
  if (select pending_kobo from wallet_accounts where id='50000000-0000-0000-0000-0000000000f0') <> 9999 then
    raise exception 'cancellation touched former owner wallet';
  end if;
  if (select count(*) from wallet_transactions
      where wallet_id='50000000-0000-0000-0000-0000000000f1'
        and kind='adjustment' and amount_kobo=-4500) <> 1 then
    raise exception 'cancellation ledger reversal was not written to current owner wallet';
  end if;
  if (select count(*) from wallet_transactions
      where wallet_id='50000000-0000-0000-0000-0000000000f0') <> 0 then
    raise exception 'former owner wallet received a cancellation ledger entry';
  end if;
end
$current_owner_refund_isolation$;

-- Provider-collected payments require provider refund confirmation; JajiGo must not mint wallet credit.
insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values ('60000000-0000-0000-0000-000000000003',
        '10000000-0000-0000-0000-000000000001',
        '20000000-0000-0000-0000-000000000002',
        'accepted','pickup',5000,5000,'paid');
insert into commission_records(id,business_id,gross_kobo,rate_percent,commission_kobo,net_kobo,mode,settled,order_id)
values ('70000000-0000-0000-0000-000000000003',
        '20000000-0000-0000-0000-000000000002',5000,10,500,4500,
        'provider_collects',false,'60000000-0000-0000-0000-000000000003');

do $provider_refund_guard$
begin
  begin
    perform public.cancel_shopping_order_atomic(
      '60000000-0000-0000-0000-000000000003',null,
      '20000000-0000-0000-0000-000000000002','accepted','cancelled','provider refund test'
    );
    raise exception 'expected provider refund confirmation failure';
  exception when others then
    if sqlerrm not like 'REFUND_REVERSAL_FAILED:%provider-collected%' then raise; end if;
  end;
  if (select status from orders where id='60000000-0000-0000-0000-000000000003') <> 'accepted' then
    raise exception 'provider refund failure did not roll back order status';
  end if;
  if (select count(*) from commission_records where id='70000000-0000-0000-0000-000000000003' and not voided) <> 1 then
    raise exception 'provider refund failure voided commission record';
  end if;
end
$provider_refund_guard$;


-- A repeated successful Paystack webhook for an unsupported payment scope
-- must not credit the customer's wallet more than once.
update wallet_accounts
set available_kobo = 0
where id = '50000000-0000-0000-0000-000000000002';

insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values ('63000000-0000-0000-0000-000000000001',
        '10000000-0000-0000-0000-000000000001',
        '20000000-0000-0000-0000-000000000001',
        'pending','pickup',1200,1200,'unpaid');

insert into payment_records(reference,marketplace,order_id,customer_id,amount_kobo,status,mode)
values ('REFUND-RETRY-1','services',
        '63000000-0000-0000-0000-000000000001',
        '10000000-0000-0000-0000-000000000001',
        1200,'initialized','jajigo_collects');

do $refund_retry$
declare
  first_result jsonb;
  retry_result jsonb;
begin
  first_result := public.settle_payment('REFUND-RETRY-1',1200,'test','{}'::jsonb);
  retry_result := public.settle_payment('REFUND-RETRY-1',1200,'test','{}'::jsonb);

  if first_result->>'status' <> 'refunded_to_wallet' then
    raise exception 'unsupported payment scope was not returned to wallet';
  end if;
  if retry_result->>'status' <> 'already_settled' then
    raise exception 'repeated refund was not treated as already settled';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000002') <> 1200 then
    raise exception 'repeated webhook credited the customer wallet more than once';
  end if;
  if (select status from payment_records where reference='REFUND-RETRY-1') <> 'refunded' then
    raise exception 'payment record did not retain refunded status';
  end if;
  if (select count(*) from wallet_transactions wt
      join payment_records pr on pr.id=wt.payment_id
      where pr.reference='REFUND-RETRY-1'
        and wt.kind='refund'
        and wt.amount_kobo=1200
        and wt.wallet_id='50000000-0000-0000-0000-000000000002') <> 1 then
    raise exception 'unsupported-scope refund did not create exactly one matching wallet ledger entry';
  end if;
  if (select count(*) from customer_refunds cr
      join payment_records pr on pr.id=cr.payment_id
      where pr.reference='REFUND-RETRY-1'
        and cr.kind='unsupported_payment_scope'
        and cr.amount_kobo=1200) <> 1 then
    raise exception 'unsupported-scope refund did not create exactly one customer refund record';
  end if;
end
$refund_retry$;

-- Unsupported-scope payments also refund the actual verified charge, not the requested amount.
insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values ('63000000-0000-0000-0000-000000000003',
        '10000000-0000-0000-0000-000000000001',
        '20000000-0000-0000-0000-000000000001',
        'pending','pickup',1000,1000,'unpaid');

insert into payment_records(reference,marketplace,order_id,customer_id,amount_kobo,status,mode)
values ('UNSUPPORTED-UNDERPAID-1','services',
        '63000000-0000-0000-0000-000000000003',
        '10000000-0000-0000-0000-000000000001',
        900,'initialized','jajigo_collects');

do $unsupported_underpaid_refund$
declare result jsonb;
begin
  result := public.settle_payment('UNSUPPORTED-UNDERPAID-1',600,'test','{"amount":600}'::jsonb);
  if result->>'status' <> 'refunded_to_wallet' then
    raise exception 'unsupported underpayment was not refunded: %',result;
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000002') <> 1800 then
    raise exception 'unsupported underpayment refunded the requested amount instead of actual charge';
  end if;
  if (select count(*) from wallet_transactions wt
      join payment_records pr on pr.id=wt.payment_id
      where pr.reference='UNSUPPORTED-UNDERPAID-1'
        and wt.kind='refund'
        and wt.amount_kobo=600
        and wt.wallet_id='50000000-0000-0000-0000-000000000002') <> 1 then
    raise exception 'unsupported underpayment did not record exactly the actual charge in the wallet ledger';
  end if;
end
$unsupported_underpaid_refund$;

-- A verified underpayment must be refunded to the customer wallet, not stranded.
insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values ('63000000-0000-0000-0000-000000000002',
        '10000000-0000-0000-0000-000000000001',
        '20000000-0000-0000-0000-000000000001',
        'pending','pickup',2000,2000,'unpaid');

insert into payment_records(reference,marketplace,order_id,customer_id,amount_kobo,status,mode)
values ('UNDERPAID-REFUND-1','shopping',
        '63000000-0000-0000-0000-000000000002',
        '10000000-0000-0000-0000-000000000001',
        2000,'initialized','jajigo_collects');

do $underpaid_refund$
declare
  first_result jsonb;
  retry_result jsonb;
begin
  first_result := public.settle_payment('UNDERPAID-REFUND-1',1500,'test','{"amount":1500}'::jsonb);
  retry_result := public.settle_payment('UNDERPAID-REFUND-1',1500,'test','{"amount":1500}'::jsonb);

  if first_result->>'status' <> 'refunded_to_wallet' then
    raise exception 'verified underpayment was not refunded to wallet: %',first_result;
  end if;
  if retry_result->>'status' <> 'already_settled' then
    raise exception 'underpayment refund retry was not idempotent: %',retry_result;
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000002') <> 3300 then
    raise exception 'underpayment did not credit the actual charged amount exactly once';
  end if;
  if (select status from payment_records where reference='UNDERPAID-REFUND-1') <> 'refunded' then
    raise exception 'underpaid payment record was not marked refunded';
  end if;
  if (select count(*) from wallet_transactions wt
      join payment_records pr on pr.id=wt.payment_id
      where pr.reference='UNDERPAID-REFUND-1'
        and wt.kind='refund'
        and wt.amount_kobo=1500
        and wt.wallet_id='50000000-0000-0000-0000-000000000002') <> 1 then
    raise exception 'underpaid payment did not create exactly one matching actual-amount ledger entry';
  end if;
  if (select count(*) from customer_refunds cr
      join payment_records pr on pr.id=cr.payment_id
      where pr.reference='UNDERPAID-REFUND-1'
        and cr.kind='payment_amount_mismatch'
        and cr.amount_kobo=1500) <> 1 then
    raise exception 'underpaid payment did not create exactly one customer refund record';
  end if;
  if exists(select 1 from commission_records where order_id='63000000-0000-0000-0000-000000000002') then
    raise exception 'underpaid order incorrectly created seller earnings';
  end if;
end
$underpaid_refund$;


-- Withdrawal decisions: a manual paid action is blocked without Paystack proof.
-- Rejection restores the reserved balance once and is retry-safe.
insert into profiles(id,role,is_active)
values ('10000000-0000-0000-0000-000000000103','admin',true)
on conflict (id) do update set role='admin',is_active=true;

insert into wallet_accounts(id,owner_id,business_id,available_kobo,pending_kobo)
values ('50000000-0000-0000-0000-000000000103',
        '10000000-0000-0000-0000-000000000103',null,0,0);

insert into withdrawal_requests(id,wallet_id,amount_kobo,status)
values ('80000000-0000-0000-0000-000000000001',
        '50000000-0000-0000-0000-000000000103',2500,'pending');

do $withdrawal_paid_guard$
begin
  begin
    perform public.decide_withdrawal(
      '80000000-0000-0000-0000-000000000001',
      '10000000-0000-0000-0000-000000000103',
      'paid',null
    );
    raise exception 'expected payout transfer guard';
  exception when others then
    if sqlerrm <> 'payout_transfer_required' then raise; end if;
  end;
  if (select status from withdrawal_requests where id='80000000-0000-0000-0000-000000000001') <> 'pending' then
    raise exception 'unverified payout changed withdrawal status';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000103') <> 0 then
    raise exception 'unverified payout changed reserved wallet funds';
  end if;
end
$withdrawal_paid_guard$;

select public.decide_withdrawal(
  '80000000-0000-0000-0000-000000000001',
  '10000000-0000-0000-0000-000000000103',
  'reject','Bank details could not be verified'
);

do $withdrawal_reject_retry$
begin
  if (select status from withdrawal_requests where id='80000000-0000-0000-0000-000000000001') <> 'rejected' then
    raise exception 'withdrawal rejection was not persisted';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000103') <> 2500 then
    raise exception 'rejected withdrawal did not restore exact reserved balance';
  end if;
  if (select count(*) from wallet_transactions where wallet_id='50000000-0000-0000-0000-000000000103' and kind='adjustment') <> 1 then
    raise exception 'withdrawal rejection did not write exactly one ledger entry';
  end if;
  begin
    perform public.decide_withdrawal(
      '80000000-0000-0000-0000-000000000001',
      '10000000-0000-0000-0000-000000000103',
      'reject','Retry rejection'
    );
    raise exception 'expected already-decided guard';
  exception when others then
    if sqlerrm <> 'already_decided' then raise; end if;
  end;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000103') <> 2500 then
    raise exception 'repeated rejection credited wallet twice';
  end if;
  if (select count(*) from wallet_transactions where wallet_id='50000000-0000-0000-0000-000000000103' and kind='adjustment') <> 1 then
    raise exception 'repeated rejection wrote a duplicate ledger entry';
  end if;
end
$withdrawal_reject_retry$;

-- A legacy paid withdrawal without a stored Paystack reference must be
-- flagged for evidence review without changing its paid status or balance.
insert into withdrawal_requests(
 id,wallet_id,amount_kobo,status,paid_at,bank_code,account_number,account_name
) values (
 '80000000-0000-0000-0000-000000000002',
 '50000000-0000-0000-0000-000000000103',
 2500,'paid',now(),null,'0123456789','Test Account'
);

-- Paystack withdrawal state machine: exact matching, idempotency, and one-time release.
\i migrations/20261217_paystack_withdrawal_state_machine.sql

\i migrations/20261223160000_harden_paystack_withdrawal_events.sql

do $paystack_event_table_acl$
begin
  if not (select relrowsecurity from pg_class
          where oid='public.paystack_withdrawal_events'::regclass) then
    raise exception 'Paystack withdrawal events must have RLS enabled';
  end if;
  if has_table_privilege('anon','public.paystack_withdrawal_events','SELECT')
     or has_table_privilege('anon','public.paystack_withdrawal_events','INSERT')
     or has_table_privilege('authenticated','public.paystack_withdrawal_events','SELECT')
     or has_table_privilege('authenticated','public.paystack_withdrawal_events','INSERT')
     or has_table_privilege('service_role','public.paystack_withdrawal_events','SELECT')
     or has_table_privilege('service_role','public.paystack_withdrawal_events','INSERT') then
    raise exception 'Paystack event table must not be directly accessible by API roles';
  end if;
  if not has_function_privilege('service_role',
    'public.record_paystack_withdrawal_event(text,text,text,text,bigint,text,text,text,text,text,text)','EXECUTE') then
    raise exception 'trusted event RPC must remain executable by service_role';
  end if;
end
$paystack_event_table_acl$;


do $legacy_paid_transfer_evidence$
begin
  if (select status from withdrawal_requests where id='80000000-0000-0000-0000-000000000002') <> 'paid' then
    raise exception 'legacy paid withdrawal status was changed';
  end if;
  if (select transfer_status from withdrawal_requests where id='80000000-0000-0000-0000-000000000002') <> 'unknown' then
    raise exception 'legacy paid withdrawal without provider reference was not flagged unknown';
  end if;
  if (select transfer_reference from withdrawal_requests where id='80000000-0000-0000-0000-000000000002') is not null then
    raise exception 'legacy transfer reference was fabricated';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000103') <> 2500 then
    raise exception 'legacy payout evidence migration changed wallet funds';
  end if;
end
$legacy_paid_transfer_evidence$;

do $legacy_paid_transfer_reconcile$
declare result jsonb;
begin
  begin
    perform public.record_legacy_paid_withdrawal_verification(
      '80000000-0000-0000-0000-000000000002',
      '10000000-0000-0000-0000-000000000103',
      'legacy_ref_123456789','RCP_legacy_test','TRF_legacy_test',
      2499,'NGN','0123456789','044','success'
    );
    raise exception 'legacy transfer amount mismatch was accepted';
  exception when others then
    if sqlerrm <> 'legacy_transfer_verification_mismatch' then raise; end if;
  end;

  result := public.record_legacy_paid_withdrawal_verification(
    '80000000-0000-0000-0000-000000000002',
    '10000000-0000-0000-0000-000000000103',
    'legacy_ref_123456789','RCP_legacy_test','TRF_legacy_test',
    2500,'NGN','0123456789','044','success'
  );
  if result->>'status' <> 'legacy_transfer_verified' then
    raise exception 'legacy Paystack verification did not persist: %',result;
  end if;
  if (select status from withdrawal_requests where id='80000000-0000-0000-0000-000000000002') <> 'paid'
     or (select transfer_status from withdrawal_requests where id='80000000-0000-0000-0000-000000000002') <> 'success'
     or (select bank_code from withdrawal_requests where id='80000000-0000-0000-0000-000000000002') <> '044'
     or (select transfer_reference from withdrawal_requests where id='80000000-0000-0000-0000-000000000002') <> 'legacy_ref_123456789' then
    raise exception 'legacy payout verification did not preserve paid status and attach evidence';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000103') <> 2500 then
    raise exception 'legacy payout verification changed wallet balance';
  end if;
  if not exists(
    select 1 from financial_audit_log
    where action='legacy_withdrawal_transfer_verified'
      and entity_id='80000000-0000-0000-0000-000000000002'
  ) then raise exception 'legacy payout verification audit record missing'; end if;
end
$legacy_paid_transfer_reconcile$;
\i migrations/20261217_verified_withdrawal_bank_details.sql

do $internal_settlement_privileges$
begin
  if has_function_privilege('anon','public.refund_to_wallet(uuid,bigint,uuid,uuid,text,text)','EXECUTE')
     or has_function_privilege('authenticated','public.refund_to_wallet(uuid,bigint,uuid,uuid,text,text)','EXECUTE')
     or has_function_privilege('service_role','public.refund_to_wallet(uuid,bigint,uuid,uuid,text,text)','EXECUTE') then
    raise exception 'internal wallet refund helper is directly executable by an API role';
  end if;
  if has_function_privilege('anon','public.apply_settlement(uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.apply_settlement(uuid)','EXECUTE')
     or has_function_privilege('service_role','public.apply_settlement(uuid)','EXECUTE') then
    raise exception 'seller earnings settlement helper is directly executable by an API role';
  end if;
  if has_function_privilege('anon','public.settle_credit_order(uuid,uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.settle_credit_order(uuid,uuid)','EXECUTE')
     or has_function_privilege('service_role','public.settle_credit_order(uuid,uuid)','EXECUTE') then
    raise exception 'wallet-credit settlement helper is directly executable by an API role';
  end if;
  if has_function_privilege('anon','public.customer_wallet_id(uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.customer_wallet_id(uuid)','EXECUTE')
     or has_function_privilege('service_role','public.customer_wallet_id(uuid)','EXECUTE') then
    raise exception 'internal customer wallet lookup helper is directly executable by an API role';
  end if;
  if has_function_privilege('anon','public.get_pending_wallet_reconciliation(uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.get_pending_wallet_reconciliation(uuid)','EXECUTE')
     or not has_function_privilege('service_role','public.get_pending_wallet_reconciliation(uuid)','EXECUTE') then
    raise exception 'wallet reconciliation report must be service-role-only';
  end if;
  if has_function_privilege('anon','public.record_legacy_paid_withdrawal_verification(uuid,uuid,text,text,text,bigint,text,text,text,text)','EXECUTE')
     or has_function_privilege('authenticated','public.record_legacy_paid_withdrawal_verification(uuid,uuid,text,text,text,bigint,text,text,text,text)','EXECUTE')
     or not has_function_privilege('service_role','public.record_legacy_paid_withdrawal_verification(uuid,uuid,text,text,text,bigint,text,text,text,text)','EXECUTE') then
    raise exception 'legacy withdrawal evidence RPC must be service-role-only';
  end if;
end
$internal_settlement_privileges$;

-- Seller withdrawal requests must persist the verified bank code.
update wallet_accounts
set pending_kobo=0,available_kobo=100000
where owner_id='10000000-0000-0000-0000-000000000001'
  and business_id='20000000-0000-0000-0000-000000000001';
do $seller_wallet_exists$
begin
  if not exists(
    select 1 from wallet_accounts
    where owner_id='10000000-0000-0000-0000-000000000001'
      and business_id='20000000-0000-0000-0000-000000000001'
  ) then raise exception 'seller wallet fixture missing'; end if;
end
$seller_wallet_exists$;

do $seller_bank_details$
declare wid uuid;
begin
  begin
    perform public.request_seller_withdrawal_for_business(
      '10000000-0000-0000-0000-000000000001',
      '20000000-0000-0000-0000-000000000001',
      50000,'Test Bank',null,'0123456789','Test Account'
    );
    raise exception 'seller withdrawal without bank code should fail';
  exception when others then
    if sqlerrm <> 'bank_details_incomplete' then raise; end if;
  end;

  wid := public.request_seller_withdrawal_for_business(
    '10000000-0000-0000-0000-000000000001',
    '20000000-0000-0000-0000-000000000001',
    50000,'Test Bank','044','0123456789','Test Account'
  );
  if (select bank_code from withdrawal_requests where id=wid) <> '044' then
    raise exception 'seller withdrawal did not persist Paystack bank code';
  end if;
  if (select account_number from withdrawal_requests where id=wid) <> '0123456789' then
    raise exception 'seller withdrawal did not persist verified account number';
  end if;
  if (select available_kobo from wallet_accounts where owner_id='10000000-0000-0000-0000-000000000001' and business_id='20000000-0000-0000-0000-000000000001') <> 50000 then
    raise exception 'seller withdrawal did not reserve wallet funds';
  end if;
end
$seller_bank_details$;


-- Use a second customer so payout tests do not collide with the checkout wallet.
insert into profiles(id) values ('10000000-0000-0000-0000-000000000002');
insert into wallet_accounts(id,owner_id,business_id,pending_kobo,available_kobo)
values ('50000000-0000-0000-0000-000000000004',
        '10000000-0000-0000-0000-000000000002',null,0,100000);

insert into withdrawal_requests(
  id,wallet_id,amount_kobo,bank_name,bank_code,account_number,account_name
) values (
  '81000000-0000-0000-0000-000000000001',
  '50000000-0000-0000-0000-000000000004',
  25000,'Test Bank','044','0123456789','Test Account'
);
update wallet_accounts set available_kobo=75000
where id='50000000-0000-0000-0000-000000000004';

do $prepare_success$
declare result jsonb;
begin
  result := public.prepare_withdrawal_transfer(
    '81000000-0000-0000-0000-000000000001',
    '10000000-0000-0000-0000-000000000099',
    'jajigo_wd_success_000001','RCP_test_success',null
  );
  if result->>'status' <> 'prepared' then raise exception 'first transfer preparation failed: %',result; end if;
  result := public.set_withdrawal_transfer_state(
    '81000000-0000-0000-0000-000000000001',
    '10000000-0000-0000-0000-000000000099',
    'jajigo_wd_success_000001','otp','TRF_test_success'
  );
  if result->>'status' <> 'otp' then raise exception 'OTP state was not persisted: %',result; end if;
  result := public.prepare_withdrawal_transfer(
    '81000000-0000-0000-0000-000000000001',
    '10000000-0000-0000-0000-000000000099',
    'jajigo_wd_success_000001','RCP_test_success',null
  );
  if result->>'status' <> 'already_prepared' then raise exception 'same transfer preparation was not idempotent: %',result; end if;
end
$prepare_success$;

do $success_event$
declare result jsonb;
begin
  result := public.record_paystack_withdrawal_event(
    repeat('a',64),'transfer.success','jajigo_wd_success_000001','success',
    25000,'NGN','RCP_test_success','0123456789','044','TRF_test_success',null
  );
  if result->>'status' <> 'success_verified' then raise exception 'verified success failed: %',result; end if;
  result := public.record_paystack_withdrawal_event(
    repeat('a',64),'transfer.success','jajigo_wd_success_000001','success',
    25000,'NGN','RCP_test_success','0123456789','044','TRF_test_success',null
  );
  if result->>'status' <> 'success_verified' or coalesce((result->>'duplicate')::boolean,false) is not true then raise exception 'duplicate success event did not preserve its terminal outcome: %',result; end if;
  if (select status from withdrawal_requests where id='81000000-0000-0000-0000-000000000001') <> 'paid' then
    raise exception 'verified success did not mark withdrawal paid';
  end if;
  if (select transfer_status from withdrawal_requests where id='81000000-0000-0000-0000-000000000001') <> 'success' then
    raise exception 'verified transfer status was not saved';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000004') <> 75000 then
    raise exception 'successful payout unexpectedly changed wallet balance';
  end if;
  if exists(select 1 from wallet_transactions where wallet_id='50000000-0000-0000-0000-000000000004' and kind='adjustment') then
    raise exception 'successful payout wrote a refund adjustment';
  end if;
end
$success_event$;

-- A repeated non-final verification must remain retryable, and a later
-- verified success with a new state fingerprint must still be processed.
insert into withdrawal_requests(
  id,wallet_id,amount_kobo,bank_name,bank_code,account_number,account_name
) values (
  '81000000-0000-0000-0000-000000000010',
  '50000000-0000-0000-0000-000000000004',
  10000,'Test Bank','044','0123456789','Test Account'
);
update wallet_accounts set available_kobo=65000
where id='50000000-0000-0000-0000-000000000004';

do $retry_non_final_event$
declare
  result jsonb;
begin
  perform public.prepare_withdrawal_transfer(
    '81000000-0000-0000-0000-000000000010',
    '10000000-0000-0000-0000-000000000099',
    'jajigo_wd_retry_nonfinal_004','RCP_test_retry',null
  );
  result := public.record_paystack_withdrawal_event(
    repeat('8',64),'transfer.success','jajigo_wd_retry_nonfinal_004','pending',
    10000,'NGN','RCP_test_retry','0123456789','044','TRF_test_retry',null
  );
  if result->>'status' <> 'non_final' then raise exception 'initial pending webhook was not retryable: %',result; end if;

  result := public.record_paystack_withdrawal_event(
    repeat('8',64),'transfer.success','jajigo_wd_retry_nonfinal_004','pending',
    10000,'NGN','RCP_test_retry','0123456789','044','TRF_test_retry',null
  );
  if result->>'status' <> 'non_final' or coalesce((result->>'duplicate')::boolean,false) is not true then
    raise exception 'duplicate pending webhook was incorrectly acknowledged: %',result;
  end if;

  result := public.record_paystack_withdrawal_event(
    repeat('9',64),'transfer.success','jajigo_wd_retry_nonfinal_004','success',
    10000,'NGN','RCP_test_retry','0123456789','044','TRF_test_retry',null
  );
  if result->>'status' <> 'success_verified' then
    raise exception 'later verified success was suppressed after pending replay: %',result;
  end if;
  if (select status from withdrawal_requests where id='81000000-0000-0000-0000-000000000010') <> 'paid' then
    raise exception 'later verified success did not mark the withdrawal paid';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000004') <> 65000 then
    raise exception 'non-final webhook replay changed available wallet funds';
  end if;
end
$retry_non_final_event$;

-- A verified failure returns a reservation once, even if another final event arrives.
insert into withdrawal_requests(
  id,wallet_id,amount_kobo,bank_name,bank_code,account_number,account_name
) values (
  '81000000-0000-0000-0000-000000000002',
  '50000000-0000-0000-0000-000000000004',
  30000,'Test Bank','044','0123456789','Test Account'
);
update wallet_accounts set available_kobo=45000
where id='50000000-0000-0000-0000-000000000004';

do $failure_event$
declare result jsonb;
begin
  perform public.prepare_withdrawal_transfer(
    '81000000-0000-0000-0000-000000000002',
    '10000000-0000-0000-0000-000000000099',
    'jajigo_wd_failure_000002','RCP_test_failure',null
  );
  result := public.record_paystack_withdrawal_event(
    repeat('b',64),'transfer.failed','jajigo_wd_failure_000002','failed',
    30000,'NGN','RCP_test_failure','0123456789','044','TRF_test_failure','Bank rejected transfer'
  );
  if result->>'status' <> 'funds_released' then raise exception 'verified failure did not release funds: %',result; end if;
  result := public.record_paystack_withdrawal_event(
    repeat('c',64),'transfer.failed','jajigo_wd_failure_000002','failed',
    30000,'NGN','RCP_test_failure','0123456789','044','TRF_test_failure','Repeated failure'
  );
  if result->>'status' <> 'already_released' then raise exception 'second failure event released funds again: %',result; end if;
  if (select status from withdrawal_requests where id='81000000-0000-0000-0000-000000000002') <> 'rejected' then
    raise exception 'failed transfer did not reject withdrawal';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000004') <> 75000 then
    raise exception 'failed transfer did not restore exact reserved amount';
  end if;
  if (select count(*) from wallet_transactions where wallet_id='50000000-0000-0000-0000-000000000004' and kind='adjustment') <> 1 then
    raise exception 'failed transfer did not write exactly one refund ledger row';
  end if;
end
$failure_event$;

-- A transfer reversal after verified success restores funds exactly once.
insert into withdrawal_requests(
  id,wallet_id,amount_kobo,bank_name,bank_code,account_number,account_name
) values (
  '81000000-0000-0000-0000-000000000003',
  '50000000-0000-0000-0000-000000000004',
  10000,'Test Bank','044','0123456789','Test Account'
);
update wallet_accounts set available_kobo=65000
where id='50000000-0000-0000-0000-000000000004';

do $reversal_event$
declare result jsonb;
begin
  perform public.prepare_withdrawal_transfer(
    '81000000-0000-0000-0000-000000000003',
    '10000000-0000-0000-0000-000000000099',
    'jajigo_wd_reverse_000003','RCP_test_reverse',null
  );
  result := public.record_paystack_withdrawal_event(
    repeat('d',64),'transfer.success','jajigo_wd_reverse_000003','success',
    10000,'NGN','RCP_test_reverse','0123456789','044','TRF_test_reverse',null
  );
  if result->>'status' <> 'success_verified' then raise exception 'reversal setup success failed: %',result; end if;
  result := public.record_paystack_withdrawal_event(
    repeat('e',64),'transfer.reversed','jajigo_wd_reverse_000003','reversed',
    10000,'NGN','RCP_test_reverse','0123456789','044','TRF_test_reverse','Transfer reversed'
  );
  if result->>'status' <> 'funds_released' then raise exception 'verified reversal did not restore funds: %',result; end if;
  if (select status from withdrawal_requests where id='81000000-0000-0000-0000-000000000003') <> 'rejected' then
    raise exception 'reversed transfer did not move withdrawal out of paid state';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000004') <> 75000 then
    raise exception 'reversal did not restore reserved funds';
  end if;
  if (select count(*) from wallet_transactions where wallet_id='50000000-0000-0000-0000-000000000004' and kind='adjustment') <> 2 then
    raise exception 'reversal did not add exactly one refund ledger row';
  end if;
end
$reversal_event$;

-- A mismatched amount and an in-flight manual rejection both fail closed.
insert into withdrawal_requests(
  id,wallet_id,amount_kobo,bank_name,bank_code,account_number,account_name
) values (
  '81000000-0000-0000-0000-000000000004',
  '50000000-0000-0000-0000-000000000004',
  5000,'Test Bank','044','0123456789','Test Account'
);
update wallet_accounts set available_kobo=70000
where id='50000000-0000-0000-0000-000000000004';

do $mismatch_event$
declare result jsonb;
begin
  perform public.prepare_withdrawal_transfer(
    '81000000-0000-0000-0000-000000000004',
    '10000000-0000-0000-0000-000000000099',
    'jajigo_wd_mismatch_000004','RCP_test_mismatch',null
  );
  result := public.record_paystack_withdrawal_event(
    repeat('f',64),'transfer.success','jajigo_wd_mismatch_000004','success',
    5001,'NGN','RCP_test_mismatch','0123456789','044','TRF_test_mismatch',null
  );
  if result->>'status' <> 'verification_mismatch' then raise exception 'amount mismatch was not rejected: %',result; end if;
  result := public.record_paystack_withdrawal_event(
    repeat('2',64),'transfer.success','jajigo_wd_mismatch_000004','success',
    null,'NGN','RCP_test_mismatch','0123456789','044','TRF_test_mismatch',null
  );
  if result->>'status' <> 'verification_mismatch' then raise exception 'null amount was not rejected: %',result; end if;
  begin
    perform public.decide_withdrawal(
      '81000000-0000-0000-0000-000000000004',
      '10000000-0000-0000-0000-000000000099',
      'reject','Manual review'
    );
    raise exception 'manual rejection should be blocked while transfer is pending';
  exception when others then
    if sqlerrm <> 'transfer_in_progress' then raise; end if;
  end;
  if (select status from withdrawal_requests where id='81000000-0000-0000-0000-000000000004') <> 'pending' then
    raise exception 'blocked manual rejection changed withdrawal state';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000004') <> 70000 then
    raise exception 'mismatched transfer changed reserved wallet balance';
  end if;
end
$mismatch_event$;


-- Unknown provider states freeze the withdrawal; they must not release reserved money.
insert into withdrawal_requests(
  id,wallet_id,amount_kobo,bank_name,bank_code,account_number,account_name
) values (
  '81000000-0000-0000-0000-000000000005',
  '50000000-0000-0000-0000-000000000004',
  3000,'Test Bank','044','0123456789','Test Account'
);
update wallet_accounts set available_kobo=67000
where id='50000000-0000-0000-0000-000000000004';

do $unknown_event$
declare result jsonb;
begin
  perform public.prepare_withdrawal_transfer(
    '81000000-0000-0000-0000-000000000005',
    '10000000-0000-0000-0000-000000000099',
    'jajigo_wd_unknown_000005','RCP_test_unknown',null
  );
  result := public.record_paystack_withdrawal_event(
    repeat('1',64),'transfer.future','jajigo_wd_unknown_000005','unknown',
    3000,'NGN','RCP_test_unknown','0123456789','044','TRF_test_unknown',null
  );
  if result->>'status' <> 'unknown_status' then raise exception 'unknown provider status was not frozen: %',result; end if;
  begin
    perform public.decide_withdrawal(
      '81000000-0000-0000-0000-000000000005',
      '10000000-0000-0000-0000-000000000099',
      'reject','Manual review'
    );
    raise exception 'unknown transfer must not be manually rejected';
  exception when others then
    if sqlerrm <> 'transfer_in_progress' then raise; end if;
  end;
  if (select status from withdrawal_requests where id='81000000-0000-0000-0000-000000000005') <> 'pending' then
    raise exception 'unknown transfer changed withdrawal status';
  end if;
  if (select transfer_status from withdrawal_requests where id='81000000-0000-0000-0000-000000000005') <> 'unknown' then
    raise exception 'unknown transfer state was not persisted';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000004') <> 67000 then
    raise exception 'unknown transfer released reserved funds';
  end if;
end
$unknown_event$;



-- Delayed webhook deliveries must not thaw an unknown transfer or regress OTP.
do $unknown_stale_event$
declare result jsonb;
begin
  result := public.record_paystack_withdrawal_event(
    repeat('3',64),'transfer.pending','jajigo_wd_unknown_000005','pending',
    3000,'NGN','RCP_test_unknown','0123456789','044','TRF_test_unknown',null
  );
  if result->>'status' <> 'unknown_state_frozen' then
    raise exception 'stale webhook unexpectedly thawed unknown state: %',result;
  end if;
  if (select transfer_status from withdrawal_requests where id='81000000-0000-0000-0000-000000000005') <> 'unknown' then
    raise exception 'stale webhook changed unknown transfer state';
  end if;
end
$unknown_stale_event$;

insert into withdrawal_requests(
  id,wallet_id,amount_kobo,bank_name,bank_code,account_number,account_name
) values (
  '81000000-0000-0000-0000-000000000007',
  '50000000-0000-0000-0000-000000000004',
  2000,'Test Bank','044','0123456789','Test Account'
);

do $otp_monotonic$
declare result jsonb;
begin
  perform public.prepare_withdrawal_transfer(
    '81000000-0000-0000-0000-000000000007',
    '10000000-0000-0000-0000-000000000099',
    'jajigo_wd_monotonic_000007','RCP_test_monotonic',null
  );
  perform public.set_withdrawal_transfer_state(
    '81000000-0000-0000-0000-000000000007',
    '10000000-0000-0000-0000-000000000099',
    'jajigo_wd_monotonic_000007','otp','TRF_test_monotonic'
  );
  begin
    perform public.set_withdrawal_transfer_state(
      '81000000-0000-0000-0000-000000000007',
      '10000000-0000-0000-0000-000000000099',
      'jajigo_wd_monotonic_000007','pending','TRF_test_monotonic'
    );
    raise exception 'OTP state must not regress to pending';
  exception when others then
    if sqlerrm <> 'transfer_state_regression' then raise; end if;
  end;
  result := public.record_paystack_withdrawal_event(
    repeat('4',64),'transfer.pending','jajigo_wd_monotonic_000007','pending',
    2000,'NGN','RCP_test_monotonic','0123456789','044','TRF_test_monotonic',null
  );
  if result->>'status' <> 'stale_non_final' then
    raise exception 'stale pending webhook was not ignored: %',result;
  end if;
  if (select transfer_status from withdrawal_requests where id='81000000-0000-0000-0000-000000000007') <> 'otp' then
    raise exception 'stale pending webhook regressed OTP state';
  end if;
end
$otp_monotonic$;
 
-- A repeated signed webhook can produce a new verified-state fingerprint when
-- Paystack's verification API moves from pending to success.
insert into withdrawal_requests(
  id,wallet_id,amount_kobo,bank_name,bank_code,account_number,account_name
) values (
  '81000000-0000-0000-0000-000000000009',
  '50000000-0000-0000-0000-000000000004',
  1000,'Test Bank','044','0123456789','Test Account'
);
do $verified_state_fingerprint$
declare result jsonb;
begin
  perform public.prepare_withdrawal_transfer(
    '81000000-0000-0000-0000-000000000009',
    '10000000-0000-0000-0000-000000000099',
    'jajigo_wd_retry_000009','RCP_test_retry',null
  );
  result := public.record_paystack_withdrawal_event(
    repeat('6',64),'transfer.success','jajigo_wd_retry_000009','pending',
    1000,'NGN','RCP_test_retry','0123456789','044','TRF_test_retry',null
  );
  if result->>'status' <> 'non_final' then
    raise exception 'first pending verification was not recorded as non-final: %',result;
  end if;
  result := public.record_paystack_withdrawal_event(
    repeat('7',64),'transfer.success','jajigo_wd_retry_000009','success',
    1000,'NGN','RCP_test_retry','0123456789','044','TRF_test_retry',null
  );
  if result->>'status' <> 'success_verified' then
    raise exception 'new verified-state fingerprint did not apply later success: %',result;
  end if;
  result := public.record_paystack_withdrawal_event(
    repeat('7',64),'transfer.success','jajigo_wd_retry_000009','success',
    1000,'NGN','RCP_test_retry','0123456789','044','TRF_test_retry',null
  );
  if result->>'status' <> 'success_verified' or coalesce((result->>'duplicate')::boolean,false) is not true then
    raise exception 'duplicate terminal verified-state fingerprint did not preserve its verified outcome: %',result;
  end if;
  if (select status from withdrawal_requests where id='81000000-0000-0000-0000-000000000009') <> 'paid' then
    raise exception 'verified-state fingerprint did not settle the withdrawal';
  end if;
end
$verified_state_fingerprint$;


-- A manual rejection of a transfer that was never prepared refunds once and records the release.
insert into withdrawal_requests(
  id,wallet_id,amount_kobo,bank_name,bank_code,account_number,account_name
) values (
  '81000000-0000-0000-0000-000000000006',
  '50000000-0000-0000-0000-000000000004',
  4000,'Test Bank','044','0123456789','Test Account'
);
update wallet_accounts set available_kobo=63000
where id='50000000-0000-0000-0000-000000000004';

do $manual_reject$
declare result jsonb;
begin
  result := public.decide_withdrawal(
    '81000000-0000-0000-0000-000000000006',
    '10000000-0000-0000-0000-000000000099',
    'reject','Beneficiary details need correction'
  );
  if result->>'status' <> 'reject' then raise exception 'manual rejection failed: %',result; end if;
  if (select funds_released_at from withdrawal_requests where id='81000000-0000-0000-0000-000000000006') is null then
    raise exception 'manual rejection did not record funds release';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000004') <> 67000 then
    raise exception 'manual rejection did not restore the reserved amount';
  end if;
  begin
    perform public.decide_withdrawal(
      '81000000-0000-0000-0000-000000000006',
      '10000000-0000-0000-0000-000000000099',
      'reject','Duplicate rejection'
    );
    raise exception 'second manual rejection should fail';
  exception when others then
    if sqlerrm <> 'already_decided' then raise; end if;
  end;
  if (select count(*) from wallet_transactions where wallet_id='50000000-0000-0000-0000-000000000004' and kind='adjustment') <> 3 then
    raise exception 'manual rejection retry duplicated the wallet refund';
  end if;
end
$manual_reject$;

-- A definitive Paystack initiation rejection plus a verify-not-found result
-- can release the reservation once; ambiguous failures cannot use this RPC.
insert into withdrawal_requests(
  id,wallet_id,amount_kobo,bank_name,bank_code,account_number,account_name
) values (
  '81000000-0000-0000-0000-000000000008',
  '50000000-0000-0000-0000-000000000004',
  2000,'Test Bank','044','0123456789','Test Account'
);
update wallet_accounts set available_kobo=65000
where id='50000000-0000-0000-0000-000000000004';

do $uncreated_transfer$
declare result jsonb;
begin
  perform public.prepare_withdrawal_transfer(
    '81000000-0000-0000-0000-000000000008',
    '10000000-0000-0000-0000-000000000099',
    'jajigo_wd_uncreated_000008','RCP_test_uncreated',null
  );
  result := public.release_uncreated_withdrawal_transfer(
    '81000000-0000-0000-0000-000000000008',
    '10000000-0000-0000-0000-000000000099',
    'jajigo_wd_uncreated_000008','Paystack insufficient balance; verify returned not found'
  );
  if result->>'status' <> 'funds_released' then raise exception 'uncreated transfer reservation was not released: %',result; end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000004') <> 67000 then
    raise exception 'uncreated transfer failure did not restore exact funds';
  end if;
  begin
    perform public.release_uncreated_withdrawal_transfer(
      '81000000-0000-0000-0000-000000000008',
      '10000000-0000-0000-0000-000000000099',
      'jajigo_wd_uncreated_000008','Duplicate release'
    );
    raise exception 'uncreated transfer reservation was released twice';
  exception when others then
    if sqlerrm <> 'withdrawal_not_payable' then raise; end if;
  end;
  if (select count(*) from wallet_transactions where wallet_id='50000000-0000-0000-0000-000000000004' and kind='adjustment') <> 4 then
    raise exception 'uncreated transfer retry duplicated the refund ledger';
  end if;
end
$uncreated_transfer$;

-- A partially refunded payment is terminal for settlement: duplicate
-- verification must not create another seller credit or wallet refund.
insert into profiles(id) values ('10000000-0000-0000-0000-000000000009') on conflict do nothing;
insert into wallet_accounts(id,owner_id,business_id,available_kobo,pending_kobo)
values ('50000000-0000-0000-0000-000000000009',
        '10000000-0000-0000-0000-000000000009',null,0,0);
insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values ('63000000-0000-0000-0000-000000000009',
        '10000000-0000-0000-0000-000000000009',
        '20000000-0000-0000-0000-000000000001',
        'pending','pickup',1000,1000,'unpaid');
insert into payment_records(reference,marketplace,order_id,customer_id,amount_kobo,status,mode)
values ('PARTIAL-REFUND-TERMINAL-1','shopping',
        '63000000-0000-0000-0000-000000000009',
        '10000000-0000-0000-0000-000000000009',
        1000,'partially_refunded','jajigo_collects');

do $partial_refund_terminal$
declare result jsonb;
begin
  result := public.settle_payment('PARTIAL-REFUND-TERMINAL-1',1000,'test','{}'::jsonb);
  if result->>'status' <> 'already_settled' then
    raise exception 'partially refunded payment was not treated as terminal: %',result;
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000009') <> 0 then
    raise exception 'partially refunded retry incorrectly credited customer wallet';
  end if;
  if exists(select 1 from commission_records where order_id='63000000-0000-0000-0000-000000000009') then
    raise exception 'partially refunded retry incorrectly credited seller';
  end if;
end
$partial_refund_terminal$;


-- Read-only pending wallet reconciliation: match exact ledgers, flag drift,
-- and refuse non-admin callers without mutating any balance.
insert into profiles(id,role) values
 ('10000000-0000-0000-0000-000000000090','customer'),
 ('10000000-0000-0000-0000-000000000091','customer'),
 ('10000000-0000-0000-0000-000000000092','customer'),
 ('10000000-0000-0000-0000-000000000093','customer'),
 ('10000000-0000-0000-0000-000000000094','customer'),
 ('10000000-0000-0000-0000-000000000099','admin')
on conflict(id) do update set role=excluded.role;

insert into businesses(id,owner_id,marketplace,name,verification) values
 ('20000000-0000-0000-0000-000000000090','10000000-0000-0000-0000-000000000090','shopping','Reconciliation Match','approved'),
 ('20000000-0000-0000-0000-000000000091','10000000-0000-0000-0000-000000000091','shopping','Reconciliation Drift','approved'),
 ('20000000-0000-0000-0000-000000000092','10000000-0000-0000-0000-000000000092','shopping','Reconciliation Missing Wallet','approved'),
 ('20000000-0000-0000-0000-000000000093','10000000-0000-0000-0000-000000000093','shopping','Reconciliation Former Owner Wallet','approved')
on conflict(id) do nothing;

insert into wallet_accounts(id,owner_id,business_id,pending_kobo,available_kobo) values
 ('50000000-0000-0000-0000-000000000090','10000000-0000-0000-0000-000000000090','20000000-0000-0000-0000-000000000090',5000,0),
 ('50000000-0000-0000-0000-000000000091','10000000-0000-0000-0000-000000000091','20000000-0000-0000-0000-000000000091',7000,0),
 ('50000000-0000-0000-0000-000000000093','10000000-0000-0000-0000-000000000094','20000000-0000-0000-0000-000000000093',1000,0)
on conflict(id) do nothing;

insert into commission_records(business_id,gross_kobo,rate_percent,commission_kobo,net_kobo,mode,settled,voided)
values
 ('20000000-0000-0000-0000-000000000090',5000,10,500,5000,'jajigo_collects',false,false),
 ('20000000-0000-0000-0000-000000000091',5000,10,500,5000,'jajigo_collects',false,false),
 ('20000000-0000-0000-0000-000000000092',3000,10,300,3000,'jajigo_collects',false,false);

do $pending_wallet_reconciliation$
declare
  rows_found integer;
  mismatch record;
  missing record;
begin
  select count(*) into rows_found
  from public.get_pending_wallet_reconciliation('10000000-0000-0000-0000-000000000099')
  where business_id in (
    '20000000-0000-0000-0000-000000000090',
    '20000000-0000-0000-0000-000000000091',
    '20000000-0000-0000-0000-000000000092',
    '20000000-0000-0000-0000-000000000093'
  );
  if rows_found <> 3 then
    raise exception 'expected exactly three wallet reconciliation issues, got %',rows_found;
  end if;

  select * into mismatch
  from public.get_pending_wallet_reconciliation('10000000-0000-0000-0000-000000000099')
  where business_id='20000000-0000-0000-0000-000000000091';
  if mismatch.actual_pending_kobo <> 7000 or mismatch.expected_pending_kobo <> 5000
     or mismatch.variance_kobo <> 2000 or mismatch.issue <> 'pending_balance_mismatch' then
    raise exception 'pending wallet mismatch report is incorrect: %',row_to_json(mismatch);
  end if;

  select * into missing
  from public.get_pending_wallet_reconciliation('10000000-0000-0000-0000-000000000099')
  where business_id='20000000-0000-0000-0000-000000000092';
  if missing.wallet_id is not null or missing.actual_pending_kobo <> 0
     or missing.expected_pending_kobo <> 3000 or missing.variance_kobo <> -3000
     or missing.issue <> 'missing_business_wallet' then
    raise exception 'missing business wallet report is incorrect: %',row_to_json(missing);
  end if;

  if exists (
    select 1 from public.get_pending_wallet_reconciliation('10000000-0000-0000-0000-000000000099')
    where business_id='20000000-0000-0000-0000-000000000090'
  ) then
    raise exception 'balanced business wallet was reported as a mismatch';
  end if;

  if not exists (
    select 1 from public.get_pending_wallet_reconciliation('10000000-0000-0000-0000-000000000099')
    where business_id='20000000-0000-0000-0000-000000000093'
      and wallet_id='50000000-0000-0000-0000-000000000093'
      and actual_pending_kobo=1000
      and expected_pending_kobo=0
      and issue='wallet_owner_mismatch'
  ) then
    raise exception 'pending funds in a former business-owner wallet were not flagged';
  end if;

  begin
    perform * from public.get_pending_wallet_reconciliation('10000000-0000-0000-0000-000000000090');
    raise exception 'non-admin was allowed to run wallet reconciliation';
  exception when insufficient_privilege then
    null;
  end;

  update profiles set is_active=false where id='10000000-0000-0000-0000-000000000099';
  begin
    perform * from public.get_pending_wallet_reconciliation('10000000-0000-0000-0000-000000000099');
    raise exception 'inactive admin was allowed to run pending wallet reconciliation';
  exception when insufficient_privilege then
    null;
  end;
  update profiles set is_active=true where id='10000000-0000-0000-0000-000000000099';

  if (select pending_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000091') <> 7000 then
    raise exception 'read-only reconciliation modified a wallet balance';
  end if;
end
$pending_wallet_reconciliation$;


-- Multi-business earnings release must credit only the current owner's wallet.
insert into profiles(id) values
 ('10000000-0000-0000-0000-000000000098'),
 ('10000000-0000-0000-0000-000000000099')
on conflict do nothing;
insert into businesses(id,owner_id,marketplace,name) values
 ('20000000-0000-0000-0000-000000000098',
  '10000000-0000-0000-0000-000000000099','shopping','Ownership Transfer Shop');
insert into wallet_accounts(id,owner_id,business_id,pending_kobo,available_kobo) values
 ('50000000-0000-0000-0000-000000000098',
  '10000000-0000-0000-0000-000000000098',
  '20000000-0000-0000-0000-000000000098',700,200),
 ('50000000-0000-0000-0000-000000000095',
  '10000000-0000-0000-0000-000000000099',
  '20000000-0000-0000-0000-000000000098',500,100);
insert into orders(
 id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo
) values (
 '40000000-0000-0000-0000-000000000098',
 '10000000-0000-0000-0000-000000000001',
 '20000000-0000-0000-0000-000000000098',
 'pending','delivery',500,500
);
insert into commission_records(
 id,payment_id,order_id,business_id,gross_kobo,rate_percent,commission_kobo,net_kobo,mode
) values (
 '60000000-0000-0000-0000-000000000098',
 '70000000-0000-0000-0000-000000000098',
 '40000000-0000-0000-0000-000000000098',
 '20000000-0000-0000-0000-000000000098',
 500,0,0,500,'jajigo_collects'
);
create trigger orders_release_earnings_test_trg
after update of status on public.orders
for each row execute function public.release_order_earnings();

update orders set status='delivered'
where id='40000000-0000-0000-0000-000000000098';

do $multi_business_release$
begin
  if (select pending_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000095') <> 0
     or (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000095') <> 600 then
    raise exception 'earnings were not credited to the current-owner business wallet';
  end if;
  if (select pending_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000098') <> 700
     or (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000098') <> 200 then
    raise exception 'earnings release changed the former owner wallet';
  end if;
  if not exists(
    select 1 from wallet_transactions
    where wallet_id='50000000-0000-0000-0000-000000000095'
      and payment_id='70000000-0000-0000-0000-000000000098'
      and kind='earning_released' and amount_kobo=500
  ) then raise exception 'current-owner earnings ledger entry is missing'; end if;
  if not (select settled from commission_records where id='60000000-0000-0000-0000-000000000098') then
    raise exception 'commission was not marked settled'; end if;
end
$multi_business_release$;

-- Missing current-owner wallet and insufficient pending balance must fail
-- atomically, leaving the order and commission unsettled.
insert into businesses(id,owner_id,marketplace,name) values
 ('20000000-0000-0000-0000-000000000097',
  '10000000-0000-0000-0000-000000000099','shopping','Missing Wallet Shop');
insert into orders(
 id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo
) values (
 '40000000-0000-0000-0000-000000000097',
 '10000000-0000-0000-0000-000000000001',
 '20000000-0000-0000-0000-000000000097',
 'pending','delivery',500,500
);
insert into commission_records(
 id,order_id,business_id,gross_kobo,rate_percent,commission_kobo,net_kobo,mode
) values (
 '60000000-0000-0000-0000-000000000097',
 '40000000-0000-0000-0000-000000000097',
 '20000000-0000-0000-0000-000000000097',
 500,0,0,500,'jajigo_collects'
);
do $missing_wallet_release$
begin
  begin
    update orders set status='delivered'
    where id='40000000-0000-0000-0000-000000000097';
    raise exception 'missing current-owner wallet was not rejected';
  exception when others then
    if sqlerrm not like '%current_business_wallet_not_found%' then raise; end if;
  end;
  if (select status from orders where id='40000000-0000-0000-0000-000000000097') <> 'pending'
     or (select settled from commission_records where id='60000000-0000-0000-0000-000000000097') then
    raise exception 'missing-wallet failure was not atomic';
  end if;
end
$missing_wallet_release$;

insert into businesses(id,owner_id,marketplace,name) values
 ('20000000-0000-0000-0000-000000000096',
  '10000000-0000-0000-0000-000000000099','shopping','Insufficient Pending Shop');
insert into wallet_accounts(id,owner_id,business_id,pending_kobo,available_kobo) values
 ('50000000-0000-0000-0000-000000000096',
  '10000000-0000-0000-0000-000000000099',
  '20000000-0000-0000-0000-000000000096',499,50);
insert into orders(
 id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo
) values (
 '40000000-0000-0000-0000-000000000096',
 '10000000-0000-0000-0000-000000000001',
 '20000000-0000-0000-0000-000000000096',
 'pending','delivery',500,500
);
insert into commission_records(
 id,order_id,business_id,gross_kobo,rate_percent,commission_kobo,net_kobo,mode
) values (
 '60000000-0000-0000-0000-000000000096',
 '40000000-0000-0000-0000-000000000096',
 '20000000-0000-0000-0000-000000000096',
 500,0,0,500,'jajigo_collects'
);
do $insufficient_pending_release$
begin
  begin
    update orders set status='delivered'
    where id='40000000-0000-0000-0000-000000000096';
    raise exception 'insufficient pending balance was not rejected';
  exception when others then
    if sqlerrm not like '%business_pending_balance_insufficient%' then raise; end if;
  end;
  if (select status from orders where id='40000000-0000-0000-0000-000000000096') <> 'pending'
     or (select pending_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000096') <> 499
     or (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000096') <> 50
     or (select settled from commission_records where id='60000000-0000-0000-0000-000000000096') then
    raise exception 'insufficient-pending failure was not atomic';
  end if;
end
$insufficient_pending_release$;


-- Trigger functions must not be callable as public API RPCs. They remain
-- invocable through their attached database triggers.
do $trigger_function_acl$
declare fn text;
begin
  foreach fn in array array[
    'public.business_approved_notice()',
    'public.business_id_default()',
    'public.profile_welcome()',
    'public.record_service_commission()',
    'public.release_order_earnings()',
    'public.orders_cancel_money()',
    'public.sync_id_on_file()'
  ] loop
    if has_function_privilege('anon',fn,'EXECUTE')
       or has_function_privilege('authenticated',fn,'EXECUTE')
       or has_function_privilege('service_role',fn,'EXECUTE') then
      raise exception 'trigger-only function remains directly executable: %',fn;
    end if;
  end loop;
end
$trigger_function_acl$;

-- current_role_of_user() is a self-only role lookup, not an RLS policy helper.
-- Anonymous callers receive no useful identity and must not have RPC access.
do $current_role_helper_acl$
begin
  if has_function_privilege('anon','public.current_role_of_user()','EXECUTE') then
    raise exception 'anonymous role can execute current_role_of_user';
  end if;
  if not has_function_privilege('authenticated','public.current_role_of_user()','EXECUTE') then
    raise exception 'authenticated role lost current_role_of_user access';
  end if;
  if not has_function_privilege('service_role','public.current_role_of_user()','EXECUTE') then
    raise exception 'service_role lost current_role_of_user access';
  end if;
end
$current_role_helper_acl$;

\echo 'POSTGRES SHOPPING AND PAYOUT MIGRATION INTEGRATION TESTS PASSED'

-- Available-wallet reconciliation: classified ledger totals, ambiguous adjustments,
-- owner isolation, ACLs and read-only behavior.
insert into profiles(id,role) values
 ('10000000-0000-0000-0000-0000000000a1','customer'),
 ('10000000-0000-0000-0000-0000000000a2','provider')
on conflict(id) do nothing;
insert into businesses(id,owner_id,marketplace,name) values
 ('20000000-0000-0000-0000-0000000000a2',
  '10000000-0000-0000-0000-0000000000a2','shopping','Available Reconciliation Shop');
insert into wallet_accounts(id,owner_id,business_id,available_kobo,pending_kobo) values
 ('50000000-0000-0000-0000-0000000000a1',
  '10000000-0000-0000-0000-0000000000a1',null,10000,0),
 ('50000000-0000-0000-0000-0000000000a2',
  '10000000-0000-0000-0000-0000000000a2',
  '20000000-0000-0000-0000-0000000000a2',5000,300)
on conflict(id) do nothing;
insert into wallet_transactions(wallet_id,kind,amount_kobo,note) values
 ('50000000-0000-0000-0000-0000000000a1','payment_amount_mismatch',10000,'Customer refund'),
 ('50000000-0000-0000-0000-0000000000a2','earning_released',7000,'Order delivered'),
 ('50000000-0000-0000-0000-0000000000a2','withdrawal',-2000,'Withdrawal request'),
 ('50000000-0000-0000-0000-0000000000a2','earning_pending',300,'Pending earning'),
 ('50000000-0000-0000-0000-0000000000a2','adjustment',-300,'Order cancelled and refunded to the customer'),
 ('50000000-0000-0000-0000-0000000000a2','adjustment',-500,'Legacy adjustment needs review'),
 ('50000000-0000-0000-0000-0000000000a2','adjustment',-50,null);
-- Verified Paystack failure/reversal returns are available-balance movements,
-- not ambiguous adjustments. Keep unrelated legacy adjustments flagged.
insert into wallet_transactions(wallet_id,kind,amount_kobo,note) values
 ('50000000-0000-0000-0000-0000000000a2','adjustment',100,'Paystack withdrawal failed; reserved funds returned'),
 ('50000000-0000-0000-0000-0000000000a2','adjustment',200,'Paystack withdrawal reversed; reserved funds returned');
update wallet_accounts set available_kobo=5300
where id='50000000-0000-0000-0000-0000000000a2';

do $verified_return_classification_fixture$
declare
  definition text;
  failed_rows bigint;
  reversed_rows bigint;
begin
  definition := lower(pg_get_functiondef('public.get_available_wallet_reconciliation(uuid)'::regprocedure));
  if position('paystack withdrawal failed' in definition) = 0
     or position('paystack withdrawal reversed' in definition) = 0 then
    raise exception 'follow-up available-wallet report migration was not installed';
  end if;
  select count(*) into failed_rows from wallet_transactions
  where wallet_id='50000000-0000-0000-0000-0000000000a2'
    and note ilike '%Paystack withdrawal failed%';
  select count(*) into reversed_rows from wallet_transactions
  where wallet_id='50000000-0000-0000-0000-0000000000a2'
    and note ilike '%Paystack withdrawal reversed%';
  if failed_rows <> 1 or reversed_rows <> 1 then
    raise exception 'test ledger return fixtures missing: failed %, reversed %',failed_rows,reversed_rows;
  end if;
end
$verified_return_classification_fixture$;

do $available_wallet_reconciliation$
declare
  found record;
begin
  if exists (
    select 1 from public.get_available_wallet_reconciliation('10000000-0000-0000-0000-000000000099')
    where wallet_id='50000000-0000-0000-0000-0000000000a1'
  ) then
    raise exception 'balanced customer wallet should not be reported';
  end if;

  select * into found
  from public.get_available_wallet_reconciliation('10000000-0000-0000-0000-000000000099')
  where wallet_id='50000000-0000-0000-0000-0000000000a2';
  if found.actual_available_kobo <> 5300
     or found.ledger_available_kobo <> 5300
     or found.variance_kobo <> 0
     or found.unclassified_ledger_rows <> 2
     or found.issue <> 'unclassified_ledger_rows' then
    raise exception 'available wallet classification is incorrect: %',row_to_json(found);
  end if;

  begin
    perform * from public.get_available_wallet_reconciliation('10000000-0000-0000-0000-0000000000a1');
    raise exception 'non-admin was allowed to run available reconciliation';
  exception when insufficient_privilege then
    null;
  end;

  if has_function_privilege('anon','public.get_available_wallet_reconciliation(uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.get_available_wallet_reconciliation(uuid)','EXECUTE')
     or not has_function_privilege('service_role','public.get_available_wallet_reconciliation(uuid)','EXECUTE') then
    raise exception 'available reconciliation function privileges are incorrect';
  end if;

  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-0000000000a2') <> 5300 then
    raise exception 'read-only available reconciliation modified wallet balance';
  end if;
end
$available_wallet_reconciliation$;


-- Atomic provider schedule persistence uses the exact business authorized by the API.
\i migrations/20261223140000_atomic_provider_schedule.sql

do $provider_schedule_rpc$
declare
  availability_count integer;
  day_off_count integer;
begin
  perform public.save_provider_schedule(
    '20000000-0000-0000-0000-0000000000a2',
    '[{"weekday":1,"start_time":"08:00","end_time":"17:00"},{"weekday":3,"start_time":"09:00","end_time":"18:00"}]'::jsonb,
    array['2030-01-01'::date,'2030-01-02'::date]
  );
  select count(*) into availability_count from public.provider_availability
  where business_id='20000000-0000-0000-0000-0000000000a2';
  select count(*) into day_off_count from public.provider_days_off
  where business_id='20000000-0000-0000-0000-0000000000a2';
  if availability_count <> 2 or day_off_count <> 2 then
    raise exception 'provider schedule RPC failed initial replacement';
  end if;

  perform public.save_provider_schedule(
    '20000000-0000-0000-0000-0000000000a2',
    '[{"weekday":5,"start_time":"10:00","end_time":"16:00"}]'::jsonb,
    array['2030-02-01'::date]
  );
  select count(*) into availability_count from public.provider_availability
  where business_id='20000000-0000-0000-0000-0000000000a2';
  select count(*) into day_off_count from public.provider_days_off
  where business_id='20000000-0000-0000-0000-0000000000a2';
  if availability_count <> 1 or day_off_count <> 1
     or not exists (select 1 from public.provider_availability
                    where business_id='20000000-0000-0000-0000-0000000000a2'
                      and weekday=5 and start_time='10:00' and end_time='16:00')
     or not exists (select 1 from public.provider_days_off
                    where business_id='20000000-0000-0000-0000-0000000000a2'
                      and day='2030-02-01') then
    raise exception 'provider schedule RPC failed replacement semantics';
  end if;

  if has_function_privilege('anon','public.save_provider_schedule(uuid,jsonb,date[])','EXECUTE')
     or has_function_privilege('authenticated','public.save_provider_schedule(uuid,jsonb,date[])','EXECUTE')
     or not has_function_privilege('service_role','public.save_provider_schedule(uuid,jsonb,date[])','EXECUTE') then
    raise exception 'provider schedule RPC privileges are incorrect';
  end if;
end
$provider_schedule_rpc$;



-- Provider-collected commission clearing requires receipt evidence and writes
-- the settlement audit row in the same transaction as the commission updates.
\i migrations/20261223190000_atomic_provider_commission_clear.sql

insert into profiles(id) values ('10000000-0000-0000-0000-000000000151')
on conflict do nothing;
insert into businesses(id,owner_id,marketplace,name) values
 ('20000000-0000-0000-0000-000000000151',
  '10000000-0000-0000-0000-000000000151','shopping','Commission Receipt Test Shop');
insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo)
values
 ('40000000-0000-0000-0000-000000000151',
  '10000000-0000-0000-0000-000000000001',
  '20000000-0000-0000-0000-000000000151','delivered','pickup',12000,12000),
 ('40000000-0000-0000-0000-000000000152',
  '10000000-0000-0000-0000-000000000001',
  '20000000-0000-0000-0000-000000000151','delivered','pickup',8000,8000);
insert into commission_records(
 id,order_id,business_id,gross_kobo,rate_percent,commission_kobo,net_kobo,mode,settled,voided
) values
 ('60000000-0000-0000-0000-000000000151',
  '40000000-0000-0000-0000-000000000151',
  '20000000-0000-0000-0000-000000000151',12000,10,1200,10800,'provider_collects',false,false),
 ('60000000-0000-0000-0000-000000000152',
  '40000000-0000-0000-0000-000000000152',
  '20000000-0000-0000-0000-000000000151',8000,10,800,7200,'provider_collects',false,false);

do $provider_commission_receipt$
declare result jsonb;
begin
  update profiles set is_active=false
  where id='10000000-0000-0000-0000-000000000099';
  begin
    perform public.clear_provider_commissions_atomic(
      '20000000-0000-0000-0000-000000000151',
      '10000000-0000-0000-0000-000000000099',
      'BANK-RECEIPT-INACTIVE'
    );
    raise exception 'inactive admin was allowed to clear commission';
  exception when others then
    if sqlerrm <> 'commission_clear_forbidden' then raise; end if;
  end;
  update profiles set is_active=true
  where id='10000000-0000-0000-0000-000000000099';

  begin
    perform public.clear_provider_commissions_atomic(
      '20000000-0000-0000-0000-000000000151',
      '10000000-0000-0000-0000-000000000099',
      ' '
    );
    raise exception 'empty commission receipt reference was accepted';
  exception when others then
    if sqlerrm <> 'commission_payment_reference_required' then raise; end if;
  end;

  result := public.clear_provider_commissions_atomic(
    '20000000-0000-0000-0000-000000000151',
    '10000000-0000-0000-0000-000000000099',
    'BANK-RECEIPT-151'
  );
  if result->>'status' <> 'cleared'
     or (result->>'record_count')::integer <> 2
     or (result->>'total_kobo')::bigint <> 2000
     or result->>'payment_reference' <> 'BANK-RECEIPT-151' then
    raise exception 'commission clear did not return the audited total: %',result;
  end if;

  if (select count(*) from commission_records
      where business_id='20000000-0000-0000-0000-000000000151'
        and settled and not voided) <> 2 then
    raise exception 'commission clear did not settle exactly the outstanding records';
  end if;

  if (select count(*) from financial_audit_log
      where action='provider_commission_received'
        and entity='businesses'
        and entity_id='20000000-0000-0000-0000-000000000151'
        and details->>'payment_reference'='BANK-RECEIPT-151'
        and (details->>'total_kobo')::bigint=2000
        and (details->>'record_count')::integer=2) <> 1 then
    raise exception 'commission clear did not create exactly one matching financial audit record';
  end if;

  result := public.clear_provider_commissions_atomic(
    '20000000-0000-0000-0000-000000000151',
    '10000000-0000-0000-0000-000000000099',
    'BANK-RECEIPT-151'
  );
  if result->>'status' <> 'nothing_owed' then
    raise exception 'repeat commission clear did not remain idempotent: %',result;
  end if;

  if has_function_privilege('anon','public.clear_provider_commissions_atomic(uuid,uuid,text)','EXECUTE')
     or has_function_privilege('authenticated','public.clear_provider_commissions_atomic(uuid,uuid,text)','EXECUTE')
     or not has_function_privilege('service_role','public.clear_provider_commissions_atomic(uuid,uuid,text)','EXECUTE') then
    raise exception 'commission clear RPC privileges are incorrect';
  end if;
end
$provider_commission_receipt$;

do $provider_commission_reference_reuse$
begin
  insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo)
  values ('40000000-0000-0000-0000-000000000153',
          '10000000-0000-0000-0000-000000000001',
          '20000000-0000-0000-0000-000000000151','delivered','pickup',5000,5000);
  insert into commission_records(
    id,order_id,business_id,gross_kobo,rate_percent,commission_kobo,net_kobo,mode,settled,voided
  ) values (
    '60000000-0000-0000-0000-000000000153',
    '40000000-0000-0000-0000-000000000153',
    '20000000-0000-0000-0000-000000000151',5000,10,500,4500,'provider_collects',false,false
  );

  begin
    perform public.clear_provider_commissions_atomic(
      '20000000-0000-0000-0000-000000000151',
      '10000000-0000-0000-0000-000000000099',
      'BANK-RECEIPT-151'
    );
    raise exception 'reused receipt reference was accepted';
  exception when unique_violation then
    null;
  end;

  if (select settled from commission_records where id='60000000-0000-0000-0000-000000000153') then
    raise exception 'receipt reference collision did not roll back commission settlement';
  end if;
end
$provider_commission_reference_reuse$;


-- Service-role payout RPCs must independently reject inactive administrators.
insert into profiles(id,role,is_active)
values ('10000000-0000-0000-0000-000000000105','admin',false)
on conflict (id) do update set role='admin',is_active=false;

do $inactive_payout_rpc_admin_guard$
begin
  begin
    perform public.prepare_withdrawal_transfer(
      '81000000-0000-0000-0000-000000000105',
      '10000000-0000-0000-0000-000000000105',
      'jajigo_wd_inactive_000105','RCP_inactive',null
    );
    raise exception 'inactive admin prepared a payout';
  exception when others then
    if sqlerrm <> 'admin_required' then raise; end if;
  end;

  begin
    perform public.set_withdrawal_transfer_state(
      '81000000-0000-0000-0000-000000000105',
      '10000000-0000-0000-0000-000000000105',
      'jajigo_wd_inactive_000105','pending',null
    );
    raise exception 'inactive admin changed payout state';
  exception when others then
    if sqlerrm <> 'admin_required' then raise; end if;
  end;

  begin
    perform public.release_uncreated_withdrawal_transfer(
      '81000000-0000-0000-0000-000000000105',
      '10000000-0000-0000-0000-000000000105',
      'jajigo_wd_inactive_000105','inactive admin must be denied'
    );
    raise exception 'inactive admin released payout funds';
  exception when others then
    if sqlerrm <> 'admin_required' then raise; end if;
  end;

  begin
    perform public.decide_withdrawal(
      '81000000-0000-0000-0000-000000000105',
      '10000000-0000-0000-0000-000000000105',
      'reject','inactive admin must be denied'
    );
    raise exception 'inactive admin decided a withdrawal';
  exception when others then
    if sqlerrm <> 'admin_required' then raise; end if;
  end;

  begin
    perform public.record_legacy_paid_withdrawal_verification(
      '81000000-0000-0000-0000-000000000105',
      '10000000-0000-0000-0000-000000000105',
      'LEGACY_INACTIVE_000105','RCP_inactive',null,
      1000,'NGN','0123456789','044','success'
    );
    raise exception 'inactive admin attached legacy payout evidence';
  exception when others then
    if sqlerrm <> 'admin_required' then raise; end if;
  end;
end
$inactive_payout_rpc_admin_guard$;

-- A successful payment webhook arriving after an unpaid order was cancelled
-- must refund the actual charge exactly once, with no seller earnings.
insert into profiles(id) values ('10000000-0000-0000-0000-000000000110')
on conflict (id) do nothing;
insert into wallet_accounts(id,owner_id,business_id,available_kobo,pending_kobo)
values ('50000000-0000-0000-0000-000000000110',
        '10000000-0000-0000-0000-000000000110',null,0,0);
insert into orders(
  id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status
) values (
  '63000000-0000-0000-0000-000000000110',
  '10000000-0000-0000-0000-000000000110',
  '20000000-0000-0000-0000-000000000001',
  'pending','pickup',1200,1200,'unpaid'
);
insert into payment_records(reference,marketplace,order_id,customer_id,amount_kobo,status,mode)
values (
  'LATE-CANCEL-PAYMENT-1','shopping',
  '63000000-0000-0000-0000-000000000110',
  '10000000-0000-0000-0000-000000000110',
  1200,'initialized','jajigo_collects'
);

select public.cancel_shopping_order_atomic(
  '63000000-0000-0000-0000-000000000110',
  '10000000-0000-0000-0000-000000000110',
  null,'pending','cancelled','customer cancelled before payment'
);

do $late_payment_cancelled_order$
declare
  first_result jsonb;
  retry_result jsonb;
begin
  if (select status from orders where id='63000000-0000-0000-0000-000000000110') <> 'cancelled'
     or (select payment_status from orders where id='63000000-0000-0000-0000-000000000110') <> 'unpaid' then
    raise exception 'unpaid cancellation did not preserve the cancelled/unpaid state';
  end if;
  if (select status from payment_records where reference='LATE-CANCEL-PAYMENT-1') <> 'initialized' then
    raise exception 'unpaid cancellation unexpectedly closed the pending provider payment attempt';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000110') <> 0 then
    raise exception 'unpaid cancellation credited a refund before a provider charge existed';
  end if;

  first_result := public.settle_payment('LATE-CANCEL-PAYMENT-1',1200,'test','{"amount":1200}'::jsonb);
  if first_result->>'status' <> 'refunded_to_wallet' then
    raise exception 'late successful payment was not refunded to wallet: %',first_result;
  end if;

  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000110') <> 1200 then
    raise exception 'late payment refund did not credit the actual provider charge';
  end if;
  if (select status from payment_records where reference='LATE-CANCEL-PAYMENT-1') <> 'refunded' then
    raise exception 'late payment record was not marked refunded';
  end if;
  if (select count(*) from wallet_transactions wt
      join payment_records pr on pr.id=wt.payment_id
      where pr.reference='LATE-CANCEL-PAYMENT-1'
        and wt.wallet_id='50000000-0000-0000-0000-000000000110'
        and wt.kind='refund' and wt.amount_kobo=1200) <> 1 then
    raise exception 'late payment did not create exactly one matching wallet refund ledger entry';
  end if;
  if (select count(*) from customer_refunds cr
      join payment_records pr on pr.id=cr.payment_id
      where pr.reference='LATE-CANCEL-PAYMENT-1'
        and cr.order_id='63000000-0000-0000-0000-000000000110'
        and cr.kind='late_payment' and cr.amount_kobo=1200) <> 1 then
    raise exception 'late payment did not create exactly one late_payment refund record';
  end if;
  if (select count(*) from financial_audit_log
      where action='payment_refunded_to_wallet'
        and entity='payment_records'
        and entity_id=(select id::text from payment_records where reference='LATE-CANCEL-PAYMENT-1')) <> 1 then
    raise exception 'late payment refund did not create exactly one audit event';
  end if;
  if exists(select 1 from commission_records where order_id='63000000-0000-0000-0000-000000000110') then
    raise exception 'cancelled late payment incorrectly created seller earnings';
  end if;

  retry_result := public.settle_payment('LATE-CANCEL-PAYMENT-1',1200,'test','{"amount":1200}'::jsonb);
  if retry_result->>'status' <> 'already_settled' then
    raise exception 'late payment webhook replay was not treated as already settled: %',retry_result;
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000110') <> 1200
     or (select count(*) from wallet_transactions wt
         join payment_records pr on pr.id=wt.payment_id
         where pr.reference='LATE-CANCEL-PAYMENT-1' and wt.kind='refund') <> 1
     or (select count(*) from customer_refunds cr
         join payment_records pr on pr.id=cr.payment_id
         where pr.reference='LATE-CANCEL-PAYMENT-1' and cr.kind='late_payment') <> 1 then
    raise exception 'late payment webhook replay duplicated wallet credit or refund records';
  end if;
end
$late_payment_cancelled_order$;

\i migrations/20261223210000_harden_financial_audit_log_privileges.sql

-- The audit log is append-only: API roles receive no direct table or sequence
-- privileges, while the server-side service role can only read and append.
do $financial_audit_privileges$
declare role_name text;
begin
  foreach role_name in array array['anon','authenticated'] loop
    if has_table_privilege(role_name,'public.financial_audit_log','SELECT')
       or has_table_privilege(role_name,'public.financial_audit_log','INSERT')
       or has_table_privilege(role_name,'public.financial_audit_log','UPDATE')
       or has_table_privilege(role_name,'public.financial_audit_log','DELETE')
       or has_table_privilege(role_name,'public.financial_audit_log','TRUNCATE') then
      raise exception 'API role % retains a financial audit table privilege', role_name;
    end if;
    if has_sequence_privilege(role_name,'public.financial_audit_log_id_seq','USAGE')
       or has_sequence_privilege(role_name,'public.financial_audit_log_id_seq','SELECT') then
      raise exception 'API role % retains financial audit sequence privileges', role_name;
    end if;
  end loop;

  if not has_table_privilege('service_role','public.financial_audit_log','SELECT')
     or not has_table_privilege('service_role','public.financial_audit_log','INSERT') then
    raise exception 'service_role lost required audit read/append privileges';
  end if;
  if has_table_privilege('service_role','public.financial_audit_log','UPDATE')
     or has_table_privilege('service_role','public.financial_audit_log','DELETE')
     or has_table_privilege('service_role','public.financial_audit_log','TRUNCATE') then
    raise exception 'service_role retains unnecessary audit mutation privileges';
  end if;
  if not has_sequence_privilege('service_role','public.financial_audit_log_id_seq','USAGE')
     or has_sequence_privilege('service_role','public.financial_audit_log_id_seq','SELECT') then
    raise exception 'service_role lost required audit sequence privileges';
  end if;
end
$financial_audit_privileges$;

-- Exercise the actual server-role path, including sequence-backed INSERT and SELECT.
set role service_role;
insert into public.financial_audit_log(action,entity,entity_id)
values ('service_role_test','financial_audit_log','service-role-append-check');
do $service_role_audit_access$
begin
  if not exists (
    select 1 from public.financial_audit_log
    where action='service_role_test' and entity_id='service-role-append-check'
  ) then
    raise exception 'service_role could not read its appended audit row';
  end if;
end
$service_role_audit_access$;
reset role;

-- The row-level immutability trigger remains effective for the table owner.
insert into public.financial_audit_log(action,entity,entity_id)
values ('fixture_test','financial_audit_log','audit-immutable-check');
do $financial_audit_immutable$
begin
  begin
    update public.financial_audit_log
      set details = '{"tampered":true}'::jsonb
      where action='fixture_test';
    raise exception 'audit UPDATE was not blocked';
  exception when others then
    if sqlerrm not like 'Table financial_audit_log is append-only' then raise; end if;
  end;
  begin
    delete from public.financial_audit_log where action='fixture_test';
    raise exception 'audit DELETE was not blocked';
  exception when others then
    if sqlerrm not like 'Table financial_audit_log is append-only' then raise; end if;
  end;
end
$financial_audit_immutable$;

\i migrations/20261224200000_revoke_public_schema_api_table_grants.sql

-- CI's custom database owner owns public; grant the hosted owner the
-- schema privileges it has in production before switching object ownership.
grant usage, create on schema public to postgres;

-- Verify objects created later by the postgres owner inherit no API grants.
set role postgres;
create table public.postgres_default_acl_probe (id bigint);
create sequence public.postgres_default_acl_probe_seq;
create function public.postgres_default_acl_probe_fn()
returns integer language sql as $postgres_acl_probe$ select 1 $postgres_acl_probe$;
reset role;
do $postgres_future_object_acl_probe$
begin
  if has_table_privilege('anon','public.postgres_default_acl_probe','SELECT')
     or has_table_privilege('authenticated','public.postgres_default_acl_probe','SELECT')
     or has_sequence_privilege('anon','public.postgres_default_acl_probe_seq','USAGE')
     or has_sequence_privilege('authenticated','public.postgres_default_acl_probe_seq','USAGE')
     or has_function_privilege('anon','public.postgres_default_acl_probe_fn()','EXECUTE')
     or has_function_privilege('authenticated','public.postgres_default_acl_probe_fn()','EXECUTE') then
    raise exception 'postgres-owned future objects grant privileges to API roles';
  end if;
end
$postgres_future_object_acl_probe$;
drop function public.postgres_default_acl_probe_fn();
drop sequence public.postgres_default_acl_probe_seq;
drop table public.postgres_default_acl_probe;

\i migrations/20261225110000_restrict_rls_helper_public_execution.sql
\i migrations/20261225120000_move_rls_helpers_to_private_schema.sql

-- Prove the corrected defaults protect objects created AFTER the migration
-- by the hosted Supabase object-owner role, not only objects that already exist.
grant usage, create on schema public to supabase_admin;
set role supabase_admin;
create table public.future_default_acl_probe (id bigint);
create sequence public.future_default_acl_probe_seq;
create function public.future_default_acl_probe_fn()
returns integer language sql as $future_acl_probe$ select 1 $future_acl_probe$;
reset role;

do $future_default_acl_assertions$
begin
  if has_table_privilege('anon','public.future_default_acl_probe','SELECT')
     or has_table_privilege('anon','public.future_default_acl_probe','INSERT')
     or has_table_privilege('anon','public.future_default_acl_probe','UPDATE')
     or has_table_privilege('anon','public.future_default_acl_probe','DELETE')
     or has_table_privilege('anon','public.future_default_acl_probe','TRUNCATE')
     or has_table_privilege('anon','public.future_default_acl_probe','REFERENCES')
     or has_table_privilege('anon','public.future_default_acl_probe','TRIGGER')
     or has_table_privilege('authenticated','public.future_default_acl_probe','SELECT')
     or has_table_privilege('authenticated','public.future_default_acl_probe','INSERT')
     or has_table_privilege('authenticated','public.future_default_acl_probe','UPDATE')
     or has_table_privilege('authenticated','public.future_default_acl_probe','DELETE')
     or has_table_privilege('authenticated','public.future_default_acl_probe','TRUNCATE')
     or has_table_privilege('authenticated','public.future_default_acl_probe','REFERENCES')
     or has_table_privilege('authenticated','public.future_default_acl_probe','TRIGGER') then
    raise exception 'new supabase_admin-owned table inherited API-role privileges';
  end if;

  if has_sequence_privilege('anon','public.future_default_acl_probe_seq','USAGE')
     or has_sequence_privilege('anon','public.future_default_acl_probe_seq','SELECT')
     or has_sequence_privilege('anon','public.future_default_acl_probe_seq','UPDATE')
     or has_sequence_privilege('authenticated','public.future_default_acl_probe_seq','USAGE')
     or has_sequence_privilege('authenticated','public.future_default_acl_probe_seq','SELECT')
     or has_sequence_privilege('authenticated','public.future_default_acl_probe_seq','UPDATE') then
    raise exception 'new supabase_admin-owned sequence inherited API-role privileges';
  end if;

  if has_function_privilege('anon','public.future_default_acl_probe_fn()','EXECUTE')
     or has_function_privilege('authenticated','public.future_default_acl_probe_fn()','EXECUTE') then
    raise exception 'new supabase_admin-owned function inherited API-role EXECUTE';
  end if;
end
$future_default_acl_assertions$;

drop function public.future_default_acl_probe_fn();
drop sequence public.future_default_acl_probe_seq;
drop table public.future_default_acl_probe;
\i migrations/20261225110000_restrict_rls_helper_public_execution.sql
\i migrations/20261225120000_move_rls_helpers_to_private_schema.sql

-- Private-schema helper migration keeps policy expressions on the public
-- SECURITY INVOKER wrappers. This avoids unsafe text rewriting of deparsed SQL.
do $private_rls_helper_migration$
declare
  profile_policy text;
  product_policy text;
  literal_policy text;
  public_is_admin_definer boolean;
  public_owns_business_definer boolean;
begin
  select pg_get_expr(pol.polqual, pol.polrelid) into profile_policy
  from pg_policy pol
  join pg_class c on c.oid=pol.polrelid
  where c.oid='public.profiles'::regclass and pol.polname='test_admin_profiles';
  if profile_policy not like '%is_admin()%' or profile_policy like '%private.is_admin()%' then
    raise exception 'admin policy must continue to call the public invoker wrapper: %',profile_policy;
  end if;

  select pg_get_expr(pol.polqual, pol.polrelid) into product_policy
  from pg_policy pol
  join pg_class c on c.oid=pol.polrelid
  where c.oid='public.products'::regclass and pol.polname='test_business_owner_products';
  if product_policy not like '%owns_business(business_id)%'
     or product_policy not like '%is_admin()%'
     or product_policy like '%private.%' then
    raise exception 'business policy must continue to call public invoker wrappers: %',product_policy;
  end if;

  select pg_get_expr(pol.polqual, pol.polrelid) into literal_policy
  from pg_policy pol
  join pg_class c on c.oid=pol.polrelid
  where c.oid='public.profiles'::regclass and pol.polname='test_helper_name_text_is_literal';
  if literal_policy not like '%owns_business(business_id)%'
     or literal_policy not like '%is_admin()%' then
    raise exception 'quoted helper-name text was unexpectedly altered: %',literal_policy;
  end if;

  select prosecdef into public_is_admin_definer
  from pg_proc where oid='public.is_admin()'::regprocedure;
  select prosecdef into public_owns_business_definer
  from pg_proc where oid='public.owns_business(uuid)'::regprocedure;
  if public_is_admin_definer or public_owns_business_definer then
    raise exception 'public compatibility helpers must be SECURITY INVOKER';
  end if;
  if not has_schema_privilege('authenticated','private','USAGE')
     or not has_function_privilege('authenticated','private.is_admin()','EXECUTE')
     or not has_function_privilege('authenticated','private.owns_business(uuid)','EXECUTE')
     or has_schema_privilege('anon','private','USAGE')
     or has_function_privilege('anon','private.is_admin()','EXECUTE')
     or has_function_privilege('anon','private.owns_business(uuid)','EXECUTE')
     or not has_schema_privilege('service_role','private','USAGE')
     or not has_function_privilege('service_role','private.is_admin()','EXECUTE')
     or not has_function_privilege('service_role','private.owns_business(uuid)','EXECUTE') then
    raise exception 'private RLS helper schema/function grants are incorrect';
  end if;
end
$private_rls_helper_migration$;

grant select on public.profiles, public.products to authenticated;
select set_config('request.jwt.claim.sub','10000000-0000-0000-0000-000000000201',false);
set role authenticated;
do $private_rls_owner_behavior$
begin
  if (select count(*) from public.products where id in (
      '30000000-0000-0000-0000-000000000201',
      '30000000-0000-0000-0000-000000000202')) <> 1 then
    raise exception 'business owner RLS access changed after private helper migration';
  end if;
  if (select count(*) from public.profiles where id in (
      '10000000-0000-0000-0000-000000000201',
      '10000000-0000-0000-0000-000000000202',
      '10000000-0000-0000-0000-000000000203')) <> 1 then
    raise exception 'own-profile RLS access changed after private helper migration';
  end if;
end
$private_rls_owner_behavior$;
reset role;

select set_config('request.jwt.claim.sub','10000000-0000-0000-0000-000000000202',false);
set role authenticated;
do $private_rls_admin_behavior$
begin
  if (select count(*) from public.products where id in (
      '30000000-0000-0000-0000-000000000201',
      '30000000-0000-0000-0000-000000000202')) <> 2 then
    raise exception 'admin product RLS access changed after private helper migration';
  end if;
  if (select count(*) from public.profiles where id in (
      '10000000-0000-0000-0000-000000000201',
      '10000000-0000-0000-0000-000000000202',
      '10000000-0000-0000-0000-000000000203')) <> 3 then
    raise exception 'admin profile RLS access changed after private helper migration';
  end if;
end
$private_rls_admin_behavior$;
reset role;

-- A customer who owns neither fixture business must not inherit either
-- business owner's visibility after the helpers move into private.
select set_config('request.jwt.claim.sub','10000000-0000-0000-0000-000000000204',false);
set role authenticated;
do $private_rls_non_owner_behavior$
begin
  if (select count(*) from public.products where id in (
      '30000000-0000-0000-0000-000000000201',
      '30000000-0000-0000-0000-000000000202')) <> 0 then
    raise exception 'non-owner customer gained business product access after private helper migration';
  end if;
  if (select count(*) from public.profiles where id in (
      '10000000-0000-0000-0000-000000000201',
      '10000000-0000-0000-0000-000000000202',
      '10000000-0000-0000-0000-000000000203',
      '10000000-0000-0000-0000-000000000204')) <> 1 then
    raise exception 'non-admin customer gained access to another profile after private helper migration';
  end if;
end
$private_rls_non_owner_behavior$;
reset role;
revoke select on public.profiles, public.products from authenticated;


-- API roles must not have direct privileges on public-schema tables or
-- sequences. The application server uses service_role for data access.
do $public_schema_api_grants$
declare
  unexpected_tables bigint;
  unexpected_sequences bigint;
  unexpected_defaults bigint;
  unexpected_function_defaults bigint;
begin
  select count(*) into unexpected_tables
  from pg_class c
  join pg_namespace n on n.oid=c.relnamespace
  where n.nspname='public'
    and c.relkind in ('r','p','v','m','f')
    and (
      has_table_privilege('anon',c.oid,'SELECT')
      or has_table_privilege('anon',c.oid,'INSERT')
      or has_table_privilege('anon',c.oid,'UPDATE')
      or has_table_privilege('anon',c.oid,'DELETE')
      or has_table_privilege('anon',c.oid,'TRUNCATE')
      or has_table_privilege('anon',c.oid,'REFERENCES')
      or has_table_privilege('anon',c.oid,'TRIGGER')
      or has_table_privilege('anon',c.oid,'MAINTAIN')
      or has_table_privilege('authenticated',c.oid,'SELECT')
      or has_table_privilege('authenticated',c.oid,'INSERT')
      or has_table_privilege('authenticated',c.oid,'UPDATE')
      or has_table_privilege('authenticated',c.oid,'DELETE')
      or has_table_privilege('authenticated',c.oid,'TRUNCATE')
      or has_table_privilege('authenticated',c.oid,'REFERENCES')
      or has_table_privilege('authenticated',c.oid,'TRIGGER')
      or has_table_privilege('authenticated',c.oid,'MAINTAIN')
    );
  if unexpected_tables <> 0 then
    raise exception 'API roles retain direct privileges on % public-schema tables/views',unexpected_tables;
  end if;

  select count(*) into unexpected_sequences
  from pg_class c
  join pg_namespace n on n.oid=c.relnamespace
  where n.nspname='public' and c.relkind='S'
    and (
      has_sequence_privilege('anon',c.oid,'USAGE')
      or has_sequence_privilege('anon',c.oid,'SELECT')
      or has_sequence_privilege('anon',c.oid,'UPDATE')
      or has_sequence_privilege('authenticated',c.oid,'USAGE')
      or has_sequence_privilege('authenticated',c.oid,'SELECT')
      or has_sequence_privilege('authenticated',c.oid,'UPDATE')
    );
  if unexpected_sequences <> 0 then
    raise exception 'API roles retain direct privileges on % public-schema sequences',unexpected_sequences;
  end if;

  select count(*) into unexpected_defaults
  from pg_default_acl d
  join pg_namespace n on n.oid=d.defaclnamespace
  cross join lateral aclexplode(d.defaclacl) a
  left join pg_roles grantee on grantee.oid=a.grantee
  where n.nspname='public'
    and d.defaclobjtype in ('r','S')
    and (a.grantee=0 or grantee.rolname in ('anon','authenticated'));
  if unexpected_defaults <> 0 then
    raise exception 'public schema default ACL still grants API roles % table/sequence privileges',unexpected_defaults;
  end if;

  select count(*) into unexpected_function_defaults
  from pg_default_acl d
  join pg_namespace n on n.oid=d.defaclnamespace
  cross join lateral aclexplode(d.defaclacl) a
  left join pg_roles grantee on grantee.oid=a.grantee
  where n.nspname='public'
    and d.defaclobjtype='f'
    and (a.grantee=0 or grantee.rolname in ('anon','authenticated'));
  if unexpected_function_defaults <> 0 then
    raise exception 'public schema default ACL still grants API roles % function execute privileges',unexpected_function_defaults;
  end if;

  if has_function_privilege('anon','public.record_service_commission()','EXECUTE')
     or has_function_privilege('authenticated','public.record_service_commission()','EXECUTE')
     or has_function_privilege('anon','public.release_order_earnings()','EXECUTE')
     or has_function_privilege('authenticated','public.release_order_earnings()','EXECUTE') then
    raise exception 'trigger-only SECURITY DEFINER functions remain directly executable';
  end if;

  if has_function_privilege('anon','public.current_role_of_user()','EXECUTE')
     or has_function_privilege('authenticated','public.current_role_of_user()','EXECUTE')
     or not has_function_privilege('service_role','public.current_role_of_user()','EXECUTE') then
    raise exception 'current_role_of_user must be service_role-only';
  end if;

  if has_function_privilege('anon','public.is_admin()','EXECUTE')
     or not has_function_privilege('authenticated','public.is_admin()','EXECUTE')
     or not has_function_privilege('service_role','public.is_admin()','EXECUTE') then
    raise exception 'is_admin must be callable by authenticated RLS policies and service_role only';
  end if;

  if has_function_privilege('anon','public.owns_business(uuid)','EXECUTE')
     or not has_function_privilege('authenticated','public.owns_business(uuid)','EXECUTE')
     or not has_function_privilege('service_role','public.owns_business(uuid)','EXECUTE') then
    raise exception 'owns_business must be callable by authenticated RLS policies and service_role only';
  end if;

  if not has_table_privilege('service_role','public.wallet_accounts','SELECT')
     or not has_table_privilege('service_role','public.wallet_accounts','INSERT')
     or not has_table_privilege('service_role','public.wallet_accounts','UPDATE')
     or not has_table_privilege('service_role','public.wallet_accounts','DELETE') then
    raise exception 'service_role lost required wallet_accounts access';
  end if;
end
$public_schema_api_grants$;
