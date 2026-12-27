-- Keep policy helpers callable by signed-in sessions, but never by anon/PUBLIC.
-- current_role_of_user() is not referenced by any RLS policy and is a
-- server-side helper only, so it is service_role-only.
-- Moving these functions out of public requires a separate reviewed change
-- because downstream migrations and policy definitions may schema-qualify them.
begin;

revoke all on function public.current_role_of_user() from public, anon, authenticated;
grant execute on function public.current_role_of_user() to service_role;

revoke all on function public.is_admin() from public, anon;
grant execute on function public.is_admin() to authenticated, service_role;

revoke all on function public.owns_business(uuid) from public, anon;
grant execute on function public.owns_business(uuid) to authenticated, service_role;

commit;
