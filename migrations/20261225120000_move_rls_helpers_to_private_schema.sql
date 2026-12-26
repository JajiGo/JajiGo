-- Move privileged RLS checks into a non-exposed schema while keeping
-- SECURITY INVOKER compatibility functions in public for existing RPC callers.
-- Policies are rewritten from catalog expressions so their predicates, roles,
-- command types, and permissive/restrictive modes remain unchanged.
begin;

create schema if not exists private;
revoke all on schema private from public, anon;
grant usage on schema private to authenticated, service_role;

create or replace function private.is_admin()
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, auth, public
as $function$
  select exists (
    select 1
    from public.profiles
    where id = auth.uid()
      and role = 'admin'
      and is_active
  );
$function$;

create or replace function private.owns_business(b uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, auth, public
as $function$
  select exists (
    select 1
    from public.businesses
    where id = b
      and owner_id = auth.uid()
  );
$function$;

revoke all on function private.is_admin() from public, anon;
revoke all on function private.owns_business(uuid) from public, anon;
grant execute on function private.is_admin() to authenticated, service_role;
grant execute on function private.owns_business(uuid) to authenticated, service_role;

-- Preserve the public signatures for callers, but make them invoker-rights
-- wrappers. The privileged implementation is only in the private schema.
create or replace function public.is_admin()
returns boolean
language sql
stable
security invoker
set search_path = pg_catalog, public, private
as $function$
  select private.is_admin();
$function$;

create or replace function public.owns_business(b uuid)
returns boolean
language sql
stable
security invoker
set search_path = pg_catalog, public, private
as $function$
  select private.owns_business(b);
$function$;

revoke all on function public.is_admin() from public, anon;
revoke all on function public.owns_business(uuid) from public, anon;
grant execute on function public.is_admin() to authenticated, service_role;
grant execute on function public.owns_business(uuid) to authenticated, service_role;

-- Repoint every existing policy that invokes either helper. The expression
-- text is preserved except for schema-qualifying these two function names.
do $policies$
declare
  p record;
  using_sql text;
  check_sql text;
  alter_sql text;
begin
  for p in
    select n.nspname as schema_name,
           c.relname as table_name,
           pol.polname as policy_name,
           pg_get_expr(pol.polqual, pol.polrelid) as using_expr,
           pg_get_expr(pol.polwithcheck, pol.polrelid) as check_expr
    from pg_policy pol
    join pg_class c on c.oid = pol.polrelid
    join pg_namespace n on n.oid = c.relnamespace
    where coalesce(pg_get_expr(pol.polqual, pol.polrelid), '') ~* '\m(is_admin|owns_business)\s*\('
       or coalesce(pg_get_expr(pol.polwithcheck, pol.polrelid), '') ~* '\m(is_admin|owns_business)\s*\('
  loop
    using_sql := case when p.using_expr is null then null else
      regexp_replace(
        regexp_replace(
          regexp_replace(
            regexp_replace(p.using_expr, '\mpublic\.is_admin\s*\(', 'private.is_admin(', 'gi'),
            '\mpublic\.owns_business\s*\(', 'private.owns_business(', 'gi'
          ),
          '(^|[^.[:alnum:]_])is_admin\s*\(', '\1private.is_admin(', 'gi'
        ),
        '(^|[^.[:alnum:]_])owns_business\s*\(', '\1private.owns_business(', 'gi'
      ) end;
    check_sql := case when p.check_expr is null then null else
      regexp_replace(
        regexp_replace(
          regexp_replace(
            regexp_replace(p.check_expr, '\mpublic\.is_admin\s*\(', 'private.is_admin(', 'gi'),
            '\mpublic\.owns_business\s*\(', 'private.owns_business(', 'gi'
          ),
          '(^|[^.[:alnum:]_])is_admin\s*\(', '\1private.is_admin(', 'gi'
        ),
        '(^|[^.[:alnum:]_])owns_business\s*\(', '\1private.owns_business(', 'gi'
      ) end;

    alter_sql := format('alter policy %I on %I.%I', p.policy_name, p.schema_name, p.table_name);
    if using_sql is not null then
      alter_sql := alter_sql || format(' using (%s)', using_sql);
    end if;
    if check_sql is not null then
      alter_sql := alter_sql || format(' with check (%s)', check_sql);
    end if;
    execute alter_sql;
  end loop;
end
$policies$;

commit;
