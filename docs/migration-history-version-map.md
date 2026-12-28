# JajiGo production migration history and candidate map

## Purpose and safety

This is a planning manifest only. It is **not** a Supabase CLI migration directory and does not authorize applying SQL, editing the remote migration ledger, or deploying the candidate.

The connected production project is PostgreSQL 17.11 in `eu-west-1`. Its migration ledger currently contains the following 19 applied versions (read-only snapshot):

| Version | Applied migration |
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

**The original SQL source files for those 19 applied versions are not present in the current repository migration tree.** Do not invent replacement SQL, fabricate local historical migrations, mark missing versions as applied, or reset/edit `supabase_migrations.schema_migrations`.

## Candidate branch migration inventory

The current integration candidate contains 26 SQL files. The corrective settlement migration is deliberately mapped last so it runs after every candidate migration that could alter settlement behavior. The proposed 14-digit versions below are unique and ordered after the production ledger. They are planning identifiers only; they have not been installed in Supabase's migration ledger.

| Proposed version | Current source file |
|---|---|
| 20261215100000 | `migrations/20261215_enable_multiple_businesses_per_owner.sql` |
| 20261215110000 | `migrations/20261215_fix_payment_settlement_lock_order.sql` |
| 20261215120000 | `migrations/20261215_restrict_trigger_function_execution.sql` |
| 20261216100000 | `migrations/20261216_atomic_shopping_checkout.sql` |
| 20261216110000 | `migrations/20261216_atomic_shopping_checkout_credit.sql` |
| 20261216120000 | `migrations/20261216_cancel_shopping_order_atomic.sql` |
| 20261216130000 | `migrations/20261216_guard_paid_order_refund_reversal.sql` |
| 20261216140000 | `migrations/20261216_harden_admin_withdrawal_decisions.sql` |
| 20261217100000 | `migrations/20261217_paystack_withdrawal_state_machine.sql` |
| 20261217110000 | `migrations/20261217_verified_withdrawal_bank_details.sql` |
| 20261218100000 | `migrations/20261218_pending_wallet_reconciliation_report.sql` |
| 20261218110000 | `migrations/20261218_refund_underpaid_payments.sql` |
| 20261220100000 | `migrations/20261220_available_wallet_reconciliation_report.sql` |
| 20261221190000 | `migrations/20261221190000_revoke_unpolicyed_table_api_grants.sql` |
| 20261222100000 | `migrations/20261222_classify_paystack_withdrawal_returns.sql` |
| 20261223060000 | `migrations/20261223060000_service_booking_overlap_guard.sql` |
| 20261223120000 | `migrations/20261223120000_morning_rush_checkout_cap.sql` |
| 20261223140000 | `migrations/20261223140000_atomic_provider_schedule.sql` |
| 20261223160000 | `migrations/20261223160000_harden_paystack_withdrawal_events.sql` |
| 20261223190000 | `migrations/20261223190000_atomic_provider_commission_clear.sql` |
| 20261223210000 | `migrations/20261223210000_harden_financial_audit_log_privileges.sql` |
| 20261224200000 | `migrations/20261224200000_revoke_public_schema_api_table_grants.sql` |
| 20261225100000 | `migrations/20261225_correct_credit_payment_audit_amounts.sql` |
| 20261225110000 | `migrations/20261225110000_restrict_rls_helper_public_execution.sql` |
| 20261225120000 | `migrations/20261225120000_move_rls_helpers_to_private_schema.sql` |
| 20261226100000 | `migrations/20261226100000_fix_settlement_after_underpayment_migration.sql` |

## Required work before any production migration

1. Recover the 19 historical SQL files from a trusted source (original repository history, verified backup, or release artifact). If they cannot be recovered, stop and prepare a documented baseline strategy with a full schema diff against a restored production backup.
2. Review dependencies and ordering across all 26 candidate migrations. The table above is a proposed version map, not proof that every migration is independently safe or correctly ordered.
3. Create a standard `supabase/migrations/` layout only after the historical source and version mapping are reviewed. Preserve the live ledger exactly; never fake an applied version.
4. Restore a production backup into an isolated database and rehearse the full ordered migration sequence there. Verify schema objects, RLS behavior, function ACLs, wallet/refund reconciliation, and Paystack state transitions.
5. Verify the `private` schema is not included in Supabase Data API exposed schemas. The migration itself cannot configure that project-level API setting.
6. Keep automated withdrawals and payouts disabled. No live transfers or payout execution during validation.

## Current verification boundary

- An earlier integration candidate head `97eaa05e25c32ae6759bda9cc6604e9e8392a520` passed both its push run [52149490885](https://github.com/JajiGo/JajiGo/actions/runs/52149490885) and pull-request run [52149496032](https://github.com/JajiGo/JajiGo/actions/runs/52149496032). The latest reviewed PR head `6808eb8e02a985edcc7d5a5db2a1d6861cac26a9` also passed both its push run [52384316843](https://github.com/JajiGo/JajiGo/actions/runs/52384316843) and pull-request run [52384324807](https://github.com/JajiGo/JajiGo/actions/runs/52384324807). Both latest-head runs passed all 16 substantive checks, including dependency security checks, exact-order clean PostgreSQL 17 rehearsal of all 26 candidate migrations, syntax, Node tests, PostgreSQL integration, service-booking overlap/concurrency, checkout concurrency, withdrawal/business-wallet isolation, and payment settlement/duplicate-refund concurrency.
- Those CI runs validate isolated test databases, not the production migration ledger or a restored production backup.
- A read-only comparison of the candidate `apply_settlement()` replacement against the live production function confirmed that order status, commission calculation, provider pending-wallet credit, and commission-record insertion remain unchanged; the audit cash classification and payment-channel detail are the intended changes.
- No production migrations, merges, deployments, payout activation, or live Paystack transfers have been performed.
