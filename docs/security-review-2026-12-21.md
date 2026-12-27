# JajiGo production security review — 2026-12-21

## Scope and safety

This review used read-only Supabase catalog queries and the connected project's Security Issues report. No production schema, grants, policies, Auth settings, balances, or application deployments were changed.

The branch remains a release candidate only. Production migrations, deployment, PR merge, and live transfers remain blocked.

## SECURITY DEFINER findings

The current Supabase security report identifies nine public-schema SECURITY DEFINER functions executable by anon and authenticated roles.

### Six trigger-only functions

These functions are attached to database triggers and are not intended to be called as PostgREST RPCs:

- public.business_approved_notice()
- public.business_id_default()
- public.profile_welcome()
- public.record_service_commission()
- public.release_order_earnings()
- public.sync_id_on_file()

The branch migration `migrations/20261215_restrict_trigger_function_execution.sql` revokes direct EXECUTE from PUBLIC, anon, authenticated, and service_role for these six trigger functions. PostgreSQL checks trigger-function permission when a trigger is created, not for each trigger invocation; the trigger continues to invoke its function after direct EXECUTE is revoked. The migration must still be exercised in the branch's PostgreSQL integration test and confirmed in the post-migration advisor report.

### Three RLS helper functions

These remain intentionally executable because existing RLS policies call them:

- `public.is_admin()` — returns whether the current `auth.uid()` belongs to an active admin profile.
- `public.owns_business(uuid)` — returns whether the current `auth.uid()` owns the supplied business.
- `public.current_role_of_user()` — returns the current user's profile role, or NULL when `auth.uid()` is NULL.

The production policy catalog confirms that `is_admin()` and `owns_business(uuid)` are used by policies declared for role `public`, including public product/service visibility and authenticated owner/admin row access. Revoking their execution from anon or authenticated without first redesigning those policies can cause policy evaluation failures or break intended access. These helpers return narrow booleans/one caller's own role rather than table rows.

All inspected SECURITY DEFINER functions have `search_path=public`. The production catalog confirms that anon, authenticated, and PUBLIC do not have CREATE privilege on the public schema, reducing object-shadowing risk. This is not a substitute for ongoing review: keep function search paths fixed, qualify sensitive objects where practical, and never add user-controlled dynamic SQL to these helpers.

**Disposition:** preserve `is_admin()` and `owns_business(uuid)` for policy evaluation. The live catalog confirms `current_role_of_user()` is not referenced by any current policy or dependent database function; it only returns the role belonging to `auth.uid()`. The branch migration therefore revokes its default PUBLIC/anon execution and explicitly retains execution for authenticated and service_role. The PostgreSQL integration test must verify anonymous denial and signed-in access before release.

Supabase guidance: https://supabase.com/docs/guides/database/database-linter?lint=0028_anon_security_definer_function_executable

## RLS-enabled tables with no policies

The Security Issues report currently flags 25 RLS-enabled tables with no policies. A catalog query confirms examples including:

- Financial/support data: `customer_refunds`, `complaints`, `complaint_messages`, `complaint_photos`, `complaint_events`, `moderation_log`.
- Identity data: `user_identity`, `verification_documents`.
- Review data: `product_reviews`, `review_photos`, `review_replies`, `review_reports`, `review_votes`, and corresponding service/shop review tables.
- Other tables: `businesses`, `banners`, `shopping_cart_items`, `provider_days_off`, `promotion_events`.

RLS enabled with no policy is fail-closed for anon/authenticated row access, even when table grants exist. The service_role bypasses RLS and can still access these tables. This is not automatically a vulnerability, but it can mean a feature is unavailable to direct Supabase clients.

### Direct table grants on no-policy tables — hardened in branch

The read-only production privilege audit found that all 25 no-policy tables still had broad direct table grants to anon and authenticated, including SELECT, INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER, and REFERENCES. RLS does not filter TRUNCATE, and broad grants create unnecessary latent capability even where row policies currently fail closed.

The branch now adds `migrations/20261221190000_revoke_unpolicyed_table_api_grants.sql`, which revokes all table privileges from PUBLIC, anon, and authenticated on exactly those 25 tables while preserving service_role privileges.

The branch's `server.js` bootstrap was also inspected: all application data queries use the server-only service-role client, while the anon client is used only for Supabase Auth password sign-in and refresh. The service-role key is not sent to the browser. This supports keeping these no-policy tables server-managed; it does not authorize adding direct-client access. This is deliberately least-privilege: server routes continue to use the trusted service role; client-facing direct access must receive a separately reviewed, narrow grant and RLS policy if a future feature needs it.

The PostgreSQL integration fixture models the broad grants and tests that anon/authenticated lose SELECT and TRUNCATE while service_role retains SELECT on every listed table. This migration is branch-only and has not been applied to production. Before launch, classify every table as one of:

1. Server-only: keep RLS enabled, no client policies, and access only through trusted server code using the service role.
2. Public-read: add a narrowly scoped SELECT policy only for fields/data safe for public exposure.
3. Owner/customer access: add explicit ownership predicates and appropriate SELECT/INSERT/UPDATE policies; UPDATE must include both USING and WITH CHECK.
4. Admin-only: use a secure server-side admin route or a carefully tested admin policy; never rely on UI hiding.

Do not add broad `TO authenticated USING (true)` policies. Do not expose refund, complaint, identity, verification, wallet, or moderation data just to clear an advisor warning.

Supabase guidance: https://supabase.com/docs/guides/database/database-linter?lint=0008_rls_enabled_no_policy

## Auth password protection

The project reports leaked-password protection disabled. This is an Auth configuration item, not a SQL migration. Enable it in the Supabase Auth password/security settings after reviewing the user impact and any supported-plan requirements, then verify the advisor finding clears. It has not been changed in this review.

Guide: https://supabase.com/docs/guides/auth/password-security#password-strength-and-leaked-password-protection

## Release gates

- [ ] Apply the reviewed branch migration set only after migration tracking is resolved, backup is restore-tested, and a production release is separately approved.
- [ ] Confirm the six trigger-only functions are no longer directly executable after migration while their triggers still work.
- [ ] Confirm the three RLS helpers continue to evaluate correctly for anon and authenticated requests.
- [ ] Confirm the 25 no-policy tables have direct anon/authenticated grants revoked and service_role access preserved.
- [ ] For any future direct-client feature, add a separately reviewed narrow grant and RLS policy with ownership tests.
- [ ] Enable and verify leaked-password protection.
- [ ] Re-run Supabase security issues and record remaining accepted findings with rationale.
- [ ] Keep customer/seller payouts disabled until the separate Paystack release gate is approved.

A clean advisor report is not the goal by itself. Correct access control and verified financial behavior are the goal.
