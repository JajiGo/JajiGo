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

-- Harden defaults for the role applying this migration. This works in local
-- PostgreSQL integration tests as well as hosted migration environments.
alter default privileges in schema public
  revoke all on tables from public, anon, authenticated;
alter default privileges in schema public
  revoke all on sequences from public, anon, authenticated;
alter default privileges in schema public
  revoke execute on functions from public, anon, authenticated;

-- PostgreSQL grants EXECUTE on newly-created functions to PUBLIC by default.
-- A schema-scoped default-privilege REVOKE cannot cancel that global default:
-- per-schema ACLs are additive. Remove the global default for each owner too.
alter default privileges
  revoke execute on functions from public;

-- Production has used both postgres and supabase_admin as public-schema
-- object owners. Revoke their defaults when those roles exist; local test
-- clusters intentionally do not need to create hosted Supabase roles.
do $default_acl_hardening$
begin
  if exists (select 1 from pg_roles where rolname = 'postgres') then
    execute 'alter default privileges for role postgres in schema public revoke all on tables from public, anon, authenticated';
    execute 'alter default privileges for role postgres in schema public revoke all on sequences from public, anon, authenticated';
    execute 'alter default privileges for role postgres in schema public revoke execute on functions from public, anon, authenticated';
    execute 'alter default privileges for role postgres revoke execute on functions from public';
  end if;

  if exists (select 1 from pg_roles where rolname = 'supabase_admin') then
    execute 'alter default privileges for role supabase_admin in schema public revoke all on tables from public, anon, authenticated';
    execute 'alter default privileges for role supabase_admin in schema public revoke all on sequences from public, anon, authenticated';
    execute 'alter default privileges for role supabase_admin in schema public revoke execute on functions from public, anon, authenticated';
    execute 'alter default privileges for role supabase_admin revoke execute on functions from public';
  end if;
end
$default_acl_hardening$;

commit;
