-- Restrict the audit log to the trusted server-side service role.
-- RLS does not protect TRUNCATE; the row-level immutability trigger does not fire
-- for TRUNCATE. API roles must have no direct table or sequence privileges.
begin;

revoke all privileges on table public.financial_audit_log
  from public, anon, authenticated, service_role;

grant select, insert on table public.financial_audit_log to service_role;

revoke all privileges on sequence public.financial_audit_log_id_seq
  from public, anon, authenticated, service_role;

grant usage, select on sequence public.financial_audit_log_id_seq to service_role;

commit;
