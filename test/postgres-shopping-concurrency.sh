#!/usr/bin/env bash
set -euo pipefail

: "${PGHOST:?PGHOST is required}"
: "${PGUSER:?PGUSER is required}"
: "${PGDATABASE:?PGDATABASE is required}"
export PGOPTIONS="${PGOPTIONS:-} -c lock_timeout=8s -c statement_timeout=20s"

psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
insert into profiles(id) values
 ('10000000-0000-0000-0000-000000000101'),
 ('10000000-0000-0000-0000-000000000102')
on conflict do nothing;

insert into businesses(id, owner_id, marketplace, name) values
 ('20000000-0000-0000-0000-000000000101','10000000-0000-0000-0000-000000000101','shopping','Race Shop'),
 ('20000000-0000-0000-0000-000000000102','10000000-0000-0000-0000-000000000101','shopping','Idempotency Shop')
on conflict do nothing;

insert into products(id,business_id,name,price_kobo,stock) values
 ('30000000-0000-0000-0000-000000000101','20000000-0000-0000-0000-000000000101','Last unit',1000,1),
 ('30000000-0000-0000-0000-000000000102','20000000-0000-0000-0000-000000000102','Test item',1000,5)
on conflict do nothing;

insert into shopping_cart_items(customer_id,product_id,quantity) values
 ('10000000-0000-0000-0000-000000000101','30000000-0000-0000-0000-000000000101',1),
 ('10000000-0000-0000-0000-000000000102','30000000-0000-0000-0000-000000000101',1);
SQL

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

checkout() {
  local customer="$1" key="$2" output="$3"
  psql -X -v ON_ERROR_STOP=1 -qAt -c "select public.create_shopping_checkout(
    '$customer','pickup',null,null,null,'$key'
  );" >"$output" 2>&1
}

# Two different customers race for the only unit. Exactly one checkout may commit.
set +e
checkout '10000000-0000-0000-0000-000000000101' '40000000-0000-0000-0000-000000000101' "$tmp/stock-a.log" &
pid_a=$!
checkout '10000000-0000-0000-0000-000000000102' '40000000-0000-0000-0000-000000000102' "$tmp/stock-b.log" &
pid_b=$!
wait "$pid_a"; stock_a=$?
wait "$pid_b"; stock_b=$?
set -e

if { [ "$stock_a" -eq 0 ] && [ "$stock_b" -eq 0 ]; } || { [ "$stock_a" -ne 0 ] && [ "$stock_b" -ne 0 ]; }; then
  cat "$tmp/stock-a.log" "$tmp/stock-b.log"
  echo "Expected exactly one successful checkout competing for last stock" >&2
  exit 1
fi

psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
do $assert_stock$
begin
  if (select stock from products where id='30000000-0000-0000-0000-000000000101') <> 0 then
    raise exception 'last-unit race did not leave stock at zero';
  end if;
  if (select count(*) from orders where business_id='20000000-0000-0000-0000-000000000101') <> 1 then
    raise exception 'last-unit race created other than one order';
  end if;
  if (select count(*) from shopping_cart_items where product_id='30000000-0000-0000-0000-000000000101') <> 1 then
    raise exception 'losing checkout cart was not preserved';
  end if;
end
$assert_stock$;
SQL

# Reset this customer's cart so the idempotency scenario is independent
# of which customer won the preceding last-unit race.
psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
delete from shopping_cart_items
where customer_id='10000000-0000-0000-0000-000000000101';
insert into shopping_cart_items(customer_id,product_id,quantity)
values ('10000000-0000-0000-0000-000000000101','30000000-0000-0000-0000-000000000102',1);
SQL

# Two simultaneous requests from one customer with the same key must replay one order.
set +e
checkout '10000000-0000-0000-0000-000000000101' '40000000-0000-0000-0000-000000000103' "$tmp/idempotency-a.log" &
pid_a=$!
checkout '10000000-0000-0000-0000-000000000101' '40000000-0000-0000-0000-000000000103' "$tmp/idempotency-b.log" &
pid_b=$!
wait "$pid_a"; idem_a=$?
wait "$pid_b"; idem_b=$?
set -e

