#!/usr/bin/env bash
set -euo pipefail

: "${PGHOST:?PGHOST is required}"
: "${PGUSER:?PGUSER is required}"
: "${PGDATABASE:?PGDATABASE is required}"
export PGOPTIONS="${PGOPTIONS:-} -c lock_timeout=8s -c statement_timeout=20s"

# One owner has two separate Shopping businesses and wallets.
psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
insert into profiles(id) values
 ('10000000-0000-0000-0000-000000000201'),
 ('10000000-0000-0000-0000-000000000202')
on conflict do nothing;

insert into businesses(id,owner_id,marketplace,name,verification) values
 ('20000000-0000-0000-0000-000000000201','10000000-0000-0000-0000-000000000201','shopping','Withdrawal Race Shop A','approved'),
 ('20000000-0000-0000-0000-000000000202','10000000-0000-0000-0000-000000000201','shopping','Withdrawal Race Shop B','approved'),
 ('20000000-0000-0000-0000-000000000203','10000000-0000-0000-0000-000000000202','shopping','Other Owner Shop','approved')
on conflict do nothing;

insert into wallet_accounts(id,owner_id,business_id,available_kobo,pending_kobo) values
 ('50000000-0000-0000-0000-000000000201','10000000-0000-0000-0000-000000000201','20000000-0000-0000-0000-000000000201',10000,0),
 ('50000000-0000-0000-0000-000000000202','10000000-0000-0000-0000-000000000201','20000000-0000-0000-0000-000000000202',10000,0),
 ('50000000-0000-0000-0000-000000000203','10000000-0000-0000-0000-000000000202','20000000-0000-0000-0000-000000000203',10000,0)
on conflict (owner_id,business_id) do update
set available_kobo=excluded.available_kobo,pending_kobo=0;

insert into platform_settings(key,value)
values ('min_withdrawal_kobo','1000'::jsonb)
on conflict(key) do update set value=excluded.value;
SQL

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

request_withdrawal() {
  local business="$1" amount="$2" output="$3"
  psql -X -v ON_ERROR_STOP=1 -qAt -c "select public.request_seller_withdrawal_for_business(
    '10000000-0000-0000-0000-000000000201'::uuid,
    '$business'::uuid,
    $amount,
    'Test Bank',
    '044',
    '0123456789',
    'Verified Test Owner'
  );" >"$output" 2>&1
}

# Both requests target the same wallet and jointly exceed its balance.
set +e
request_withdrawal '20000000-0000-0000-0000-000000000201' 7000 "$tmp/race-a.log" &
pid_a=$!
request_withdrawal '20000000-0000-0000-0000-000000000201' 7000 "$tmp/race-b.log" &
pid_b=$!
wait "$pid_a"; status_a=$?
wait "$pid_b"; status_b=$?
set -e

if { [ "$status_a" -eq 0 ] && [ "$status_b" -eq 0 ]; } || { [ "$status_a" -ne 0 ] && [ "$status_b" -ne 0 ]; }; then
  cat "$tmp/race-a.log" "$tmp/race-b.log"
  echo "Expected exactly one withdrawal to win the wallet-balance race" >&2
  exit 1
fi

# A business owner cannot request a withdrawal against another owner's business.
set +e
request_withdrawal '20000000-0000-0000-0000-000000000203' 1000 "$tmp/foreign-owner.log"
foreign_status=$?
set -e
if [ "$foreign_status" -eq 0 ]; then
  echo "A foreign owner unexpectedly withdrew against another business" >&2
  exit 1
fi

psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
do $assert_withdrawal_isolation$
begin
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000201') <> 3000 then
    raise exception 'withdrawal race overspent or mis-debited the selected business wallet';
  end if;
  if (select count(*) from withdrawal_requests where wallet_id='50000000-0000-0000-0000-000000000201') <> 1 then
    raise exception 'withdrawal race created other than one request';
  end if;
  if (select count(*) from wallet_transactions where wallet_id='50000000-0000-0000-0000-000000000201' and kind='withdrawal') <> 1 then
    raise exception 'withdrawal race created duplicate ledger debits';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000202') <> 10000 then
    raise exception 'withdrawal against business A changed business B wallet';
  end if;
  if (select available_kobo from wallet_accounts where id='50000000-0000-0000-0000-000000000203') <> 10000 then
    raise exception 'foreign-owner withdrawal changed the other owner wallet';
  end if;
  if exists(select 1 from withdrawal_requests where wallet_id in (
    '50000000-0000-0000-0000-000000000202',
    '50000000-0000-0000-0000-000000000203'
  )) then
    raise exception 'withdrawal request escaped its selected business wallet';
  end if;
end
$assert_withdrawal_isolation$;
SQL

echo 'POSTGRES WITHDRAWAL CONCURRENCY TESTS PASSED: no overspend, duplicate debit, cross-business leak, or foreign-owner access'
