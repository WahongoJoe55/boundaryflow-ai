-- BoundaryFlow billing lifecycle foundation (additive, review/staging only).
-- This migration adds immutable checkout snapshots and a transition audit ledger.
-- It does NOT activate a provider, create checkout sessions, or change entitlements.
BEGIN;

-- Provider constraints remain unchanged until merchant eligibility and
-- provider verification requirements are confirmed in writing.

-- A checkout must snapshot what was offered at creation time. Nullable fields
-- preserve compatibility with historical/manual rows; new checkout code must
-- populate the complete snapshot before provider checkout is initiated.
ALTER TABLE public.billing_payments
  ADD COLUMN IF NOT EXISTS plan_key text,
  ADD COLUMN IF NOT EXISTS plan_version integer,
  ADD COLUMN IF NOT EXISTS billing_interval text,
  ADD COLUMN IF NOT EXISTS billing_cycle_key text,
  ADD COLUMN IF NOT EXISTS billing_period_start timestamptz,
  ADD COLUMN IF NOT EXISTS billing_period_end timestamptz,
  ADD COLUMN IF NOT EXISTS checkout_expires_at timestamptz,
  ADD COLUMN IF NOT EXISTS provider_account_reference text;

DO $migration$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'billing_payments_plan_snapshot_fkey'
      AND conrelid = 'public.billing_payments'::regclass
  ) THEN
    ALTER TABLE public.billing_payments
      ADD CONSTRAINT billing_payments_plan_snapshot_fkey
      FOREIGN KEY (plan_key, plan_version, currency)
      REFERENCES public.plan_catalog(plan_key, version, currency);
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'billing_payments_snapshot_complete_check'
      AND conrelid = 'public.billing_payments'::regclass
  ) THEN
    ALTER TABLE public.billing_payments
      ADD CONSTRAINT billing_payments_snapshot_complete_check
      CHECK (
        (plan_key IS NULL AND plan_version IS NULL AND billing_interval IS NULL
          AND billing_cycle_key IS NULL AND billing_period_start IS NULL
          AND billing_period_end IS NULL)
        OR
        (plan_key IS NOT NULL
          AND plan_version IS NOT NULL AND plan_version > 0
          AND billing_interval IS NOT NULL
          AND billing_interval IN ('month', 'year')
          AND billing_cycle_key IS NOT NULL
          AND length(btrim(billing_cycle_key)) > 0
          AND billing_period_start IS NOT NULL
          AND billing_period_end IS NOT NULL
          AND billing_period_end > billing_period_start)
      );
  END IF;
END
$migration$;

-- Failed/expired attempts must not permanently consume a billing cycle.
-- Permit one in-flight checkout and one settled payment per subscription cycle.
-- A delayed success from an older attempt still requires reconciliation by the
-- future transition routine; these indexes prevent double settlement.
DROP INDEX IF EXISTS public.billing_payments_subscription_cycle_uidx;

CREATE UNIQUE INDEX billing_payments_subscription_cycle_active_uidx
  ON public.billing_payments(subscription_id, billing_cycle_key)
  WHERE subscription_id IS NOT NULL
    AND billing_cycle_key IS NOT NULL
    AND status IN ('created', 'pending');

CREATE UNIQUE INDEX billing_payments_subscription_cycle_paid_uidx
  ON public.billing_payments(subscription_id, billing_cycle_key)
  WHERE subscription_id IS NOT NULL
    AND billing_cycle_key IS NOT NULL
    AND status = 'paid';

