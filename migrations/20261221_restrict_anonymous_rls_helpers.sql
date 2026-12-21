-- These SECURITY DEFINER helpers are used by authenticated RLS policies.
-- Anonymous callers have no authenticated identity and must not invoke them
-- through the exposed PostgREST RPC surface.

begin;

revoke all on function public.current_role_of_user() from public, anon;
revoke all on function public.is_admin() from public, anon;
revoke all on function public.owns_business(uuid) from public, anon;

grant execute on function public.current_role_of_user() to authenticated, service_role;
grant execute on function public.is_admin() to authenticated, service_role;
grant execute on function public.owns_business(uuid) to authenticated, service_role;

commit;
