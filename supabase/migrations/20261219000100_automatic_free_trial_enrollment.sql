-- Automatic 30-day BoundaryFlow trial enrollment for newly created accounts.
-- STAGING / REVIEW ONLY. Public signup remains disabled until legal documents are approved.
BEGIN;

INSERT INTO public.plan_catalog (
  plan_key, version, display_name, currency, amount_minor,
  billing_interval, entitlements, is_active
) VALUES (
  'free_trial', 1, '30-day free trial', 'USD', 0,
  'none',
  jsonb_build_object(
    'analysis_limit_monthly', 100,
    'all_features', true,
    'trial_days', 30
  ),
  true
)
ON CONFLICT (plan_key, version, currency) DO UPDATE
SET display_name = EXCLUDED.display_name,
    amount_minor = EXCLUDED.amount_minor,
    billing_interval = EXCLUDED.billing_interval,
    entitlements = EXCLUDED.entitlements,
    is_active = true;

CREATE TABLE IF NOT EXISTS public.trial_grants (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  subscription_id uuid NOT NULL UNIQUE REFERENCES public.billing_subscriptions(id) ON DELETE CASCADE,
  granted_at timestamptz NOT NULL DEFAULT now(),
  trial_ends_at timestamptz NOT NULL,
  CHECK (trial_ends_at > granted_at)
);

ALTER TABLE public.trial_grants ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.trial_grants FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.enroll_new_user_free_trial()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $function$
DECLARE
  v_started_at timestamptz := clock_timestamp();
  v_ends_at timestamptz := v_started_at + interval '30 days';
  v_subscription_id uuid;
BEGIN
  -- Idempotent guard: never grant a second signup trial to the same account.
  IF EXISTS (SELECT 1 FROM public.trial_grants WHERE user_id = NEW.id) THEN
    RETURN NEW;
  END IF;

  INSERT INTO public.billing_customers (user_id)
  VALUES (NEW.id)
  ON CONFLICT (user_id) DO NOTHING;

  INSERT INTO public.billing_subscriptions (
    user_id, plan_key, plan_version, currency, provider,
    provider_subscription_id, status, current_period_start, current_period_end
  ) VALUES (
    NEW.id, 'free_trial', 1, 'USD', 'manual',
    'signup-trial:' || NEW.id::text, 'trialing', v_started_at, v_ends_at
  )
  ON CONFLICT (provider, provider_subscription_id) DO NOTHING
  RETURNING id INTO v_subscription_id;

  IF v_subscription_id IS NULL THEN
    SELECT id INTO v_subscription_id
    FROM public.billing_subscriptions
    WHERE provider = 'manual'
      AND provider_subscription_id = 'signup-trial:' || NEW.id::text;
  END IF;

  IF v_subscription_id IS NOT NULL THEN
    INSERT INTO public.trial_grants (user_id, subscription_id, granted_at, trial_ends_at)
    VALUES (NEW.id, v_subscription_id, v_started_at, v_ends_at)
    ON CONFLICT (user_id) DO NOTHING;
  END IF;

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.enroll_new_user_free_trial() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS boundaryflow_new_user_free_trial ON auth.users;
CREATE TRIGGER boundaryflow_new_user_free_trial
AFTER INSERT ON auth.users
FOR EACH ROW
EXECUTE FUNCTION public.enroll_new_user_free_trial();

COMMENT ON TABLE public.trial_grants IS
  'One-time server-created signup trial record; browser roles have no access.';
COMMENT ON FUNCTION public.enroll_new_user_free_trial() IS
  'Automatically provisions one 30-day trial and billing customer when a new Auth user is created.';

COMMIT;
