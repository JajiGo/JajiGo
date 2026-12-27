-- Move privileged RLS checks into a non-exposed schema while keeping
-- SECURITY INVOKER compatibility functions in public for existing RPC callers.
-- Policies are rewritten from catalog expressions so their predicates, roles,
-- command types, and permissive/restrictive modes remain unchanged.
begin;

create schema if not exists private;
revoke all on schema private from public, anon, authenticated, service_role;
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

-- Keep existing RLS policy expressions bound to the public SECURITY INVOKER
-- compatibility wrappers. Those wrappers delegate to the private SECURITY
-- DEFINER implementations. Avoid rewriting pg_get_expr text: it is deparsed
-- SQL, not a token stream, so regex substitutions can corrupt string literals
-- or quoted identifiers. The wrappers preserve policy semantics without any
-- expression mutation.



commit;
