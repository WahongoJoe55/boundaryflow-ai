# BoundaryFlow Subscription Lifecycle Transition Contract

**Status:** design and test specification only. No migration, RPC, Edge Function, pricing change, or deployment is included.

**Target:** staging-first implementation after payment-provider eligibility and settlement details are confirmed.

## 1. Purpose

Define one provider-neutral subscription state machine shared by Flutterwave card payments and Safaricom M-PESA. Provider-specific code authenticates and independently verifies provider evidence. A single server-side transition routine applies the resulting normalized payment event to the billing ledger.

The browser is never authoritative for payment, subscription, entitlement, amount, currency, user identity, or period dates.

## 2. Existing schema constraints to address in a future migration

The current billing foundation constrains:
- `billing_subscriptions.provider` and `billing_payments.provider` to `mpesa`, `paypal`, and `manual`.
- `billing_webhook_events.provider` to `mpesa` and `paypal`.
- Subscription statuses to `incomplete`, `trialing`, `active`, `past_due`, `cancelled`, `expired`, and `unpaid`.

The current foundation migration deliberately leaves all provider constraints unchanged. Do not add `flutterwave` to subscriptions, payments, webhook events, or transition-audit constraints until merchant eligibility and the provider verification contract are confirmed in writing. A later reviewed migration must update all related provider constraints together and preserve existing rows, indexes, RLS, grants, and uniqueness semantics. Do not drop/recreate billing tables or weaken browser-role restrictions.

Before implementation, inspect the live staging constraint definitions and all dependent functions again. Do not assume a local migration is identical to the deployed schema.

## 3. Normalized verified payment event

Provider adapters must convert provider-specific callbacks into a normalized internal event only after:
1. Authenticating the notification according to the provider's current official specification.
2. Independently verifying the transaction with the provider's server-side verification API where supported.
3. Matching the provider account/merchant, internal checkout reference, transaction reference, exact amount, currency, and successful status against the immutable pending payment.
4. Persisting the provider event ID and transaction reference with uniqueness protection.

Minimum normalized fields:
- provider
- provider_event_id
- provider_transaction_id
- checkout_reference
- internal_payment_id
- verified_status
- verified_amount_minor
- verified_currency
- verified_merchant/account identity
- provider_event_created_at (if supplied)
- verified_at (server timestamp)

Never accept user_id, plan entitlements, subscription status, price, currency, or billing period from the browser or an unverified callback. Resolve user, plan, price and expected period from the stored pending payment and server-owned plan catalogue.

## 4. Database transition routine contract

Proposed routine: `public.apply_verified_billing_payment(p_payment_id uuid, p_provider_event_id text, p_provider_transaction_id text)`.

This is a design signature, not executable SQL. The final implementation may adjust the signature after reviewing the live schema and provider event model.

Security and transaction requirements:
- Revoke execution from PUBLIC, anon, and authenticated; grant execution only to service_role.
- Call only after the provider adapter has authenticated and independently verified the payment.
- Load the pending payment and its immutable subscription/plan association from the database.
- Acquire a per-user transaction advisory lock, then lock the payment and affected subscription rows.
- Enforce unique provider event and transaction references.
- Compare verified provider facts with the stored pending payment and server-owned plan price.
- Use database/server UTC time for all state and period boundaries.
- Make the payment update, trial closure, subscription activation/extension, and audit record one transaction.
- Return a structured, non-secret outcome such as applied, already_applied, rejected_mismatch, or invalid_transition.
- Never accept arbitrary status, amount, currency, user ID, plan, or period boundaries as caller-controlled arguments.

Provider verification should happen before the database transaction; do not hold database locks while making outbound network requests.

## 5. State transitions and access

| Current state | Event and preconditions | Next state | New AI analyses |
|---|---|---|---|
| no subscription | New Auth user; one-time trial grant succeeds | trialing | Allowed until trial period end |
| trialing | Verified first paid payment; trial and paid plan resolved under user lock | active | Allowed during paid period |
| incomplete | Verified payment matches pending checkout | active | Allowed during paid period |
| incomplete | Checkout expires without verified payment | expired | Blocked |
| active | Verified renewal for the expected billing cycle | active | Allowed; period extends once |
| active | Renewal failure is confirmed by provider | past_due | Blocked under initial no-grace policy |
| past_due | Verified recovery payment | active | Allowed during paid period |
| active | Customer cancellation accepted for period end | active with cancel_at_period_end=true | Allowed until paid-through time |
| active with scheduled cancellation | Paid-through time reached | cancelled or expired, consistently with existing status semantics | Blocked |
| trialing | Trial period ends without verified payment | expired | Blocked |
| active | Verified refund/reversal | Reconcile/revoke according to the verified refund policy | Determined by remaining paid entitlement; never infer from callback alone |
| expired/cancelled/unpaid | New verified payment for a new checkout | active | Allowed during new paid period |

