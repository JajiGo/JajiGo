-- Make Shopping payment settings and their financial audit record atomic.
-- The RPC is called only by the trusted server-side service role. It verifies
-- the supplied actor again in the database before changing financial settings.
begin;

create or replace function public.update_shopping_payment_settings(
  p_admin uuid,
  p_mode text,
  p_commission_percent numeric
) returns void
language plpgsql
security definer
set search_path = public
as $function$
declare
  actor_role text;
  changed_at timestamptz := now();
begin
  if p_mode not in ('jajigo_collects', 'provider_collects') then
    raise exception 'invalid_payment_mode';
  end if;

  if p_commission_percent is null
     or p_commission_percent < 0
     or p_commission_percent > 50 then
    raise exception 'invalid_commission_percent';
  end if;

  select role into actor_role
  from public.profiles
  where id = p_admin
  for share;

  if actor_role is distinct from 'admin' then
    raise exception 'admin_required';
  end if;

  insert into public.platform_settings (key, value, updated_at)
  values
    ('payment_mode_shopping', to_jsonb(p_mode), changed_at),
    ('commission_percent_shopping', to_jsonb(p_commission_percent), changed_at)
  on conflict (key) do update
    set value = excluded.value,
        updated_at = excluded.updated_at;

  insert into public.financial_audit_log
    (actor_id, action, entity, entity_id, details)
  values
    (p_admin, 'payment_settings_changed', 'platform_settings', 'shopping',
     jsonb_build_object(
       'mode', p_mode,
       'commission_percent', p_commission_percent
     ));
end
$function$;

revoke all on function public.update_shopping_payment_settings(uuid, text, numeric)
  from public, anon, authenticated;
grant execute on function public.update_shopping_payment_settings(uuid, text, numeric)
  to service_role;

commit;
