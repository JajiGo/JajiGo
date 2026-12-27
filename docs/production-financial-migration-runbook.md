> **SUPERSEDED RELEASE SEQUENCE — DO NOT EXECUTE THE 14-FILE LIST BELOW.**  
> This runbook predates the current 26-file integration candidate. Its numbered 14-file SQL sequence and deployment steps are historical context only, not an executable plan. The current candidate inventory is in [migration-history-version-map.md](migration-history-version-map.md), but that map is also planning-only. Before any production change, reconcile all 19 historical migrations, establish one reviewed 26-file order, restore a verified production backup into an isolated database, and rehearse that exact sequence there. No production migration, ledger edit, deployment, merge, or payout activation is authorized by this document.

# Production financial migration and release runbook

## Migration history reference

See [migration history and proposed version map](migration-history-version-map.md) for the exact 19-version production ledger and unique proposed identifiers for the 26-file integration candidate. This is a planning manifest only; it does not authorize a production migration.

## Current verified position

- The connected production Supabase migration history currently ends at `20261209172535 shop_review_photos`.
- The financial and multi-business SQL files below are present in the repository's custom `migrations/` directory but are not recorded as applied in production.
- The repository currently has no `supabase/config.toml`, no `supabase/migrations/` directory, and no package script that applies these SQL files. Do not assume `supabase db push` will discover this custom directory.
- Several files share the same eight-digit date prefix (for example, three `20261215` files and four `20261216` files), while production migration history uses unique 14-digit versions. Directly treating these filenames as Supabase migration versions would create duplicate version identifiers. A release owner must first establish a unique version mapping and a supported tracking workflow; do not hand-edit Supabase's migration ledger casually.
- The repository also does not contain the 19 historical migration files already recorded in the remote migration ledger. Do not create a partial local migration directory and run `supabase db push` as if it were a complete project history. Reconstruct or formally baseline the existing history first, or use a reviewed incremental process that preserves the remote ledger.
- The branch's Node/PostgreSQL CI is a test environment, not a production migration rehearsal against a restored production backup.
- Production remains unchanged. This document is a release plan only.

## Hard safety gates

1. Keep customer and seller withdrawals disabled until the verified Paystack transfer lifecycle is separately approved.
2. Do not use an admin click or a missing local reference as proof that a bank transfer succeeded.
3. Do not retry or refund the historical paid withdrawal whose provider evidence is missing. Preserve its paid status and mark its transfer evidence unknown when the state-machine migration is applied.
4. Do not manually edit wallet balances or ledger rows to make reconciliation reports pass.
5. Do not deploy the new API before the required database functions and columns exist. The new API calls the business-specific seller withdrawal RPC and reads transfer-state columns.
6. Take a fresh production backup, verify its archive, and rehearse restoration before any production migration. A backup that has not been restore-tested is not a release gate passed.

## Exact SQL application order

Apply each file once, in this order, with statement-error stopping enabled. The 14th file hardens direct table grants on the no-policy tables. The files are transactional where their SQL explicitly uses `begin` / `commit`.

1. `migrations/20261215_enable_multiple_businesses_per_owner.sql`
2. `migrations/20261215_fix_payment_settlement_lock_order.sql`
3. `migrations/20261215_restrict_trigger_function_execution.sql`
4. `migrations/20261216_atomic_shopping_checkout.sql`
5. `migrations/20261216_atomic_shopping_checkout_credit.sql`
6. `migrations/20261216_cancel_shopping_order_atomic.sql`
7. `migrations/20261216_guard_paid_order_refund_reversal.sql`
8. `migrations/20261216_harden_admin_withdrawal_decisions.sql`
9. `migrations/20261217_paystack_withdrawal_state_machine.sql`
10. `migrations/20261217_verified_withdrawal_bank_details.sql`
11. `migrations/20261218_pending_wallet_reconciliation_report.sql`
12. `migrations/20261218_refund_underpaid_payments.sql`
13. `migrations/20261220_available_wallet_reconciliation_report.sql`
14. `migrations/20261221190000_revoke_unpolicyed_table_api_grants.sql`

The first migration deliberately removes the old ambiguous seller-withdrawal RPC's service-role permission and revokes the customer withdrawal-request RPC's service-role permission. The old server must not be able to reserve funds while the admin-paid path is being removed. This intentionally pauses new withdrawals until a future, separately approved payout release. Do not restore those permissions as part of this migration batch.

The refund migrations expand the production `customer_refunds_kind_check` constraint before their replacement settlement functions can write the new refund reasons. Keep that order intact.

## Deployment sequence

1. Complete backup and restore rehearsal.
2. Capture a read-only pre-migration snapshot: wallet balances, classified ledger totals, pending commissions, refund records, withdrawal rows, and current migration history.
3. Apply the 14 SQL files in the exact order above through one controlled migration process. Because this repository uses a custom `migrations/` path and has no Supabase CLI migration configuration, first choose and document the approved application/tracking method. Do not improvise a partial `db push`.
4. Verify the post-migration checks below while the old API remains in place. The legacy withdrawal RPC revocations make old withdrawal-request calls fail closed; the new server must still be deployed with payouts disabled.
5. Deploy the matching branch API only after the schema checks pass. Keep `payoutsEnabled` false (the current server bootstrap does not enable it).
6. Run read-only smoke checks for login, customer/shop wallets, business selection, checkout, order cancellation, refunds, and admin reconciliation.
7. Keep transfers disabled. Test-mode Paystack lifecycle verification and a separately approved release are required before any live transfer capability is enabled.

## Post-migration verification checklist

- [ ] `request_withdrawal(uuid,bigint,text,text,text,text)` is not executable by service_role.
- [ ] Legacy `request_seller_withdrawal(uuid,bigint,text,text,text)` is not executable by service_role.
- [ ] New `request_seller_withdrawal_for_business(uuid,uuid,bigint,text,text,text,text)` exists and is service-role-only.
- [ ] `decide_withdrawal` rejects manual `paid` transitions and still supports an atomic, auditable rejection/refund.
- [ ] Transfer-state columns and `paystack_withdrawal_events` exist; event table access is not exposed to API roles.
- [ ] The historical paid withdrawal remains `paid`, is tagged `unknown`, and has no wallet movement caused by metadata migration.
- [ ] New seller withdrawal requests require an explicit business ID and verified bank code.
- [ ] Refund reasons `unsupported_payment_scope` and `payment_amount_mismatch` pass the refund table constraint; idempotency indexes remain intact.
- [ ] Pending and available wallet reconciliation show zero unexplained variance and zero unclassified ledger rows.
- [ ] Cancellation reverses pending earnings only in the current business owner's wallet; former-owner wallets remain unchanged.
- [ ] Earnings release and checkout-credit locking are scoped to the current owner/business pair.
- [ ] Trigger-only functions are not directly executable by API roles.
- [ ] The 25 RLS-enabled/no-policy tables deny direct anon/authenticated table privileges, including TRUNCATE, while retaining service_role access.
- [ ] Security advisor findings and leaked-password protection are reviewed before public launch.

## Rollback and recovery

Do not reverse this batch by blindly running inverse SQL. It replaces financial functions, changes privileges, drops the one-business uniqueness constraints, and adds state columns and event tables. If a migration fails, stop at the failed file, preserve the error output, inspect the transaction state, and reconcile which earlier files committed. If recovery requires restoring data, use the verified backup and an approved restore plan. Never reset wallet balances or withdrawal statuses manually.

A clean CI run or a clean point-in-time reconciliation is necessary evidence, not proof that production release is safe.
