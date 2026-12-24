-- Run with: supabase test db (against an isolated local Supabase database).
-- The test transaction rolls back all fixtures. No staging or production data is used.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = public, extensions;
SELECT plan(15);

-- Isolated account. The existing signup trigger may create a trial; the test
-- uses a separate incomplete subscription and payment for the paid snapshot.
INSERT INTO auth.users (
  id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) VALUES (
  'a1000000-0000-4000-8000-000000000001', 'authenticated', 'authenticated',
  'billing-lifecycle-test@example.invalid', '', now(),
  '{}'::jsonb, '{}'::jsonb, now(), now()
);

INSERT INTO public.plan_catalog (
  plan_key, version, display_name, currency, amount_minor,
  billing_interval, entitlements, is_active
) VALUES (
  'lifecycle_test', 1, 'Lifecycle test plan', 'USD', 100,
  'month', '{"analysis_limit_monthly": 10}'::jsonb, false
);

INSERT INTO public.billing_subscriptions (
  id, user_id, plan_key, plan_version, currency, provider, status,
  current_period_start, current_period_end
) VALUES (
  'a2000000-0000-4000-8000-000000000001',
  'a1000000-0000-4000-8000-000000000001',
  'lifecycle_test', 1, 'USD', 'manual', 'incomplete',
  now(), now() + interval '30 days'
);

INSERT INTO public.billing_payments (
  id, user_id, subscription_id, provider, checkout_reference,
  amount_minor, currency, status, plan_key, plan_version, billing_interval,
  billing_cycle_key, billing_period_start, billing_period_end
) VALUES (
  'a3000000-0000-4000-8000-000000000001',
  'a1000000-0000-4000-8000-000000000001',
  'a2000000-0000-4000-8000-000000000001',
  'manual', 'bf-lifecycle-test-checkout', 100, 'USD', 'pending',
  'lifecycle_test', 1, 'month', 'test-cycle-2026-12',
  now(), now() + interval '30 days'
);

SELECT is(
  (SELECT count(*)::integer FROM public.billing_payments
   WHERE id = 'a3000000-0000-4000-8000-000000000001'), 1,
  'complete checkout snapshot inserts successfully'
);

SELECT throws_ok(
  $$INSERT INTO public.billing_payments (
      user_id, subscription_id, provider, checkout_reference, amount_minor,
      currency, status, plan_key, plan_version, billing_interval,
      billing_cycle_key, billing_period_start
    ) VALUES (
      'a1000000-0000-4000-8000-000000000001',
      'a2000000-0000-4000-8000-000000000001',
      'manual', 'bf-lifecycle-incomplete-snapshot', 100, 'USD', 'pending',
      'lifecycle_test', 1, 'month', 'incomplete-cycle', now()
    )$$,
  '23514', NULL,
  'incomplete populated checkout snapshot is rejected'
);

SELECT throws_ok(
  $$INSERT INTO public.billing_payments (
      user_id, subscription_id, provider, checkout_reference, amount_minor,
      currency, status, plan_key, plan_version, billing_interval,
      billing_cycle_key, billing_period_start, billing_period_end
    ) VALUES (
      'a1000000-0000-4000-8000-000000000001',
      'a2000000-0000-4000-8000-000000000001',
      'manual', 'bf-lifecycle-blank-cycle', 100, 'USD', 'pending',
      'lifecycle_test', 1, 'month', '   ', now(), now() + interval '30 days'
    )$$,
  '23514', NULL,
  'blank billing cycle key is rejected'
);

SELECT throws_ok(
  $$INSERT INTO public.billing_payments (
      user_id, subscription_id, provider, checkout_reference, amount_minor,
      currency, status, plan_key, plan_version, billing_interval,
      billing_cycle_key, billing_period_start, billing_period_end
    ) VALUES (
      'a1000000-0000-4000-8000-000000000001',
      'a2000000-0000-4000-8000-000000000001',
      'manual', 'bf-lifecycle-duplicate-active', 100, 'USD', 'pending',
      'lifecycle_test', 1, 'month', 'test-cycle-2026-12', now(), now() + interval '30 days'
    )$$,
  '23505', NULL,
  'a second active checkout for the same cycle is rejected'
);

UPDATE public.billing_payments
SET status = 'failed'
WHERE id = 'a3000000-0000-4000-8000-000000000001';

