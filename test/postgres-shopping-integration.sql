\set ON_ERROR_STOP on
\i test/fixtures/postgres-shopping-schema.sql
\i migrations/20261216_harden_admin_withdrawal_decisions.sql
\i migrations/20261215_fix_payment_settlement_lock_order.sql
\i migrations/20261216_atomic_shopping_checkout.sql
\i migrations/20261216_cancel_shopping_order_atomic.sql
\i migrations/20261216_guard_paid_order_refund_reversal.sql
\i migrations/20261216_atomic_shopping_checkout_credit.sql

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
end
$refund_retry$;


-- Withdrawal decisions: a manual paid action is blocked without Paystack proof.
-- Rejection restores the reserved balance once and is retry-safe.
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

\echo 'POSTGRES SHOPPING MIGRATION INTEGRATION TESTS PASSED'
