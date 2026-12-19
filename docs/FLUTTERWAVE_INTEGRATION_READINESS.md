# Flutterwave Integration Readiness

**Status:** preparation only — merchant application is under Flutterwave review. No live checkout, provider credentials, webhook endpoint, or subscription activation is implemented by this document.

## Current BoundaryFlow billing foundation

- Billing records are server-owned in Supabase.
- Subscription and payment provider constraints currently allow `mpesa`, `paypal`, and `manual`; Flutterwave is not yet an allowed provider.
- Webhook event records currently allow `mpesa` and `paypal`.
- `get-entitlement` reads server-authoritative subscription state.
- Analysis usage is reserved and finalized server-side against plan entitlements.
- The 30-day trial is provisioned for newly created Auth users; existing staging accounts are unchanged.

## Intended first Flutterwave scope

- Accept one-time card payments for a monthly subscription.
- Support Kenya and approved international customer countries/currencies only after Flutterwave confirms merchant eligibility, settlement currencies, fees, and international card activation.
- Treat recurring billing as a separate capability gate. Do not promise automatic renewals until Flutterwave confirms that the Kenyan merchant account is eligible for the required tokenized/recurring flow and the merchant has explicitly enabled it.
- Keep M-PESA as a separate payment rail pending Safaricom's response.

## Required server-side flow

1. Authenticated customer selects an available plan.
2. Edge Function loads the plan and price from the server-owned catalogue; it never trusts a browser-supplied amount, currency, plan entitlement, or user ID.
3. Server creates an immutable internal checkout reference and a pending payment record.
4. Server initiates Flutterwave checkout using secrets held only in Supabase Edge Function secrets.
5. Browser return page displays a pending/processing state; it does not activate access.
6. Flutterwave webhook is authenticated according to the current official Flutterwave specification and persisted idempotently.
7. Backend independently verifies the transaction with Flutterwave's transaction-verification API and checks reference, merchant/account, amount, currency, and successful status against the pending payment.
8. Only a verified, matching, non-duplicate payment can mark the payment paid and activate/extend the subscription.
9. Refunds, reversals, failed renewals, cancellation, and out-of-order events must not accidentally reactivate access.

## Planned implementation units (after merchant approval)

1. Confirm legal/operator eligibility, international card activation, settlement currency/account, supported customer countries, fee schedule, recurring/tokenization eligibility, refund/chargeback handling, and production onboarding requirements with the assigned Flutterwave representative.
2. Add a reviewed migration extending provider constraints to Flutterwave for subscriptions, payments, and webhook events; preserve all existing M-PESA/manual data and constraints.
3. Add authenticated checkout-creation Edge Function with server-side plan/price lookup and safe idempotency.
4. Add public webhook receiver with provider authentication, replay protection, event persistence, and independent transaction verification.
5. Add subscription activation/renewal state transitions in a transaction-safe, idempotent server routine.
6. Add customer billing UI for checkout pending/success/failure, current plan, renewal/expiry, and payment history. Browser state remains display-only.
7. Add contract and integration tests for forged webhook, invalid signature/hash, duplicate event, duplicate transaction, amount/currency/reference mismatch, wrong merchant, delayed callback, failed payment, refund, reversal, and replay.
8. Test in Flutterwave sandbox with test credentials, then request explicit approval before any live credentials, live checkout, or production deployment.

## Non-negotiable security rules

- Never put Flutterwave secret keys, webhook secrets, or service-role credentials in HTML, browser storage, GitHub source, logs, or chat.
- Never activate paid access from a redirect, screenshot, client-supplied transaction ID, or unverified callback.
- Do not log card numbers, CVV, PINs, customer credentials, or full payment payloads.
- Do not store raw card details; use Flutterwave-hosted checkout/tokenization only where officially supported.
- Enforce unique provider event and transaction references; retries must be idempotent.
- Do not alter the existing staging test user's plan or trial.
- Do not enable public signup or deploy to production as part of this preparation.

## Current blockers