if [ "$idem_a" -ne 0 ] || [ "$idem_b" -ne 0 ]; then
  cat "$tmp/idempotency-a.log" "$tmp/idempotency-b.log"
  echo "Concurrent idempotency-key replay should succeed for both requests" >&2
  exit 1
fi

psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
do $assert_idempotency$
begin
  if (select count(*) from orders where customer_id='10000000-0000-0000-0000-000000000101'
      and business_id='20000000-0000-0000-0000-000000000102') <> 1 then
    raise exception 'concurrent idempotency replay created duplicate orders';
  end if;
  if (select stock from products where id='30000000-0000-0000-0000-000000000102') <> 4 then
    raise exception 'concurrent idempotency replay deducted stock more than once';
  end if;
  if exists(select 1 from shopping_cart_items where customer_id='10000000-0000-0000-0000-000000000101'
      and product_id='30000000-0000-0000-0000-000000000102') then
    raise exception 'successful idempotent checkout did not clear cart';
  end if;
  if (select response from shopping_checkout_requests
      where customer_id='10000000-0000-0000-0000-000000000101'
      and request_key='40000000-0000-0000-0000-000000000103') is null then
    raise exception 'idempotency response was not persisted';
  end if;
end
$assert_idempotency$;
SQL


# Concurrent wallet-credit retries must not debit the same order twice.
psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
insert into profiles(id) values ('10000000-0000-0000-0000-000000000103')
on conflict do nothing;
insert into businesses(id, owner_id, marketplace, name) values
 ('20000000-0000-0000-0000-000000000103','10000000-0000-0000-0000-000000000103','shopping','Credit Shop Full'),
 ('20000000-0000-0000-0000-000000000104','10000000-0000-0000-0000-000000000103','shopping','Credit Shop Partial')
on conflict do nothing;
insert into wallet_accounts(id,owner_id,business_id,available_kobo,pending_kobo) values
 ('50000000-0000-0000-0000-000000000101','10000000-0000-0000-0000-000000000101',null,5000,0),
 ('50000000-0000-0000-0000-000000000102','10000000-0000-0000-0000-000000000102',null,6000,0)
on conflict do nothing;
insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values
 ('64000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000101','20000000-0000-0000-0000-000000000103','pending','pickup',5000,5000,'unpaid'),
 ('64000000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000102','20000000-0000-0000-0000-000000000104','pending','pickup',10000,10000,'unpaid');
SQL

apply_credit() {
  local customer="$1" order="$2" output="$3"
  psql -X -v ON_ERROR_STOP=1 -qAt -c "select public.apply_shopping_checkout_credit(
    '$customer', array['$order'::uuid], true
  );" >"$output" 2>&1
}

set +e
apply_credit '10000000-0000-0000-0000-000000000101' '64000000-0000-0000-0000-000000000001' "$tmp/credit-full-a.log" &
credit_full_a=$!
apply_credit '10000000-0000-0000-0000-000000000101' '64000000-0000-0000-0000-000000000001' "$tmp/credit-full-b.log" &
credit_full_b=$!
apply_credit '10000000-0000-0000-0000-000000000102' '64000000-0000-0000-0000-000000000002' "$tmp/credit-partial-a.log" &
credit_partial_a=$!
apply_credit '10000000-0000-0000-0000-000000000102' '64000000-0000-0000-0000-000000000002' "$tmp/credit-partial-b.log" &
credit_partial_b=$!
wait "$credit_full_a"; full_a=$?
wait "$credit_full_b"; full_b=$?
wait "$credit_partial_a"; partial_a=$?
wait "$credit_partial_b"; partial_b=$?
set -e

if [ "$full_a" -ne 0 ] || [ "$full_b" -ne 0 ] || [ "$partial_a" -ne 0 ] || [ "$partial_b" -ne 0 ]; then
  cat "$tmp/credit-full-a.log" "$tmp/credit-full-b.log" "$tmp/credit-partial-a.log" "$tmp/credit-partial-b.log"
  echo "Concurrent wallet-credit retries should both return successfully" >&2
  exit 1
fi

psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
do $assert_credit_races$
begin
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000101') <> 0 then
    raise exception 'full-credit race did not debit the customer wallet exactly once';
  end if;
  if (select payment_status from orders where id='64000000-0000-0000-0000-000000000001') <> 'paid'
     or (select credit_applied_kobo from orders where id='64000000-0000-0000-0000-000000000001') <> 5000 then
    raise exception 'full-credit race did not settle the order exactly once';
  end if;
  if (select pending_kobo from wallet_accounts where business_id='20000000-0000-0000-0000-000000000103') <> 4500 then
    raise exception 'full-credit race duplicated or lost seller earnings';
  end if;
  if (select count(*) from payment_records where order_id='64000000-0000-0000-0000-000000000001') <> 1
     or (select count(*) from commission_records where order_id='64000000-0000-0000-0000-000000000001') <> 1 then
    raise exception 'full-credit race duplicated payment or commission records';
  end if;
  if (select count(*) from wallet_transactions where wallet_id='50000000-0000-0000-0000-000000000101' and kind='credit_spent') <> 1 then
    raise exception 'full-credit race wrote duplicate customer debit transactions';
  end if;

  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000102') <> 0
     or (select credit_applied_kobo from orders where id='64000000-0000-0000-0000-000000000002') <> 6000
     or (select payment_status from orders where id='64000000-0000-0000-0000-000000000002') <> 'unpaid' then
    raise exception 'partial-credit race did not preserve one partial debit';
  end if;
  if (select count(*) from wallet_transactions where wallet_id='50000000-0000-0000-0000-000000000102' and kind='credit_spent') <> 1 then
    raise exception 'partial-credit race wrote duplicate customer debit transactions';
  end if;
  if exists(select 1 from payment_records where order_id='64000000-0000-0000-0000-000000000002') then
    raise exception 'partial-credit race unexpectedly settled the order';
  end if;
end
$assert_credit_races$;
SQL

echo 'POSTGRES WALLET-CREDIT CONCURRENCY TESTS PASSED: full and partial credit retries'

echo 'POSTGRES CONCURRENCY TESTS PASSED: last-unit stock race and same-key replay'


# Morning Rush: mixed carts count as breakfast orders, and the daily cap is
# serialized by the business row inside create_shopping_checkout.
psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
insert into profiles(id) values
 ('10000000-0000-0000-0000-000000000104'),
 ('10000000-0000-0000-0000-000000000105')
on conflict do nothing;

insert into businesses(id,owner_id,marketplace,name,verification,morning_max_orders)
values
 ('20000000-0000-0000-0000-000000000105','10000000-0000-0000-0000-000000000101','shopping','Morning Cap Race','approved',1),
 ('20000000-0000-0000-0000-000000000106','10000000-0000-0000-0000-000000000101','shopping','Morning Mixed Cart','approved',null)
on conflict (id) do update set morning_max_orders=excluded.morning_max_orders;

insert into products(id,business_id,name,price_kobo,stock,is_available,is_approved,is_morning_rush)
values
 ('30000000-0000-0000-0000-000000000105','20000000-0000-0000-0000-000000000105','Breakfast A',1000,1,true,true,true),
 ('30000000-0000-0000-0000-000000000106','20000000-0000-0000-0000-000000000105','Breakfast B',1000,1,true,true,true),
 ('30000000-0000-0000-0000-000000000107','20000000-0000-0000-0000-000000000106','Mixed breakfast item',1000,2,true,true,true),
 ('30000000-0000-0000-0000-000000000108','20000000-0000-0000-0000-000000000106','Regular item',1000,2,true,true,false)
on conflict (id) do nothing;

insert into shopping_cart_items(customer_id,product_id,quantity) values
 ('10000000-0000-0000-0000-000000000104','30000000-0000-0000-0000-000000000105',1),
 ('10000000-0000-0000-0000-000000000105','30000000-0000-0000-0000-000000000106',1);
SQL

# First prove that one breakfast line makes a mixed cart a Morning Rush order.
psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
insert into shopping_cart_items(customer_id,product_id,quantity) values
 ('10000000-0000-0000-0000-000000000101','30000000-0000-0000-0000-000000000107',1),
 ('10000000-0000-0000-0000-000000000101','30000000-0000-0000-0000-000000000108',1);
