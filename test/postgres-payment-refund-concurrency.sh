#!/usr/bin/env bash
set -euo pipefail

: "${PGHOST:?PGHOST is required}"
: "${PGUSER:?PGUSER is required}"
: "${PGDATABASE:?PGDATABASE is required}"
export PGOPTIONS="${PGOPTIONS:-} -c lock_timeout=8s -c statement_timeout=20s"

# Two different successful Paystack references race to settle the same order.
# Exactly one payment may settle; the other must be returned to the customer wallet.
psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
insert into profiles(id) values
 ('10000000-0000-0000-0000-000000000301'),
 ('10000000-0000-0000-0000-000000000302')
on conflict do nothing;

insert into businesses(id,owner_id,marketplace,name,verification) values
 ('20000000-0000-0000-0000-000000000301',
  '10000000-0000-0000-0000-000000000302',
  'shopping','Concurrent Refund Shop','approved')
on conflict do nothing;

insert into wallet_accounts(id,owner_id,business_id,available_kobo,pending_kobo) values
 ('50000000-0000-0000-0000-000000000301',
  '10000000-0000-0000-0000-000000000301',null,0,0)
on conflict (owner_id) where business_id is null do update
set available_kobo=0,pending_kobo=0;

insert into platform_settings(key,value)
values ('commission_percent_shopping','10'::jsonb)
on conflict(key) do update set value=excluded.value;

insert into orders(id,customer_id,business_id,status,fulfilment,subtotal_kobo,total_kobo,payment_status)
values ('60000000-0000-0000-0000-000000000301',
        '10000000-0000-0000-0000-000000000301',
        '20000000-0000-0000-0000-000000000301',
        'pending','pickup',2000,2000,'unpaid')
on conflict do nothing;

insert into payment_records(reference,marketplace,order_id,customer_id,amount_kobo,status,mode)
values
 ('RACE-SETTLE-A','shopping','60000000-0000-0000-0000-000000000301',
  '10000000-0000-0000-0000-000000000301',2000,'initialized','jajigo_collects'),
 ('RACE-SETTLE-B','shopping','60000000-0000-0000-0000-000000000301',
  '10000000-0000-0000-0000-000000000301',2000,'initialized','jajigo_collects')
on conflict(reference) do nothing;
SQL

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

settle() {
  local reference="$1" output="$2"
  psql -X -v ON_ERROR_STOP=1 -qAt -c "select public.settle_payment('$reference',2000,'test','{}'::jsonb);" >"$output" 2>&1
}

set +e
settle 'RACE-SETTLE-A' "$tmp/a.log" &
pid_a=$!
settle 'RACE-SETTLE-B' "$tmp/b.log" &
pid_b=$!
wait "$pid_a"; status_a=$?
wait "$pid_b"; status_b=$?
set -e

if [ "$status_a" -ne 0 ] || [ "$status_b" -ne 0 ]; then
  cat "$tmp/a.log" "$tmp/b.log"
  echo "Concurrent payment settlement returned a database error" >&2
  exit 1
fi

combined="$(cat "$tmp/a.log" "$tmp/b.log")"
settled_count="$(printf '%s\n' "$combined" | grep -c '"status": "settled"' || true)"
refunded_count="$(printf '%s\n' "$combined" | grep -c '"status": "refunded_to_wallet"' || true)"
if [ "$settled_count" -ne 1 ] || [ "$refunded_count" -ne 1 ]; then
  printf '%s\n' "$combined" >&2
  echo "Expected one settled payment and one refunded duplicate payment" >&2
  exit 1
fi

psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
do $assert_concurrent_payment_refund$
begin
  if (select count(*) from payment_records
      where reference in ('RACE-SETTLE-A','RACE-SETTLE-B') and status='success') <> 1 then
    raise exception 'same-order payment race settled more than one payment';
  end if;
  if (select count(*) from payment_records
      where reference in ('RACE-SETTLE-A','RACE-SETTLE-B') and status='refunded') <> 1 then
    raise exception 'losing same-order payment was not marked refunded';
  end if;
  if (select available_kobo from wallet_accounts
      where id='50000000-0000-0000-0000-000000000301') <> 2000 then
    raise exception 'duplicate successful charge was not refunded exactly once to customer wallet';
  end if;

  if (select count(*)
      from wallet_transactions wt
      join payment_records pr on pr.id = wt.payment_id
      where pr.reference in ('RACE-SETTLE-A','RACE-SETTLE-B')
        and pr.status = 'refunded'
        and wt.kind = 'refund'
        and wt.amount_kobo = 2000
        and wt.wallet_id = '50000000-0000-0000-0000-000000000301') <> 1 then
    raise exception 'duplicate payment refund must create exactly one matching customer wallet ledger entry';
  end if;
  if (select count(*)
      from customer_refunds cr
      join payment_records pr on pr.id = cr.payment_id
      where pr.reference in ('RACE-SETTLE-A','RACE-SETTLE-B')
        and pr.status = 'refunded'
        and cr.kind = 'duplicate_payment'
        and cr.amount_kobo = 2000) <> 1 then
    raise exception 'duplicate payment must create exactly one matching customer refund record';
  end if;
  if (select pending_kobo from wallet_accounts
      where owner_id='10000000-0000-0000-0000-000000000302'
        and business_id='20000000-0000-0000-0000-000000000301') <> 1800 then
    raise exception 'seller earnings were not credited exactly once';
  end if;
  if (select count(*) from commission_records
      where order_id='60000000-0000-0000-0000-000000000301' and not voided) <> 1 then
    raise exception 'duplicate payment created duplicate commission records';
  end if;
end
$assert_concurrent_payment_refund$;
SQL

# Retry the losing Paystack reference after the concurrent refund has committed.
# A retry must return already_settled and leave both the balance and ledger untouched.
refunded_reference="$(psql -X -v ON_ERROR_STOP=1 -qAt -c "
  select reference from payment_records
  where reference in ('RACE-SETTLE-A','RACE-SETTLE-B')
    and status='refunded'
")"
if [ -z "$refunded_reference" ]; then
  echo "Could not identify the refunded duplicate payment for retry" >&2
  exit 1
fi
before_wallet="$(psql -X -v ON_ERROR_STOP=1 -qAt -c "
  select available_kobo from wallet_accounts
  where id='50000000-0000-0000-0000-000000000301'
")"
before_ledger="$(psql -X -v ON_ERROR_STOP=1 -qAt -c "
  select count(*) from wallet_transactions wt
  join payment_records pr on pr.id=wt.payment_id
  where pr.reference='$refunded_reference' and wt.kind='refund'
")"
before_refunds="$(psql -X -v ON_ERROR_STOP=1 -qAt -c "
  select count(*) from customer_refunds cr
  join payment_records pr on pr.id=cr.payment_id
  where pr.reference='$refunded_reference'
")"
retry_result="$(psql -X -v ON_ERROR_STOP=1 -qAt -c "
  select public.settle_payment('$refunded_reference',2000,'retry','{}'::jsonb)
")"
if ! printf '%s' "$retry_result" | grep -q '"status": "already_settled"'; then
  printf '%s\n' "$retry_result" >&2
  echo "Duplicate refund retry did not return already_settled" >&2
  exit 1
fi
after_wallet="$(psql -X -v ON_ERROR_STOP=1 -qAt -c "
  select available_kobo from wallet_accounts
  where id='50000000-0000-0000-0000-000000000301'
")"
after_ledger="$(psql -X -v ON_ERROR_STOP=1 -qAt -c "
  select count(*) from wallet_transactions wt
  join payment_records pr on pr.id=wt.payment_id
  where pr.reference='$refunded_reference' and wt.kind='refund'
")"
after_refunds="$(psql -X -v ON_ERROR_STOP=1 -qAt -c "
  select count(*) from customer_refunds cr
  join payment_records pr on pr.id=cr.payment_id
  where pr.reference='$refunded_reference'
")"
if [ "$after_wallet" != "$before_wallet" ] || [ "$after_ledger" != "$before_ledger" ] || [ "$after_refunds" != "$before_refunds" ]; then
  echo "Duplicate refund retry changed wallet balance or created duplicate ledger/refund rows" >&2
  exit 1
fi

echo 'POSTGRES PAYMENT SETTLEMENT RACE PASSED: one order settlement, one duplicate refund, one seller credit'
