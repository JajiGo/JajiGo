#!/usr/bin/env bash
set -euo pipefail
: "${PGHOST:?PGHOST is required}"
: "${PGUSER:?PGUSER is required}"
: "${PGDATABASE:?PGDATABASE is required}"
export PGOPTIONS="${PGOPTIONS:-} -c lock_timeout=8s -c statement_timeout=20s"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

insert_booking() {
  local id="$1" output="$2"
  psql -X -v ON_ERROR_STOP=1 -qAt -c "insert into public.service_bookings
    (id,business_id,service_id,scheduled_at,status)
    values ('$id','20000000-0000-0000-0000-000000000221',
      '30000000-0000-0000-0000-000000000221',
      '2031-01-01 10:00:00+00','requested');" >"$output" 2>&1
}

set +e
insert_booking '40000000-0000-0000-0000-000000000231' "$tmp/a.log" &
a=$!
insert_booking '40000000-0000-0000-0000-000000000232' "$tmp/b.log" &
b=$!
wait "$a"; status_a=$?
wait "$b"; status_b=$?
set -e

if { [ "$status_a" -eq 0 ] && [ "$status_b" -eq 0 ]; } || { [ "$status_a" -ne 0 ] && [ "$status_b" -ne 0 ]; }; then
  cat "$tmp/a.log" "$tmp/b.log"
  echo "Expected exactly one concurrent appointment insert to succeed" >&2
  exit 1
fi

psql -X -v ON_ERROR_STOP=1 -q <<'SQL'
do $assert_concurrent_booking$
begin
  if (select count(*) from public.service_bookings
      where business_id='20000000-0000-0000-0000-000000000221'
        and scheduled_at='2031-01-01 10:00:00+00'
        and status='requested') <> 1 then
    raise exception 'concurrent booking race did not preserve exactly one appointment';
  end if;
end
$assert_concurrent_booking$;
SQL