Initial policy: no analysis grace period after failed renewal. Saved work and login remain available in all non-entitled states. Any future grace period requires an explicit product decision and a matching database quota-enforcement change.

### Trial-to-paid atomic replacement

A verified first paid payment must, within one transaction:
1. Lock the user's billing lifecycle.
2. Re-read the current trial and pending payment.
3. Confirm the payment maps to the selected server-owned paid plan.
4. Close/expire the trial at the paid period start (or another explicitly defined non-overlapping boundary).
5. Activate the paid subscription with its verified period.
6. Mark the payment paid and record the transition.
7. Ensure no second entitlement-bearing subscription remains current.

The existing trial grant remains as an immutable record proving the user already received a trial. Do not delete it or grant another trial after cancellation, expiry, refund, or account re-registration.

## 6. Idempotency and ordering

- A repeated provider event ID returns already_applied and performs no second transition.
- A repeated provider transaction ID cannot pay a second internal checkout.
- A repeated checkout reference cannot create a second payment.
- Failed or expired attempts do not consume a billing cycle; a new checkout may retry the same subscription and cycle with a new checkout reference.
- Only one `created`/`pending` attempt may exist for a subscription cycle at a time, and only one payment may settle that cycle as `paid`.
- A new attempt must not create a new subscription or entitlement period.
- A late success for a previously failed/expired attempt must be independently verified and reconciled. If another attempt already settled the cycle, the late success must be quarantined for refund/manual reconciliation; it must not create a second entitlement or be silently discarded.
- A renewal event may extend the period only once for its unique payment/cycle.
- An older success event must not reactivate a subscription after a later verified refund/reversal or newer terminal state.
- An event for a different user, payment, merchant, plan, amount, or currency is rejected and audited.
- Event processing must tolerate duplicate, delayed, and out-of-order delivery.
- Provider event timestamps are evidence for ordering, not a replacement for server receipt/verification time or stored transition sequence.

## 7. Cancellation, failure, refund and reversal rules

- Cancellation is an authenticated customer request recorded server-side; it does not itself refund a payment.
- Scheduled cancellation preserves access through the paid-through timestamp and cannot shorten a paid period.
- A cancellation request is idempotent.
- Failed or abandoned checkout never grants paid access.
- A renewal failure moves the subscription to past_due only for the expected current renewal; stale failures cannot downgrade a newer paid period.
- Refund and reversal events must be independently verified and matched to the original transaction.
- Partial refunds require a separately approved policy before implementation; do not invent prorated access.
- A refund of an older charge must not automatically cancel a newer, separately paid period.
- Chargebacks/disputes require a documented risk policy and must not be conflated with ordinary cancellation.

## 8. Audit and data minimization

Record a durable transition/audit row with:
- user and subscription identifiers
- payment and provider event references
- previous and resulting status
- transition reason
- effective period boundaries
- server timestamp
- idempotency key / unique source event

Do not store card number, CVV, PIN, raw secrets, access tokens, or unnecessary full provider payloads. Store only the minimum redacted provider evidence needed for reconciliation and support.

**Approved retention approach:** preserve billing transition audit rows when an account is deleted, for accountability and reconciliation. The audit ledger's `user_id` and `subscription_id` references therefore use `ON DELETE SET NULL`, not cascading deletion or a restrictive foreign key. Deleting an auth account cascades through the operational billing records, while the audit row remains with its status, reason, provider references, period boundaries, idempotency key and timestamps; direct user/subscription identifiers are nulled. Payment and webhook references are also nullable and use `ON DELETE SET NULL`. The append-only trigger permits only nested foreign-key referential actions that change one or more of these identifiers from a value to `NULL` while leaving every other audit field unchanged; ordinary UPDATE and DELETE operations remain rejected. This is pseudonymization, not a guarantee of full anonymization: provider references and other retained fields must be minimized and reviewed for indirect identification. A formal retention period, access controls, and any legally required deletion exceptions must be approved before production launch; this migration does not authorize indefinite retention.

