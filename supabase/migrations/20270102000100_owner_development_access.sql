-- Account-specific owner access for BoundaryFlow development and release verification.
-- This allowlist is private to service_role and is checked only after Supabase Auth verifies the caller.
BEGIN;

CREATE TABLE IF NOT EXISTS public.owner_access_grants (
  email text PRIMARY KEY,
  enabled boolean NOT NULL DEFAULT true,
  granted_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT owner_access_grants_normalized_email
    CHECK (email = lower(btrim(email)) AND email <> '')
);

ALTER TABLE public.owner_access_grants ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.owner_access_grants FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.owner_access_grants TO service_role;

INSERT INTO public.owner_access_grants (email, enabled)
VALUES ('joeent55@gmail.com', true)
ON CONFLICT (email) DO UPDATE SET enabled = true;

COMMENT ON TABLE public.owner_access_grants IS
  'Private server-side allowlist for owner development entitlements. Only service_role can read or manage grants.';

COMMIT;