INSERT INTO public.billing_payments (
  id, user_id, subscription_id, provider, checkout_reference,
  amount_minor, currency, status, plan_key, plan_version, billing_interval,
  billing_cycle_key, billing_period_start, billing_period_end
) VALUES (
  'a3000000-0000-4000-8000-000000000002',
  'a1000000-0000-4000-8000-000000000001',
  'a2000000-0000-4000-8000-000000000001',
  'manual', 'bf-lifecycle-retry-checkout', 100, 'USD', 'pending',
  'lifecycle_test', 1, 'month', 'test-cycle-2026-12',
  now(), now() + interval '30 days'
);

SELECT is(
  (SELECT count(*)::integer FROM public.billing_payments
   WHERE subscription_id = 'a2000000-0000-4000-8000-000000000001'
     AND billing_cycle_key = 'test-cycle-2026-12'
     AND status IN ('created', 'pending')), 1,
  'failed checkout can be retried with one active attempt'
);

SELECT is(
  (SELECT checkout_reference FROM public.billing_payments
   WHERE id = 'a3000000-0000-4000-8000-000000000002'),
  'bf-lifecycle-retry-checkout',
  'retry uses a new checkout reference'
);

UPDATE public.billing_payments
SET status = 'paid'
WHERE id = 'a3000000-0000-4000-8000-000000000002';

SELECT throws_ok(
  $$INSERT INTO public.billing_payments (
      user_id, subscription_id, provider, checkout_reference, amount_minor,
      currency, status, plan_key, plan_version, billing_interval,
      billing_cycle_key, billing_period_start, billing_period_end
    ) VALUES (
      'a1000000-0000-4000-8000-000000000001',
      'a2000000-0000-4000-8000-000000000001',
      'manual', 'bf-lifecycle-duplicate-paid', 100, 'USD', 'paid',
      'lifecycle_test', 1, 'month', 'test-cycle-2026-12', now(), now() + interval '30 days'
    )$$,
  '23505', NULL,
  'only one paid payment can settle a subscription cycle'
);

INSERT INTO public.billing_subscription_transitions (
  id, user_id, subscription_id, payment_id, provider, previous_status,
  new_status, transition_reason, billing_period_start, billing_period_end,
  idempotency_key
) VALUES (
  'a4000000-0000-4000-8000-000000000001',
  'a1000000-0000-4000-8000-000000000001',
  'a2000000-0000-4000-8000-000000000001',
  'a3000000-0000-4000-8000-000000000001',
  'manual', 'incomplete', 'active', 'verified_payment',
  now(), now() + interval '30 days', 'billing-lifecycle-test-key-0001'
);

SELECT throws_ok(
  $$UPDATE public.billing_subscription_transitions
    SET transition_reason = 'tampered'
    WHERE id = 'a4000000-0000-4000-8000-000000000001'$$,
  '55000', 'billing_transition_audit_is_append_only',
  'ordinary audit updates are rejected'
);

SELECT throws_ok(
  $$DELETE FROM public.billing_subscription_transitions
    WHERE id = 'a4000000-0000-4000-8000-000000000001'$$,
  '55000', 'billing_transition_audit_is_append_only',
  'ordinary audit deletes are rejected'
);

SELECT ok(
  NOT has_table_privilege('authenticated', 'public.billing_subscription_transitions', 'SELECT')
  AND NOT has_table_privilege('anon', 'public.billing_subscription_transitions', 'SELECT'),
  'browser roles cannot read transition audit'
);

-- Deleting the auth account cascades operational billing records. Audit rows
-- must survive with nullable references cleared by FK actions.
DELETE FROM auth.users WHERE id = 'a1000000-0000-4000-8000-000000000001';

SELECT is(
  (SELECT count(*)::integer FROM public.billing_subscription_transitions
   WHERE id = 'a4000000-0000-4000-8000-000000000001'), 1,
  'audit row survives account deletion'
);

SELECT ok(
  (SELECT user_id IS NULL AND subscription_id IS NULL AND payment_id IS NULL
   FROM public.billing_subscription_transitions
   WHERE id = 'a4000000-0000-4000-8000-000000000001'),
  'account deletion nulls retained audit references'
);

SELECT is(
  (SELECT transition_reason FROM public.billing_subscription_transitions
   WHERE id = 'a4000000-0000-4000-8000-000000000001'),
  'verified_payment',
  'audit business facts remain unchanged after anonymization'
);

SELECT is(
  (SELECT count(*)::integer FROM public.billing_subscriptions
   WHERE id = 'a2000000-0000-4000-8000-000000000001'), 0,
  'operational subscription row cascades on account deletion'
);

SELECT is(
  (SELECT count(*)::integer FROM public.billing_payments
   WHERE id = 'a3000000-0000-4000-8000-000000000001'), 0,
  'operational payment row cascades on account deletion'
);

SELECT * FROM finish();
ROLLBACK;
