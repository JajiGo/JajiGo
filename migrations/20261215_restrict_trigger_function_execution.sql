-- Trigger functions are invoked by their attached triggers, not by client RPC calls.
-- Remove direct API execution rights while preserving trigger execution.
-- The RLS helper functions is_admin() and owns_business(uuid) intentionally
-- remain callable because public-role policies use them.

begin;

revoke all on function public.business_approved_notice() from public, anon, authenticated, service_role;
revoke all on function public.business_id_default() from public, anon, authenticated, service_role;
revoke all on function public.profile_welcome() from public, anon, authenticated, service_role;
revoke all on function public.record_service_commission() from public, anon, authenticated, service_role;
revoke all on function public.release_order_earnings() from public, anon, authenticated, service_role;
revoke all on function public.sync_id_on_file() from public, anon, authenticated, service_role;

commit;
