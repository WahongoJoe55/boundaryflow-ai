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