\set ON_ERROR_STOP on
\i test/fixtures/postgres-shopping-schema.sql
\i migrations/20261216_atomic_shopping_checkout.sql
\i migrations/20261216_cancel_shopping_order_atomic.sql
\i migrations/20261216_guard_paid_order_refund_reversal.sql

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

-- Paid cancellation must roll back when seller pending earnings cannot be reversed.
insert into wallet_accounts(id,owner_id,business_id,pending_kobo,available_kobo)
values ('50000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000002',0,0);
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

\echo 'POSTGRES SHOPPING MIGRATION INTEGRATION TESTS PASSED'
