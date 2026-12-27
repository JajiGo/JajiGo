# JajiGo Paystack payout implementation checklist

This is the release gate for automated bank withdrawals. A successful HTTP response from Paystack is not, by itself, proof that a beneficiary has been credited.

## Current state

- Admin manual "paid" action is disabled in both the API and admin UI.
- Withdrawal requests reserve wallet funds when created.
- The PR branch now loads the Nigerian NUBAN bank list from Paystack, resolves account numbers before submission, and re-resolves them server-side before storing the verified account name and bank code for customer and seller withdrawals.
- The branch also contains an additive transfer-state migration, service-role-only preparation/settlement RPCs, and a transfer webhook handler that verifies each event against Paystack's transfer-verification endpoint before calling the database.
- The database state machine checks the exact reference, amount, NGN currency, recipient code, account number, and bank code; it deduplicates raw webhook bodies and releases reserved funds once on verified failure or reversal.
- Transfer-state updates are monotonic: delayed `pending`/`otp` notifications cannot roll back an `otp`/`received` state, and webhook deliveries cannot clear an `unknown` freeze; an administrator must perform an explicit verified reconciliation.
- A definitive Paystack 4xx initiation rejection is followed by a transfer-verification lookup; only if Paystack confirms no transfer exists does a service-role RPC release the reservation once. Network/5xx errors and duplicate-reference ambiguity remain frozen for reconciliation.
- The PR branch contains admin routes for recipient creation, transfer initiation, OTP finalization, and manual reconciliation. New transfer initiation and OTP finalization remain default-off because the server bootstrap does not pass `payoutsEnabled: true`. Manual reconciliation is deliberately available to authenticated admins whenever the Paystack secret is configured: it verifies an already-persisted reference and may update the local state or release a reservation only from a verified provider result. It never initiates a transfer. Scheduled reconciliation is still not connected.
- The payout and seller-bank migrations have not been applied to the connected Supabase project. The seller withdrawal API requires the new seven-argument RPC; deploy the migrations before deploying that API code. The webhook handler will fail closed if its RPC is unavailable; no payout can be initiated by the current admin UI.
- When the transfer-state migration is eventually applied, any historical withdrawal already marked `paid` without a stored Paystack transfer reference is preserved as `paid` but tagged `transfer_status = unknown` with an evidence-review reason. This is metadata-only: it does not move wallet funds, initiate a transfer, or claim that the old bank payment failed.
- `payoutsEnabled` defaults to `false` in the payments module and is not enabled by the current server bootstrap: both customer and seller withdrawal-request APIs return HTTP 503 before reserving wallet funds, and the UI hides withdrawal request buttons. Existing withdrawal rows are not changed.
- Older withdrawal rows may have `bank_code = NULL`; the transfer-preparation RPC deliberately refuses those rows. Re-collect and verify bank details before any transfer is attempted; do not infer a bank code from the bank name.
- Do not deploy or apply the migrations until the remaining lifecycle, provider eligibility, test-mode flow, and reconciliation are reviewed.

## Historical paid withdrawals without a stored reference

A legacy row with `status = paid` and `transfer_status = unknown` is an evidence gap, not an instruction to refund or resend money.

1. Locate the original transfer in the Paystack dashboard using the withdrawal date, amount, and beneficiary details.
2. If an exact Paystack reference is found, an authenticated admin can submit it to **POST /api/admin/withdrawals/:id/reconcile-transfer** as `{"reference":"..." }`.
3. The server fetches the transfer directly from Paystack and requires a successful result with the exact reference, kobo amount, NGN currency, account number, and bank code before the service-role RPC attaches the evidence.
4. This reconciliation preserves the historical `paid` status and does not move wallet funds or initiate a transfer.
5. If no exact matching transfer can be proven, leave the row `unknown` and escalate for manual financial investigation. Never retry or refund it based only on missing local evidence.

## Required provider setup

Before enabling transfers, confirm:

