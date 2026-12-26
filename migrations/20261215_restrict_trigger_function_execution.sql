-- Trigger functions are invoked by their attached triggers, not by client RPC calls.
-- Remove direct API execution rights while preserving trigger execution.
-- The RLS helpers is_admin() and owns_business(uuid) remain callable because
-- policies use them. current_role_of_user() is not policy-referenced and only
-- needs to be available to signed-in users, so remove anonymous RPC access.

begin;

revoke all on function public.business_approved_notice() from public, anon, authenticated, service_role;
revoke all on function public.business_id_default() from public, anon, authenticated, service_role;
revoke all on function public.orders_cancel_money() from public, anon, authenticated, service_role;
revoke all on function public.profile_welcome() from public, anon, authenticated, service_role;
revoke all on function public.record_service_commission() from public, anon, authenticated, service_role;
revoke all on function public.release_order_earnings() from public, anon, authenticated, service_role;
revoke all on function public.sync_id_on_file() from public, anon, authenticated, service_role;

revoke all on function public.current_role_of_user() from public, anon;
grant execute on function public.current_role_of_user() to authenticated, service_role;

commit;
