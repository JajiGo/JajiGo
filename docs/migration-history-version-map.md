# JajiGo migration history and proposed version map

## Purpose

This file records the connected production migration ledger and assigns unique 14-digit version identifiers to the branch migration files. It is a planning manifest only. It does not modify Supabase's migration ledger and does not authorize applying SQL.

## Production ledger — read-only snapshot

The connected production project currently reports these 19 applied migrations, in order:

| Version | Name |
|---|---|
| 20261110082720 | jajigo_initial_schema |
| 20261110131902 | adjust_stock_function |
| 20261111124112 | product_reviews_system |
| 20261112122608 | morning_rush_and_banners |
| 20261113111621 | paystack_settlement |
| 20261114155454 | customer_wallet_refunds_withdrawals |
| 20261115044758 | customer_refund_wallet |
| 20261115044825 | fix_refund_reason_cast |
| 20261115045437 | restore_settle_payment_and_remove_duplicate_refund_system |
| 20261118190130 | seller_withdrawal_request |
| 20261118195821 | services_quote_status |
| 20261118195832 | services_marketplace_phase1 |
| 20261121065254 | notification_links |
| 20261121191433 | id_verification_and_lock_direct_writes |
| 20261123081532 | user_id_numbers |
| 20261126062512 | jajigo_issued_ids |
| 20261126062538 | service_reviews_and_complaints |
| 20261209172528 | shop_reviews_trust_controls |
| 20261209172535 | shop_review_photos |

The SQL source files for these 19 historical versions are not present in the current repository tree. Do not invent replacement historical SQL, mark them applied without evidence, or reset the remote ledger.

## Proposed unique versions for the 24 branch migrations

The proposed versions preserve the branch's intended application order and are all later than the production ledger. They are identifiers for a future reviewed migration layout, not yet installed Supabase CLI migration files.

| Proposed version | Current source file |
|---|---|
| 20261215100000 | migrations/20261215_enable_multiple_businesses_per_owner.sql |
| 20261215110000 | migrations/20261215_fix_payment_settlement_lock_order.sql |
| 20261215120000 | migrations/20261215_restrict_trigger_function_execution.sql |
| 20261216100000 | migrations/20261216_atomic_shopping_checkout.sql |
| 20261216110000 | migrations/20261216_atomic_shopping_checkout_credit.sql |
| 20261216120000 | migrations/20261216_cancel_shopping_order_atomic.sql |
| 20261216130000 | migrations/20261216_guard_paid_order_refund_reversal.sql |
| 20261216140000 | migrations/20261216_harden_admin_withdrawal_decisions.sql |
| 20261217100000 | migrations/20261217_paystack_withdrawal_state_machine.sql |
| 20261217110000 | migrations/20261217_verified_withdrawal_bank_details.sql |
| 20261218100000 | migrations/20261218_pending_wallet_reconciliation_report.sql |
| 20261218110000 | migrations/20261218_refund_underpaid_payments.sql |
| 20261220100000 | migrations/20261220_available_wallet_reconciliation_report.sql |
| 20261221190000 | migrations/20261221190000_revoke_unpolicyed_table_api_grants.sql |
| 20261224143500 | migrations/20261224143500_atomic_shopping_payment_settings.sql |
| 20261224150000 | migrations/20261224150000_business_wallet_commission_summary.sql |
| 20261224153000 | migrations/20261224153000_service_business_earnings_summary.sql |
| 20261224160000 | migrations/20261224160000_atomic_service_commission_clear.sql |
| 20261224163000 | migrations/20261224163000_admin_commission_owed_summary.sql |
| 20261224170000 | migrations/20261224170000_customer_payment_summary.sql |
| 20261224200000 | migrations/20261224200000_revoke_public_schema_api_table_grants.sql |
| 20261225100000 | migrations/20261225_correct_credit_payment_audit_amounts.sql |
| 20261225110000 | migrations/20261225110000_restrict_rls_helper_public_execution.sql |
| 20261225120000 | migrations/20261225120000_move_rls_helpers_to_private_schema.sql |

## Required migration-tracking decision

Before production release, choose one of these controlled approaches:

1. Reconstruct and restore the 19 historical migration source files from a trusted backup/source repository, then move the branch migrations into a standard Supabase migration directory using the proposed unique versions and validate the full history against a restored database.
2. If historical source cannot be recovered, approve a documented baseline strategy with an explicit schema-diff review against a fresh production backup. The baseline must preserve the remote ledger and prove that each of the 24 branch migrations is applied exactly once. Do not manually edit `supabase_migrations.schema_migrations` without a reviewed, repeatable procedure.

A production restore rehearsal is mandatory before either approach is used against the live project.

## Release controls

- Do not run `supabase db push` against production from the current custom `migrations/` directory.
- Do not mark the 19 historical migrations as applied by fabricating local files.
- Do not rename or reorder migration files after they have been applied in any environment.
- Use statement-error stopping and capture exact migration output.
- Keep withdrawals disabled and payouts off throughout the schema release.
- After each migration, verify expected schema objects, function ACLs, RLS behavior, and financial reconciliation before continuing.
