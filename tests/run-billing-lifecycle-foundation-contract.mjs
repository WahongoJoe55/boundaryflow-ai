import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const migrationPath = path.join(root, 'supabase', 'migrations', '20261220000100_billing_lifecycle_foundation.sql');
if (!fs.existsSync(migrationPath)) throw new Error('Missing billing lifecycle foundation migration');
const sql = fs.readFileSync(migrationPath, 'utf8');
const checks = [];
function check(name, ok) { checks.push({ name, result: ok ? 'PASS' : 'FAIL' }); }
function has(pattern) { return pattern.test(sql); }

check('Migration has one explicit transaction', has(/^(?:\s|--[^\n]*\n)*BEGIN;[\s\S]*COMMIT;\s*$/i) &&
  (sql.match(/\bBEGIN;/gi) ?? []).length === 1 && (sql.match(/\bCOMMIT;/gi) ?? []).length === 1);
check('Provider constraints remain gated pending merchant approval',
  !has(/provider IN \('mpesa', 'paypal', 'manual', 'flutterwave'\)/i) &&
  !has(/provider IN \('mpesa', 'paypal', 'flutterwave'\)/i) &&
  !has(/'flutterwave'/i));
check('Checkout snapshot captures versioned plan and exact billing cycle',
  has(/billing_payments[\s\S]*ADD COLUMN IF NOT EXISTS plan_key[\s\S]*billing_cycle_key[\s\S]*billing_period_start[\s\S]*billing_period_end/i));
check('Legacy payment rows remain compatible through nullable snapshot columns',
  has(/ADD COLUMN IF NOT EXISTS plan_key text/i) && has(/plan_key IS NULL AND plan_version IS NULL/i));
check('Populated checkout snapshots require a non-null plan version',
  has(/plan_key IS NOT NULL[\s\S]*?plan_version IS NOT NULL AND plan_version > 0/i));
check('Populated checkout snapshots require non-null interval and cycle key',
  has(/billing_interval IS NOT NULL[\s\S]*?billing_interval IN \('month', 'year'\)[\s\S]*?billing_cycle_key IS NOT NULL/i));
check('Checkout cycle key cannot be blank or whitespace',
  has(/length\(btrim\(billing_cycle_key\)\) > 0/i));
check('Populated checkout snapshots require both billing period boundaries',
  has(/billing_period_start IS NOT NULL[\s\S]*?billing_period_end IS NOT NULL[\s\S]*?billing_period_end > billing_period_start/i));
check('Payment retries are allowed while active attempts and paid settlements remain unique per cycle',
  has(/DROP INDEX IF EXISTS public\.billing_payments_subscription_cycle_uidx/i) &&
  has(/CREATE UNIQUE INDEX billing_payments_subscription_cycle_active_uidx[\s\S]*?WHERE[\s\S]*?status IN \('created', 'pending'\)/i) &&
  has(/CREATE UNIQUE INDEX billing_payments_subscription_cycle_paid_uidx[\s\S]*?WHERE[\s\S]*?status = 'paid'/i));
check('Webhook evidence stores normalized verification facts, not raw payloads',
  has(/verification_status text NOT NULL DEFAULT 'unverified'/i) &&
  has(/verified_amount_minor bigint/i) && has(/verified_account_reference text/i));
check('Transition audit is append-only',
  has(/CREATE TABLE IF NOT EXISTS public\.billing_subscription_transitions/i) &&
  has(/BEFORE UPDATE OR DELETE ON public\.billing_subscription_transitions/i) &&
  has(/billing_transition_audit_is_append_only/i));
check('Browser roles cannot access transition audit',
  has(/ALTER TABLE public\.billing_subscription_transitions ENABLE ROW LEVEL SECURITY/i) &&
  has(/REVOKE ALL ON public\.billing_subscription_transitions FROM PUBLIC, anon, authenticated/i));
check('Audit identity is nullable and anonymized on account deletion',
  has(/user_id uuid REFERENCES auth\.users\(id\) ON DELETE SET NULL/i));
check('Audit subscription reference is nullable and preserved on subscription deletion',
  has(/subscription_id uuid REFERENCES public\.billing_subscriptions\(id\) ON DELETE SET NULL/i));
check('Audit retention does not cascade-delete transition rows',
  !has(/user_id uuid NOT NULL REFERENCES auth\.users\(id\) ON DELETE CASCADE/i) &&
  !has(/subscription_id uuid NOT NULL REFERENCES public\.billing_subscriptions\(id\) ON DELETE RESTRICT/i));
check('No payment transition or entitlement is applied by this foundation migration',
  !has(/CREATE OR REPLACE FUNCTION public\.apply_verified_billing_payment/i) &&
  !has(/UPDATE public\.billing_subscriptions[\s\S]*SET status = 'active'/i));

const failed = checks.filter(x => x.result === 'FAIL');
console.log(JSON.stringify({ suite: 'billing-lifecycle-foundation-contract', total: checks.length,
  passed: checks.length - failed.length, failed: failed.length, checks }, null, 2));
if (failed.length) process.exitCode = 1;
