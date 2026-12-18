# JajiGo pending-wallet reconciliation runbook

## Scope

The admin report is available at **GET /api/admin/wallet-reconciliation** and from the Admin → Commission owed page.

It is read-only. It compares each business wallet's `pending_kobo` with the sum of commission records that should still be pending:

- `mode = jajigo_collects`
- `settled = false`
- `voided = false`

It reports business wallets only. It does **not** reconcile customer wallet balances, business `available_kobo`, provider-collected commissions, or Paystack bank-transfer settlement. Those require their own ledger/provider evidence.

## Interpreting a discrepancy

`variance_kobo = actual_pending_kobo - expected_pending_kobo`.

- Positive variance: the wallet holds more pending funds than the unsettled commission ledger supports.
- Negative variance: the wallet holds less pending funds than the unsettled commission ledger supports.
- `missing_business_wallet`: unsettled earnings exist but the business has no matching wallet row for its current owner.
- `wallet_owner_mismatch`: pending funds remain in a wallet whose owner no longer matches the business owner.

Amounts are integer kobo. Convert to naira only for display.

## Safe response

1. Do not manually edit `wallet_accounts` to make the report green.
2. Inspect the business's non-voided `commission_records`, associated orders/payments, and `wallet_transactions`.
3. Check cancellation/refund reversals and withdrawal state-machine events before deciding what happened.
4. Record the evidence and an admin audit note before any separately approved repair.
5. Re-run the report after a reviewed repair and confirm the discrepancy is gone.

The report never moves money, creates wallets, inserts ledger rows, or changes commission state. A clean report is evidence only for pending business earnings; it is not proof that available balances or customer refunds reconcile.