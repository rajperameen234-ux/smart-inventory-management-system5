-- ============================================================================
-- Smart Inventory — defense-in-depth RLS for the voice query owner
--
-- voice_api_owner is NOLOGIN and NOBYPASSRLS. The voice functions already
-- filter every row by `user_id = voice_api.current_user_id()`, but these
-- SELECT-only policies make tenant isolation hold even if a future function
-- forgets a predicate.
--
-- The policies are created only when the table exists. They do not enable or
-- disable RLS on the application tables and do not alter any application
-- policy.
--
-- HOW TO APPLY: paste this whole file into the Supabase SQL Editor and run it
-- as the `postgres` role, after 20261206000300_voice_functions.sql.
--
-- Idempotent: every statement can be re-run without damage.
-- ============================================================================

DO $voice_owner_policies$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'products', 'categories', 'suppliers', 'customers', 'sales', 'dues',
    'payments'
  ]
  LOOP
    IF to_regclass(format('public.%I', t)) IS NOT NULL THEN
      EXECUTE format(
        'DROP POLICY IF EXISTS voice_api_owner_select ON public.%I', t
      );
      EXECUTE format(
        'CREATE POLICY voice_api_owner_select ON public.%I '
        || 'FOR SELECT TO voice_api_owner '
        || 'USING (user_id = voice_api.current_user_id())',
        t
      );
    END IF;
  END LOOP;
END
$voice_owner_policies$;