-- Persist only the minimum normalized verification evidence needed to bind a
-- webhook to a pending checkout. Never persist raw webhook bodies or secrets.
ALTER TABLE public.billing_webhook_events
  ADD COLUMN IF NOT EXISTS internal_payment_id uuid
    REFERENCES public.billing_payments(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS provider_transaction_id text,
  ADD COLUMN IF NOT EXISTS checkout_reference text,
  ADD COLUMN IF NOT EXISTS verified_amount_minor bigint,
  ADD COLUMN IF NOT EXISTS verified_currency text,
  ADD COLUMN IF NOT EXISTS verified_account_reference text,
  ADD COLUMN IF NOT EXISTS verification_status text NOT NULL DEFAULT 'unverified'
    CHECK (verification_status IN ('unverified', 'verified', 'rejected')),
  ADD COLUMN IF NOT EXISTS verified_at timestamptz,
  ADD COLUMN IF NOT EXISTS provider_event_created_at timestamptz;

CREATE INDEX IF NOT EXISTS billing_webhook_events_payment_idx
  ON public.billing_webhook_events(internal_payment_id, received_at DESC)
  WHERE internal_payment_id IS NOT NULL;

-- Append-only record of actual state transitions. The audit table intentionally
-- has no browser policies and contains identifiers/statuses, not payment secrets.
CREATE TABLE IF NOT EXISTS public.billing_subscription_transitions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  subscription_id uuid REFERENCES public.billing_subscriptions(id) ON DELETE SET NULL,
  payment_id uuid REFERENCES public.billing_payments(id) ON DELETE SET NULL,
  webhook_event_id uuid REFERENCES public.billing_webhook_events(id) ON DELETE SET NULL,
  provider text NOT NULL CHECK (provider IN ('mpesa', 'paypal', 'manual')),
  previous_status text CHECK (previous_status IN ('incomplete', 'trialing', 'active', 'past_due', 'cancelled', 'expired', 'unpaid')),
  new_status text NOT NULL CHECK (new_status IN ('incomplete', 'trialing', 'active', 'past_due', 'cancelled', 'expired', 'unpaid')),
  transition_reason text NOT NULL CHECK (length(transition_reason) BETWEEN 1 AND 80),
  billing_period_start timestamptz,
  billing_period_end timestamptz,
  idempotency_key text NOT NULL UNIQUE CHECK (length(idempotency_key) BETWEEN 16 AND 240),
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (billing_period_end IS NULL OR billing_period_start IS NULL OR billing_period_end > billing_period_start)
);

CREATE INDEX IF NOT EXISTS billing_subscription_transitions_user_created_idx
  ON public.billing_subscription_transitions(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS billing_subscription_transitions_subscription_idx
  ON public.billing_subscription_transitions(subscription_id, created_at DESC);

ALTER TABLE public.billing_subscription_transitions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.billing_subscription_transitions FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.billing_webhook_events FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.prevent_billing_transition_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public
AS $function$
BEGIN
  -- Foreign-key ON DELETE SET NULL actions must be able to anonymize retained
  -- references. Permit only nested referential updates that null one or more
  -- identifiers and leave every other audit field unchanged.
  IF pg_trigger_depth() > 1
    AND (to_jsonb(NEW) - ARRAY['user_id', 'subscription_id', 'payment_id', 'webhook_event_id'])
        = (to_jsonb(OLD) - ARRAY['user_id', 'subscription_id', 'payment_id', 'webhook_event_id'])
    AND (NEW.user_id IS NOT DISTINCT FROM OLD.user_id OR (OLD.user_id IS NOT NULL AND NEW.user_id IS NULL))
    AND (NEW.subscription_id IS NOT DISTINCT FROM OLD.subscription_id OR (OLD.subscription_id IS NOT NULL AND NEW.subscription_id IS NULL))
    AND (NEW.payment_id IS NOT DISTINCT FROM OLD.payment_id OR (OLD.payment_id IS NOT NULL AND NEW.payment_id IS NULL))
    AND (NEW.webhook_event_id IS NOT DISTINCT FROM OLD.webhook_event_id OR (OLD.webhook_event_id IS NOT NULL AND NEW.webhook_event_id IS NULL))
    AND (NEW.user_id IS DISTINCT FROM OLD.user_id
      OR NEW.subscription_id IS DISTINCT FROM OLD.subscription_id
      OR NEW.payment_id IS DISTINCT FROM OLD.payment_id
      OR NEW.webhook_event_id IS DISTINCT FROM OLD.webhook_event_id)
  THEN
    RETURN NEW;
  END IF;

  RAISE EXCEPTION 'billing_transition_audit_is_append_only'
    USING ERRCODE = '55000';
END;
$function$;

REVOKE ALL ON FUNCTION public.prevent_billing_transition_mutation() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS billing_subscription_transitions_append_only
  ON public.billing_subscription_transitions;
CREATE TRIGGER billing_subscription_transitions_append_only
  BEFORE UPDATE OR DELETE ON public.billing_subscription_transitions
  FOR EACH ROW EXECUTE FUNCTION public.prevent_billing_transition_mutation();

COMMENT ON COLUMN public.billing_payments.billing_cycle_key IS
  'Server-generated stable identifier for the exact billing cycle purchased; never supplied by the browser.';
COMMENT ON TABLE public.billing_subscription_transitions IS
  'Append-only server-owned audit ledger for subscription state transitions; no browser access.';

COMMIT;
