-- The backend uses service_role for all public-schema data access.
-- The anon client is used only for Supabase Auth password verification.
-- Remove direct table/sequence privileges from API roles; RLS alone is not
-- sufficient because TRUNCATE and several maintenance/DDL-adjacent privileges
-- are not row-filtered by RLS.
begin;

revoke all privileges on all tables in schema public
  from public, anon, authenticated;

revoke all privileges on all sequences in schema public
  from public, anon, authenticated;

-- Supabase currently has permissive default ACLs for both migration/object
-- owner roles. Revoke defaults as well, so newly created objects do not
-- silently regain direct API-role grants.
alter default privileges for role postgres in schema public
  revoke all on tables from public, anon, authenticated;
alter default privileges for role postgres in schema public
  revoke all on sequences from public, anon, authenticated;

alter default privileges for role supabase_admin in schema public
  revoke all on tables from public, anon, authenticated;
alter default privileges for role supabase_admin in schema public
  revoke all on sequences from public, anon, authenticated;

-- SECURITY DEFINER/RPC functions must opt in to execution grants explicitly.
-- Existing RLS helper functions retain their current ACLs; this changes only
-- defaults for functions created later by either schema-owner role.
alter default privileges for role postgres in schema public
  revoke execute on functions from public, anon, authenticated;
alter default privileges for role supabase_admin in schema public
  revoke execute on functions from public, anon, authenticated;

commit;