select public.create_shopping_checkout(
 '10000000-0000-0000-0000-000000000101','pickup',null,null,null,
 '40000000-0000-0000-0000-000000000105'
);
do $assert_mixed_morning$
begin
 if (select is_morning_rush from orders
     where customer_id='10000000-0000-0000-0000-000000000101'
       and business_id='20000000-0000-0000-0000-000000000106'
     order by created_at desc limit 1) is not true then
   raise exception 'mixed cart containing a breakfast item was not classified as Morning Rush';
 end if;
end
$assert_mixed_morning$;
SQL

# Two customers race for a shop's single remaining Morning Rush order slot.
checkout '10000000-0000-0000-0000-000000000104' '40000000-0000-0000-0000-000000000106' "$tmp/morning-a.log" &
pid_a=$!
checkout '10000000-0000-0000-0000-000000000105' '40000000-0000-0000-0000-000000000107' "$tmp/morning-b.log" &
pid_b=$!
set +e
wait "$pid_a"; morning_a=$?
wait "$pid_b"; morning_b=$?
set -e
if { [ "$morning_a" -eq 0 ] && [ "$morning_b" -eq 0 ]; } || { [ "$morning_a" -ne 0 ] && [ "$morning_b" -ne 0 ]; }; then
 cat "$tmp/morning-a.log" "$tmp/morning-b.log"
 echo "Expected exactly one Morning Rush checkout to win the daily cap race" >&2
 exit 1
fi
psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
do $assert_morning_cap$
begin
 if (select count(*) from orders
     where business_id='20000000-0000-0000-0000-000000000105'
       and is_morning_rush=true
       and created_at >= (date_trunc('day',now() at time zone 'Africa/Lagos') at time zone 'Africa/Lagos')
       and status not in ('rejected','cancelled')) <> 1 then
   raise exception 'Morning Rush daily cap allowed other than one active order';
 end if;
 if (select count(*) from shopping_cart_items
     where product_id in ('30000000-0000-0000-0000-000000000105','30000000-0000-0000-0000-000000000106')) <> 1 then
   raise exception 'losing Morning Rush checkout cart was not preserved';
 end if;
end
$assert_morning_cap$;
SQL

echo 'POSTGRES MORNING RUSH TESTS PASSED: mixed-cart classification and concurrent daily-cap enforcement'

# A cancellation racing a verified payment settlement must serialize on the order
# row. If cancellation owns the lock first, the late settlement must observe the
# refunded payment and must not mint seller earnings or a second customer refund.
psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
insert into profiles(id) values
 ('10000000-0000-0000-0000-000000000120'),
 ('10000000-0000-0000-0000-000000000121')
on conflict do nothing;

insert into businesses(id,owner_id,marketplace,name)
values ('20000000-0000-0000-0000-000000000120',
        '10000000-0000-0000-0000-000000000121',
        'shopping','Settlement Cancellation Race Shop')
on conflict do nothing;

insert into wallet_accounts(id,owner_id,business_id,pending_kobo,available_kobo)
values
 ('50000000-0000-0000-0000-000000000120',
  '10000000-0000-0000-0000-000000000120',null,0,0),
 ('50000000-0000-0000-0000-000000000121',
  '10000000-0000-0000-0000-000000000121',
  '20000000-0000-0000-0000-000000000120',900,0)
on conflict do nothing;

insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values ('65000000-0000-0000-0000-000000000120',
        '10000000-0000-0000-0000-000000000120',
        '20000000-0000-0000-0000-000000000120',
        'accepted','pickup',1000,1000,'paid')
on conflict do nothing;

insert into payment_records(reference,marketplace,order_id,customer_id,amount_kobo,status,mode)
values ('CANCEL-SETTLEMENT-RACE-120','shopping',
        '65000000-0000-0000-0000-000000000120',
        '10000000-0000-0000-0000-000000000120',
        1000,'initialized','jajigo_collects')
on conflict (reference) do nothing;