1. JajiGo's Paystack business profile is eligible for Transfers. Paystack documents eligibility restrictions for starter businesses.
2. Transfers are enabled for the correct live integration and its balance can cover the transfer amount plus fees.
3. Bank list and account-resolution endpoints return the selected Nigerian bank and beneficiary's registered account name.
4. An HTTPS webhook endpoint is configured for the same environment. Test and live webhook settings are separate.
5. Store two distinct server-only Render secrets: `PAYSTACK_SECRET_KEY` for Paystack API requests and legacy `X-Paystack-Signature` verification, and `PAYSTACK_WEBHOOK_SECRET` for the current timestamped `Paystack-Signature` header (`whsec_`). Never put either secret in browser code or Git. The timestamped header must be verified with the dedicated webhook signing secret, not the API secret key. Retain legacy signature verification only while Paystack still sends it.

## Required withdrawal lifecycle

1. **Request** — reserve wallet funds in one database transaction. Store bank code, bank name, account number, account name, and a masked display value. Never accept a client-supplied Paystack recipient code.
2. **Validate beneficiary** — the server calls Paystack account resolution using bank code and account number. Require the resolved account name to match the beneficiary confirmation step. Do not create a transfer recipient from unverified details.
3. **Create or reuse recipient** — the server creates a NUBAN transfer recipient and persists the returned recipient code. Retries reuse the stored code; never silently create a different beneficiary.
4. **Prepare transfer** — an admin-only, audited action atomically claims the pending withdrawal and creates one unique reference (16–50 characters; lowercase letters, digits, hyphen, underscore). Persist it before the network call.
5. **Initiate** — send NGN amount in kobo, source balance, saved recipient code, and persisted reference. If the network times out, query the same reference and retry only with that same reference. Never generate a new reference for an uncertain attempt.
6. **OTP** — if Paystack returns otp, keep the withdrawal awaiting approval. An authorized admin submits the OTP to Paystack's finalize endpoint. Never store OTP values or log them.
7. **Verify** — process signed transfer.success, transfer.failed, and transfer.reversed webhooks idempotently. For a success event, verify the transfer with Paystack before updating the database.
8. **Settle** — mark a withdrawal paid only if the verified provider object has status success and exactly matches the stored reference, amount in kobo, NGN currency, recipient code, bank code, and account number. A 200 response from initiate/finalize is not proof of final payment.
9. **Failure or reversal** — release reserved wallet funds only after a verified conclusive failure/reversal and an atomic one-time database transition. Pending, otp, received, or unknown states must never release funds or permit a new reference.
10. **Reconcile** — scheduled/admin reconciliation checks non-conclusive transfers and compares Paystack's final state with JajiGo's transfer ledger. Never infer payment from a local admin note.

## Status handling

| Paystack status | Conclusive | JajiGo action |
|---|---:|---|
| pending | No | Keep funds reserved; await webhook/reconciliation |
| otp | No | Await authorized OTP finalization |
| received | No | Keep reserved; await provider decision |
| success | Yes | Verify exact reference, amount, currency, and beneficiary, then mark paid |
| failed | Yes | Verify, then atomically release reserved funds once |
| reversed | Yes | Verify, then atomically release reserved funds once |
| abandoned | Yes | Verify, then atomically release reserved funds once |
| blocked | Yes | Verify, then atomically release reserved funds once |
| rejected | Yes | Verify, then atomically release reserved funds once |
| Unknown | No | Freeze for manual reconciliation; no retry with a new reference |

## Security and operational gates

- `PAYSTACK_SECRET_KEY` (`sk_`) and `PAYSTACK_WEBHOOK_SECRET` (`whsec_`) are separate server-only Render secrets. The current timestamped `Paystack-Signature` is verified only with `PAYSTACK_WEBHOOK_SECRET`; legacy `X-Paystack-Signature` is verified with `PAYSTACK_SECRET_KEY`. During signing-secret rotation, temporarily set `PAYSTACK_WEBHOOK_SECRET_PREVIOUS` to the old `whsec_` value; both active and previous keys are checked against all `v1` signatures, then remove the previous value after Paystack's overlap window ends.
- Webhook signatures are checked against exact raw request bytes with constant-time comparison. The current timestamped Paystack-Signature format is supported with a five-minute clock-skew window, alongside legacy x-paystack-signature compatibility.
- The current branch deduplicates webhook deliveries by SHA-256 of the exact raw request body; the database also locks the withdrawal row before applying a state transition.
- Only service-role database functions mutate transfer state. Admin identity and every state transition are written to the financial audit log.
- No account number, OTP, secret, or full webhook payload containing bank details is written to application logs.
- Test mode is exercised end-to-end before live mode. Live transfer enablement requires a separately approved release.