## 9. Test matrix required before staging migration

| ID | Scenario | Expected result |
|---|---|---|
| T01 | Verified first payment for a trialing user | Paid subscription activates; trial closes atomically |
| T02 | Two simultaneous first-payment events | One transition; one paid period |
| T03 | Duplicate provider event ID | Idempotent no-op |
| T04 | Same provider transaction on a second internal payment | Rejected; no second activation |
| T05 | Wrong checkout reference | Rejected; no entitlement |
| T06 | Wrong merchant/account | Rejected; no entitlement |
| T07 | Amount mismatch, including minor-unit rounding mismatch | Rejected; no entitlement |
| T08 | Currency mismatch | Rejected; no entitlement |
| T09 | Failed/pending provider status presented as success | Rejected; no entitlement |
| T10 | Invalid webhook authentication | No transition; event rejected/quarantined |
| T11 | Valid webhook but provider verification API reports failure | No transition |
| T12 | Checkout abandoned/expired | Payment expires; no paid entitlement |
| T12a | Failed/expired checkout retried for the same cycle | New attempt allowed; old attempt remains in history |
| T12b | Two active attempts for one cycle | Second active attempt rejected |
| T12c | Second paid attempt for one cycle | Rejected and routed to reconciliation; no duplicate entitlement |
| T12d | Delayed success arrives after a retry has settled | Quarantined for refund/manual reconciliation; no second entitlement |
| T13 | Verified renewal for current expected cycle | Period extends exactly once |
| T14 | Duplicate renewal callback | No second extension |
| T15 | Old renewal failure arrives after a newer successful renewal | New active period remains active |
| T16 | Current renewal failure | past_due; new analyses blocked; saved work retained |
| T17 | Verified recovery payment | past_due -> active |
| T18 | Cancellation request during paid period | Scheduled cancellation; access remains until period end |
| T19 | Duplicate cancellation request | Idempotent; same effective end date |
| T20 | Cancellation effective time reached | New analyses blocked; saved work retained |
| T21 | Trial expiry without payment | expired; no new analyses; saved work retained |
| T22 | Paid period expires | expired; no new analyses; saved work retained |
| T23 | Refund for the current paid transaction | Apply approved refund policy exactly once |
| T24 | Duplicate refund event | No duplicate revocation/refund processing |
| T25 | Refund for an older period after a newer period is paid | Newer valid period is not incorrectly revoked |
| T26 | Reversal/chargeback arrives after success | Reconcile once; stale success cannot reactivate |
| T27 | Old success arrives after refund/reversal | No reactivation |
| T28 | Event references another user's payment | Rejected; no cross-account state change |
| T29 | Browser role calls transition routine | Permission denied |
| T30 | Browser attempts to change amount/status/period directly | Permission denied |
| T31 | Service-role retry after transient failure | Safe idempotent recovery |
| T32 | Transaction fails between payment and subscription update | Entire transition rolls back |
| T33 | Concurrent trial expiry and paid activation | One consistent non-overlapping entitlement |
| T34 | Two concurrent subscriptions for one user | User lock and invariant prevent overlapping entitlement |
| T35 | Annual plan renewal and monthly quota window | Billing period and quota window remain independently correct |
| T36 | M-PESA payment verified without card provider fields | Same provider-neutral transition succeeds |
| T37 | Flutterwave payment verified without M-PESA-specific fields | Same provider-neutral transition succeeds |

Tests must include database-level concurrency tests, role/privilege tests, and Edge Function tests with mocked provider verification. Static regex checks alone are insufficient for transition correctness.

## 10. Acceptance gates

Do not write or apply the transition migration until:
- Flutterwave confirms Kenyan merchant eligibility, international card access, settlement route/currency, recurring capability and webhook/verification contract.
- Safaricom confirms the active merchant collection product and Daraja capabilities.
- Existing live staging schema, constraints, grants, RLS and quota functions are re-inspected.
- Refund, partial-refund, chargeback and cancellation policies are approved.
- The 37 scenarios above are mapped to executable tests; concurrency and rollback tests run against an isolated test database.
- Migration has a rollback/recovery plan and is reviewed before staging application.

No production migration, provider secret, live checkout, public signup, or change to the existing staging user's trial is authorized by this document.