insert into commission_records(payment_id,order_id,business_id,gross_kobo,rate_percent,commission_kobo,net_kobo,mode,settled,voided)
select pr.id,o.id,o.business_id,1000,10,100,900,'jajigo_collects',false,false
from payment_records pr
join orders o on o.id=pr.order_id
where pr.reference='CANCEL-SETTLEMENT-RACE-120'
  and not exists(select 1 from commission_records cr where cr.order_id=o.id);
SQL

# Hold the order lock before the settlement request reads its payment row.
# The settlement session then reads "initialized" and blocks on the order row.
(
  psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
begin;
select id from orders
where id='65000000-0000-0000-0000-000000000120'
for update;
select pg_sleep(1.2);
update orders
set status='cancelled',cancel_reason='concurrent cancellation test'
where id='65000000-0000-0000-0000-000000000120';
commit;
SQL
) >"$tmp/cancel-settlement-cancel.log" 2>&1 &
cancel_pid=$!

sleep 0.2
set +e
settlement_result="$(psql -X -v ON_ERROR_STOP=1 -qAt -c "select public.settle_payment('CANCEL-SETTLEMENT-RACE-120',1000,'test','{}'::jsonb)->>'status';" 2>"$tmp/cancel-settlement-settle.log")"
settlement_status=$?
wait "$cancel_pid"
cancel_status=$?
set -e

echo "CANCELLATION STATE AFTER COMMIT: $(psql -X -v ON_ERROR_STOP=1 -qAt -c \"select status || ':' || payment_status from orders where id='65000000-0000-0000-0000-000000000120'\")"
echo "PAYMENT RECORD STATE AFTER CANCELLATION: $(psql -X -v ON_ERROR_STOP=1 -qAt -c \"select status from payment_records where reference='CANCEL-SETTLEMENT-RACE-120'\")"

if [ "$cancel_status" -ne 0 ] || [ "$settlement_status" -ne 0 ] || [ "$settlement_result" != "already_refunded" ]; then
  cat "$tmp/cancel-settlement-cancel.log" "$tmp/cancel-settlement-settle.log"
  echo "Cancellation/settlement race did not serialize to one refunded outcome: $settlement_result" >&2
  exit 1
fi

psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
do $assert_cancel_settlement_race$
begin
  if (select status from orders where id='65000000-0000-0000-0000-000000000120') <> 'cancelled'
     or (select payment_status from orders where id='65000000-0000-0000-0000-000000000120') <> 'refunded' then
    raise exception 'cancellation/settlement race left an inconsistent order state';
  end if;
  if (select status from payment_records where reference='CANCEL-SETTLEMENT-RACE-120') <> 'refunded' then
    raise exception 'late settlement overwrote the cancellation refund';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000120') <> 1000 then
    raise exception 'cancellation/settlement race did not refund customer exactly once';
  end if;
  if (select pending_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000121') <> 0 then
    raise exception 'cancellation/settlement race left seller pending earnings';
  end if;
  if exists(select 1 from commission_records
            where order_id='65000000-0000-0000-0000-000000000120' and not voided) then
    raise exception 'cancellation/settlement race left an active commission';
  end if;
  if (select count(*) from customer_refunds
      where order_id='65000000-0000-0000-0000-000000000120'
        and payment_id=(select id from payment_records where reference='CANCEL-SETTLEMENT-RACE-120')
        and kind='order_cancelled' and amount_kobo=1000) <> 1 then
    raise exception 'cancellation/settlement race did not create exactly one refund record';
  end if;
  if (select count(*) from wallet_transactions
      where wallet_id='50000000-0000-0000-0000-000000000120'
        and payment_id=(select id from payment_records where reference='CANCEL-SETTLEMENT-RACE-120')
        and kind='refund' and amount_kobo=1000) <> 1 then
    raise exception 'cancellation/settlement race did not create exactly one refund ledger entry';
  end if;
  if exists(select 1 from wallet_transactions
            where wallet_id='50000000-0000-0000-0000-000000000121'
              and payment_id=(select id from payment_records where reference='CANCEL-SETTLEMENT-RACE-120')
              and kind='earning_pending') then
    raise exception 'late settlement created seller earnings after cancellation';
  end if;
end
$assert_cancel_settlement_race$;
SQL

echo 'POSTGRES FINANCIAL CONCURRENCY TEST PASSED: cancellation versus payment settlement'
