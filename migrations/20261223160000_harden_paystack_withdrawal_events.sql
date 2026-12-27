-- Keep raw Paystack withdrawal events server-only.
-- The SECURITY DEFINER event RPC is the only intended write path.
begin;

alter table public.paystack_withdrawal_events enable row level security;

revoke all on table public.paystack_withdrawal_events
  from public, anon, authenticated, service_role;

commit;