- Flutterwave merchant application and assigned representative's review are pending.
- International card acceptance and eligible settlement details are not yet confirmed for this Kenyan unregistered SaaS operator.
- Recurring subscription/tokenization eligibility is not yet confirmed.
- Safaricom M-PESA Business/Daraja eligibility clarification is pending.
- Final Terms, Privacy Notice, cancellation/refund terms, and operator details remain pre-launch requirements.

**Release gate:** begin provider-specific implementation only after the merchant's eligibility, accepted payment methods, settlement configuration, and integration requirements are confirmed in writing.

## Subscription lifecycle design (provider-neutral; not yet implemented)

This lifecycle applies regardless of whether an eligible payment arrives through Flutterwave card checkout or M-PESA. Provider callbacks are evidence only; subscription state changes are performed by a server-side, idempotent transition routine after independent verification.

### States and access policy

| State | New AI analyses | Saved work | Meaning |
|---|---|---|---|
| `incomplete` | No | Yes | Checkout started, payment not verified |
| `trialing` | Yes, before period end | Yes | Signup trial is active |
| `active` | Yes, before period end | Yes | Paid period is active and verified |
| `past_due` | No initially | Yes | Renewal/payment failed; retry or customer action required |
| `cancelled` | No after effective end | Yes | Cancellation has taken effect |
| `expired` | No | Yes | Trial or paid period ended |
| `unpaid` | No | Yes | Payment remains unresolved after retry policy |

**Initial grace-period policy:** no extra analysis grace period after a failed renewal. A future grace period must be explicitly approved and enforced by the database quota function, not just by the UI. This avoids accidental unpaid AI usage. Payment recovery should be prompt and clear while saved work remains accessible.

### Allowed lifecycle transitions

- New signup -> `trialing` for the database-granted 30-day trial.
- Trialing -> active only after a verified paid transaction and an atomic replacement/closure of the trial entitlement.
- Checkout -> `incomplete`; never grant access while the payment is pending.
- Incomplete -> active only after verified payment; otherwise remain incomplete until a bounded expiry/reconciliation process marks it expired.
- Active -> active on a verified renewal, extending the billing period exactly once.
- Active -> past_due after a renewal failure, with no new-analysis access under the initial policy.
- Past_due -> active only after a verified successful recovery payment.
- Active with `cancel_at_period_end=true` retains access until the already-paid period end, then becomes cancelled/expired; cancellation must not shorten a paid period.
- Refund or reversal -> revoke/adjust access only through a verified, idempotent server-side event policy. Never let an old success callback reactivate a refunded or reversed subscription.
- Expired/cancelled -> active only through a new verified payment or a separately authorized administrative action; never from browser state.

### Atomicity and idempotency requirements

1. Lock the user's billing lifecycle using a per-user transaction/advisory lock before transitions.
2. Enforce at most one current entitlement-bearing subscription per user.
3. When converting a trial to paid, close the trial and create/activate the paid subscription in one database transaction; do not leave two overlapping active/trialing rows.
4. Bind each transition to a unique internal payment and provider transaction reference.
5. Replayed or out-of-order provider events must not extend a period twice or reverse a newer state.
6. Validate plan key/version/currency/amount against the server-owned catalogue and pending payment.
7. Use UTC timestamps and server time for all period boundaries.
8. Keep an auditable event trail for state changes without storing card data or provider secrets.

### Customer-facing behaviour

- Trial: show remaining days and the renewal/payment action only when merchant approval and checkout are available.
- Checkout pending: explain that payment is processing; keep paid features locked until verification.
- Active: show plan, amount/currency, next renewal date or paid-through date, and payment history.
- Past due: show payment issue and retry instructions; preserve saved projects/history.
- Cancel scheduled: show the effective end date and confirm access remains until then.
- Expired/unpaid/cancelled: preserve login and saved-work access; clearly explain that new AI analysis requires a successful payment.
- Payment failed/refunded/reversed: show a factual status from the server; never infer success from a redirect.

### Implementation gates

Before coding provider-specific transitions, confirm merchant account approval, available currencies and settlement route, supported countries, recurring/tokenization eligibility, webhook verification contract, and refund/reversal semantics in writing. Then implement the transition RPC and test its state matrix against duplicate, delayed, forged, mismatched, refunded and out-of-order events in staging. No production migration or live payment activation is included in this preparation.
