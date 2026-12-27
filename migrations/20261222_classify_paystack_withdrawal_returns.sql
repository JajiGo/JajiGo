-- Follow-up correction: classify verified Paystack failed/reversed withdrawal returns.
-- Read-only available-wallet reconciliation against classified wallet ledger movements.
-- Ambiguous adjustments and unknown ledger kinds are surfaced for manual review;
-- they are never silently included or ignored as if the report were clean.

begin;

create or replace function public.get_available_wallet_reconciliation(p_admin uuid)
returns table (
  wallet_id uuid,
  owner_id uuid,
  business_id uuid,
  business_name text,
  actual_available_kobo bigint,
  ledger_available_kobo bigint,
  variance_kobo bigint,
  unclassified_ledger_rows bigint,
  issue text
)
language plpgsql
security definer
set search_path = public
as $function$
begin
  if p_admin is null or not exists (
    select 1 from profiles p
    where p.id = p_admin and p.role::text = 'admin' and coalesce(p.is_active, false)
  ) then
    raise exception using message = 'WALLET_RECONCILIATION_FORBIDDEN', errcode = '42501';
  end if;

  return query
  with ledger as (
    select
      wt.wallet_id,
      coalesce(sum(wt.amount_kobo) filter (
        where wt.kind in (
          'earning_released', 'withdrawal', 'credit_spent', 'credit_restored',
          'refund', 'refund_to_wallet', 'order_refund', 'service_refund',
          'unsupported_payment_scope', 'payment_amount_mismatch', 'duplicate_payment',
          'late_payment', 'payment_mismatch'
        )
        or (
          wt.kind = 'adjustment'
          and (
            coalesce(wt.note, '') ilike '%withdrawal rejected%'
            or coalesce(wt.note, '') ilike '%Paystack rejected transfer%'
            or coalesce(wt.note, '') ilike '%Paystack withdrawal failed%'
            or coalesce(wt.note, '') ilike '%Paystack withdrawal reversed%'
            or coalesce(wt.note, '') ilike '%bank transfer could not be completed%'
          )
        )
      ), 0)::bigint as ledger_available_kobo,
      count(*) filter (
        where wt.kind = 'adjustment'
          and not (
            coalesce(wt.note, '') ilike '%withdrawal rejected%'
            or coalesce(wt.note, '') ilike '%Paystack rejected transfer%'
            or coalesce(wt.note, '') ilike '%Paystack withdrawal failed%'
            or coalesce(wt.note, '') ilike '%Paystack withdrawal reversed%'
            or coalesce(wt.note, '') ilike '%bank transfer could not be completed%'
            or coalesce(wt.note, '') ilike '%pending earning%'
            or coalesce(wt.note, '') ilike '%pending commission%'
            or coalesce(wt.note, '') ilike '%earning reversal%'
            or coalesce(wt.note, '') ilike '%commission reversal%'
            or coalesce(wt.note, '') ilike '%cancelled order%'
            or coalesce(wt.note, '') ilike '%refunded order%'
            or coalesce(wt.note, '') ilike '%order cancelled%'
            or coalesce(wt.note, '') ilike '%cancelled and refunded%'
            or coalesce(wt.note, '') ilike '%order refunded%'
          )
        or wt.kind not in (
          'earning_pending', 'earning_released', 'withdrawal',
          'credit_spent', 'credit_restored', 'refund', 'refund_to_wallet',
          'order_refund', 'service_refund', 'unsupported_payment_scope',
          'payment_amount_mismatch', 'duplicate_payment', 'late_payment',
          'payment_mismatch', 'adjustment'
        )
      )::bigint as unclassified_ledger_rows
    from wallet_transactions wt
    group by wt.wallet_id
  )
  select
    wa.id,
    wa.owner_id,
    wa.business_id,
    b.name,
    wa.available_kobo::bigint,
    coalesce(l.ledger_available_kobo, 0)::bigint,
    (wa.available_kobo - coalesce(l.ledger_available_kobo, 0))::bigint,
    coalesce(l.unclassified_ledger_rows, 0)::bigint,
    case
      when wa.business_id is not null and b.id is null then 'business_missing'
      when wa.business_id is not null and wa.owner_id <> b.owner_id then 'wallet_owner_mismatch'
      when coalesce(l.unclassified_ledger_rows, 0) > 0 then 'unclassified_ledger_rows'
      else 'available_balance_mismatch'
    end
  from wallet_accounts wa
  left join businesses b on b.id = wa.business_id
  left join ledger l on l.wallet_id = wa.id
  where wa.available_kobo <> coalesce(l.ledger_available_kobo, 0)
     or coalesce(l.unclassified_ledger_rows, 0) > 0
     or (wa.business_id is not null and (b.id is null or wa.owner_id <> b.owner_id))
  order by b.name nulls first, wa.owner_id, wa.id;
end
$function$;

revoke all on function public.get_available_wallet_reconciliation(uuid)
  from public, anon, authenticated;
grant execute on function public.get_available_wallet_reconciliation(uuid)
  to service_role;

commit;
