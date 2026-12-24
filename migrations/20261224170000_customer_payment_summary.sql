-- Customer payment dashboard totals must cover the full history, not the
-- most recent REST page. Keep only the display list bounded to 20 records.
begin;

create or replace function public.get_customer_payment_summary(p_customer uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  lagos_now timestamp without time zone;
  today_start timestamptz;
  month_start timestamptz;
  year_start timestamptz;
  result jsonb;
begin
  if p_customer is null then
    raise exception using message = 'CUSTOMER_PAYMENT_SUMMARY_FORBIDDEN', errcode = '42501';
  end if;

  lagos_now := now() at time zone 'Africa/Lagos';
  today_start := date_trunc('day', lagos_now) at time zone 'Africa/Lagos';
  month_start := date_trunc('month', lagos_now) at time zone 'Africa/Lagos';
  year_start := date_trunc('year', lagos_now) at time zone 'Africa/Lagos';

  select jsonb_build_object(
    'today_kobo', coalesce(sum(pr.amount_kobo) filter (where pr.verified_at >= today_start),0)::bigint,
    'month_kobo', coalesce(sum(pr.amount_kobo) filter (where pr.verified_at >= month_start),0)::bigint,
    'year_kobo', coalesce(sum(pr.amount_kobo) filter (where pr.verified_at >= year_start),0)::bigint,
    'payments', coalesce((
      select jsonb_agg(to_jsonb(recent) order by recent.verified_at desc)
      from (
        select amount_kobo,channel,verified_at,order_id,status
        from public.payment_records
        where customer_id = p_customer and status = 'success' and verified_at <= now()
        order by verified_at desc
        limit 20
      ) recent
    ), '[]'::jsonb)
  )
  into result
  from public.payment_records pr
  where pr.customer_id = p_customer
    and pr.status = 'success'
    and pr.verified_at <= now();

  return result;
end
$function$;

revoke all on function public.get_customer_payment_summary(uuid)
  from public, anon, authenticated;
grant execute on function public.get_customer_payment_summary(uuid)
  to service_role;

commit;
