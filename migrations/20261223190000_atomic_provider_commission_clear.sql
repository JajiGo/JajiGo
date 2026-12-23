-- Provider-collected commission clearing must be atomic and carry receipt evidence.
begin;

create unique index if not exists financial_audit_provider_commission_reference_unique
  on public.financial_audit_log(entity_id, (details->>'payment_reference'))
  where action = 'provider_commission_received'
    and entity = 'businesses'
    and details ? 'payment_reference';

create or replace function public.clear_provider_commissions_atomic(
  p_business_id uuid,
  p_admin_id uuid,
  p_payment_reference text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  current_owner uuid;
  total_kobo bigint := 0;
  record_count bigint := 0;
  record_ids uuid[];
  reference text := btrim(coalesce(p_payment_reference, ''));
begin
  if p_business_id is null or p_admin_id is null
     or length(reference) < 3 or length(reference) > 120
     or reference ~ '[[:cntrl:]]' then
    raise exception 'commission_payment_reference_required';
  end if;

  select b.owner_id into current_owner
  from public.businesses b
  where b.id = p_business_id
  for update;

  if not found then
    raise exception 'commission_business_not_found';
  end if;

  if not exists (
    select 1 from public.profiles p
    where p.id = p_admin_id and p.role::text = 'admin' and coalesce(p.is_active, false)
  ) then
    raise exception 'commission_clear_forbidden';
  end if;

  -- Serialize clearing attempts for this business and only settle the rows
  -- that are still outstanding and not voided.
  perform 1
  from public.commission_records cr
  where cr.business_id = p_business_id
    and cr.mode::text = 'provider_collects'
    and not coalesce(cr.settled, false)
    and not coalesce(cr.voided, false)
  for update;

  with updated as (
    update public.commission_records cr
    set settled = true
    where cr.business_id = p_business_id
      and cr.mode::text = 'provider_collects'
      and not coalesce(cr.settled, false)
      and not coalesce(cr.voided, false)
    returning cr.id, cr.commission_kobo
  )
  select count(*)::bigint,
         coalesce(sum(updated.commission_kobo), 0)::bigint,
         coalesce(array_agg(updated.id), array[]::uuid[])
  into record_count, total_kobo, record_ids
  from updated;

  if record_count = 0 then
    return jsonb_build_object('status', 'nothing_owed');
  end if;

  insert into public.financial_audit_log(action, entity, entity_id, details)
  values (
    'provider_commission_received',
    'businesses',
    p_business_id::text,
    jsonb_build_object(
      'admin_id', p_admin_id,
      'owner_id', current_owner,
      'payment_reference', reference,
      'record_ids', record_ids,
      'record_count', record_count,
      'total_kobo', total_kobo,
      'mode', 'provider_collects'
    )
  );

  return jsonb_build_object(
    'status', 'cleared',
    'business_id', p_business_id,
    'owner_id', current_owner,
    'payment_reference', reference,
    'record_count', record_count,
    'total_kobo', total_kobo,
    'record_ids', record_ids
  );
end
$function$;

revoke all on function public.clear_provider_commissions_atomic(uuid, uuid, text)
  from public, anon, authenticated;
grant execute on function public.clear_provider_commissions_atomic(uuid, uuid, text)
  to service_role;

commit;
