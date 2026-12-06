-- ============================================================================
-- Smart Inventory — voice assistant security hardening
--
-- This migration is intentionally non-destructive to the application:
--   * it asserts that the inventory schema, roles, and voice functions are in
--     the expected state before changing anything,
--   * it re-creates only the three voice read functions whose output is being
--     minimized,
--   * it adds a voice_api_owner-only RLS policy without touching application
--     policies,
--   * it removes only PUBLIC schema USAGE/CREATE, then explicitly restores
--     USAGE for the application and owning roles,
--   * it revokes direct public-schema object privileges from the voice roles,
--   * it closes inherited PUBLIC writes on the SELECT-only payments table,
--   * it schedules a best-effort purge of expired voice sessions when pg_cron
--     is available.
--
-- It does NOT revoke object privileges from PUBLIC globally, enable RLS, alter
-- application policies, or mutate inventory/finance rows.
--
-- HOW TO APPLY: paste this whole file into the Supabase SQL Editor and run it
-- as the `postgres` role, after 20261206000400_voice_owner_policies.sql.
--
-- Idempotent: every statement can be re-run without damage.
--
-- TRANSACTION NOTE: this file includes an explicit BEGIN/COMMIT for the
-- Supabase SQL Editor. If your migration runner already wraps files in a
-- transaction, remove the BEGIN (line below) and COMMIT at the end so the
-- migration is not committed early by a nested COMMIT.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. Preflight: required roles, schema objects, ownership, and RLS
--
-- Fail before changing privileges if the database is not in the expected
-- state. This keeps a drifted database from being half-hardened.
-- ----------------------------------------------------------------------------
DO $voice_dependency_preflight$
DECLARE
  t text;
  sig text;
  acl_priv text;
  table_oid regclass;
  problems text[] := ARRAY[]::text[];
  schema_owner text;
BEGIN
  IF to_regnamespace('voice_api') IS NULL THEN
    problems := array_append(problems, 'schema voice_api (missing)');
  ELSE
    SELECT pg_get_userbyid(nspowner)
    INTO schema_owner
    FROM pg_namespace
    WHERE nspname = 'voice_api';

    IF schema_owner <> 'voice_api_owner' THEN
      problems := array_append(
        problems,
        format('schema voice_api (owned by %s, expected voice_api_owner)',
               schema_owner)
      );
    END IF;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_roles
    WHERE rolname = 'voice_api_owner'
      AND NOT rolcanlogin
      AND NOT rolinherit
      AND NOT rolsuper
      AND NOT rolbypassrls
  ) THEN
    problems := array_append(
      problems,
      'role voice_api_owner (must exist NOLOGIN NOINHERIT NOSUPERUSER NOBYPASSRLS)'
    );
  END IF;

  FOREACH t IN ARRAY ARRAY['voice_readonly', 'voice_session_writer']
  LOOP
    IF NOT EXISTS (
      SELECT 1
      FROM pg_roles
      WHERE rolname = t
        AND rolcanlogin
        AND NOT rolinherit
        AND NOT rolsuper
        AND NOT rolbypassrls
    ) THEN
      problems := array_append(
        problems,
        format(
          'role %s (must exist LOGIN NOINHERIT NOSUPERUSER NOBYPASSRLS)',
          t
        )
      );
    END IF;
  END LOOP;

  IF EXISTS (
    SELECT 1
    FROM pg_auth_members m
    JOIN pg_roles member_role ON member_role.oid = m.member
    JOIN pg_roles granted_role ON granted_role.oid = m.roleid
    WHERE member_role.rolname IN (
      'voice_api_owner', 'voice_readonly', 'voice_session_writer'
    )
       OR granted_role.rolname IN (
         'voice_api_owner', 'voice_readonly', 'voice_session_writer'
       )
  ) THEN
    problems := array_append(
      problems,
      'voice roles must not participate in role memberships'
    );
  END IF;

  FOREACH t IN ARRAY ARRAY['anon', 'authenticated', 'service_role']
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = t) THEN
      problems := array_append(problems, format('role %s (missing)', t));
    END IF;
  END LOOP;

  IF to_regclass('public.voice_sessions') IS NULL THEN
    problems := array_append(problems, 'public.voice_sessions (missing)');
  ELSE
    IF NOT EXISTS (
      SELECT 1
      FROM pg_class
      WHERE oid = to_regclass('public.voice_sessions')
        AND relrowsecurity
    ) THEN
      problems := array_append(
        problems,
        'public.voice_sessions (RLS disabled)'
      );
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM pg_class c
      JOIN pg_roles r ON r.oid = c.relowner
      WHERE c.oid = to_regclass('public.voice_sessions')
        AND r.rolname = 'voice_api_owner'
    ) THEN
      problems := array_append(
        problems,
        'public.voice_sessions (must be owned by voice_api_owner)'
      );
    END IF;

    FOREACH t IN ARRAY ARRAY['conversation_id', 'user_id', 'expires_at']
    LOOP
      IF NOT EXISTS (
        SELECT 1
        FROM information_schema.columns
        WHERE table_schema = 'public'
          AND table_name = 'voice_sessions'
          AND column_name = t
      ) THEN
        problems := array_append(
          problems,
          format('public.voice_sessions.%s (missing)', t)
        );
      END IF;
    END LOOP;
  END IF;

  FOREACH t IN ARRAY ARRAY[
    'products', 'categories', 'suppliers', 'customers', 'sales', 'dues',
    'payments'
  ]
  LOOP
    table_oid := to_regclass(format('public.%I', t));

    IF table_oid IS NULL THEN
      problems := array_append(problems, format('public.%s (missing)', t));
      CONTINUE;
    END IF;

    IF NOT EXISTS (
      SELECT 1 FROM pg_class
      WHERE oid = table_oid AND relrowsecurity
    ) THEN
      problems := array_append(
        problems,
        format('public.%s (RLS disabled)', t)
      );
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM information_schema.columns
      WHERE table_schema = 'public'
        AND table_name = t
        AND column_name = 'user_id'
    ) THEN
      problems := array_append(
        problems,
        format('public.%s.user_id (missing)', t)
      );
    END IF;

    IF EXISTS (
      SELECT 1
      FROM pg_class c
      JOIN pg_roles r ON r.oid = c.relowner
      WHERE c.oid = table_oid
        AND r.rolname = 'voice_api_owner'
    ) THEN
      problems := array_append(
        problems,
        format('public.%s (must not be owned by voice_api_owner)', t)
      );
    END IF;

    -- payments is handled by a targeted PUBLIC write revoke below. Every
    -- other inventory table must already be free of PUBLIC write grants so
    -- voice_api_owner cannot inherit a write path through PUBLIC.
    IF t <> 'payments' THEN
      FOR acl_priv IN
        SELECT DISTINCT acl.privilege_type
        FROM pg_class c
        CROSS JOIN LATERAL aclexplode(
          COALESCE(c.relacl, acldefault('r', c.relowner))
        ) acl
        WHERE c.oid = table_oid
          AND acl.grantee = 0
          AND acl.privilege_type IN (
            'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER'
          )
      LOOP
        problems := array_append(
          problems,
          format(
            'public.%s (PUBLIC has %s; revoke it before hardening)',
            t,
            acl_priv
          )
        );
      END LOOP;
    END IF;

    -- The voice owner must be read-only on business tables. payments is fixed
    -- by the targeted ACL block below.
    IF t <> 'payments' THEN
      FOREACH acl_priv IN ARRAY ARRAY[
        'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER'
      ]
      LOOP
        IF has_table_privilege('voice_api_owner', table_oid, acl_priv) THEN
          problems := array_append(
            problems,
            format(
              'public.%s (voice_api_owner has %s before hardening)',
              t,
              acl_priv
            )
          );
        END IF;
      END LOOP;
    END IF;
  END LOOP;

  FOREACH sig IN ARRAY ARRAY[
    'voice_api.current_user_id()',
    'voice_api.products(text, integer)',
    'voice_api.categories()',
    'voice_api.suppliers(text, integer)',
    'voice_api.customers(text, integer)',
    'voice_api.sales(date, date, bigint, integer)',
    'voice_api.dues(bigint, integer)',
    'voice_api.payments(bigint, date, date, integer)',
    'voice_api.customer_balance(bigint)',
    'voice_api.sales_summary(date, date)',
    'voice_api.dashboard_summary()',
    'voice_api.create_session(text, uuid, integer)',
    'voice_api.revoke_session(text, uuid)',
    'voice_api.purge_expired_sessions()'
  ]
  LOOP
    IF to_regprocedure(sig) IS NULL THEN
      problems := array_append(problems, format('%s (missing)', sig));
    ELSIF NOT EXISTS (
      SELECT 1
      FROM pg_proc p
      JOIN pg_roles r ON r.oid = p.proowner
      WHERE p.oid = to_regprocedure(sig)
        AND p.prosecdef
        AND r.rolname = 'voice_api_owner'
    ) THEN
      problems := array_append(
        problems,
        format(
          '%s (must be SECURITY DEFINER owned by voice_api_owner)', sig
        )
      );
    END IF;
  END LOOP;

  FOREACH sig IN ARRAY ARRAY[
    'public.create_sale_with_stock(bigint, bigint, numeric, numeric, numeric, numeric, date)',
    'public.record_customer_payment(bigint, numeric, date, text)',
    'public.delete_sale_and_restock(bigint)'
  ]
  LOOP
    IF to_regprocedure(sig) IS NULL THEN
      problems := array_append(
        problems,
        format('%s (missing application RPC)', sig)
      );
    END IF;
  END LOOP;

  IF array_length(problems, 1) > 0 THEN
    RAISE EXCEPTION
      'Voice security preflight failed: %',
      array_to_string(problems, '; ');
  END IF;
END
$voice_dependency_preflight$;

-- ----------------------------------------------------------------------------
-- 2. Data minimization: re-create the three affected read functions
--
-- These definitions are repeated here so databases that already applied the
-- earlier voice migration receive the minimized output. They keep the same
-- signatures and tenant filter.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION voice_api.suppliers(
  p_search text DEFAULT NULL,
  p_limit integer DEFAULT 100
)
RETURNS SETOF jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_suppliers$
  SELECT to_jsonb(t)
  FROM (
    SELECT id, company
    FROM public.suppliers
    WHERE user_id = voice_api.current_user_id()
      AND (
        p_search IS NULL OR btrim(p_search) = ''
        OR company ILIKE '%' || p_search || '%'
      )
    ORDER BY id
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 100), 1), 500)
  ) AS t;
$voice_suppliers$;

ALTER FUNCTION voice_api.suppliers(text, integer) OWNER TO voice_api_owner;

CREATE OR REPLACE FUNCTION voice_api.sales(
  p_from date DEFAULT NULL,
  p_to date DEFAULT NULL,
  p_customer_id bigint DEFAULT NULL,
  p_limit integer DEFAULT 200
)
RETURNS SETOF jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_sales$
  SELECT to_jsonb(t)
  FROM (
    SELECT id, customer_id, product_id, quantity, total_amount, paid_amount,
           due_amount, sale_date, unit_price, discount, product_name
    FROM public.sales
    WHERE user_id = voice_api.current_user_id()
      AND (p_from IS NULL OR sale_date >= p_from)
      AND (p_to IS NULL OR sale_date <= p_to)
      AND (p_customer_id IS NULL OR customer_id = p_customer_id)
    ORDER BY sale_date DESC, id DESC
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 1000)
  ) AS t;
$voice_sales$;

ALTER FUNCTION voice_api.sales(date, date, bigint, integer)
  OWNER TO voice_api_owner;

CREATE OR REPLACE FUNCTION voice_api.sales_summary(
  p_from date DEFAULT NULL,
  p_to date DEFAULT NULL
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_sales_summary$
  SELECT jsonb_build_object(
    'sale_count', COUNT(*),
    'units', COALESCE(SUM(s.quantity), 0),
    'revenue', COALESCE(SUM(s.total_amount), 0),
    'paid', COALESCE(SUM(s.paid_amount), 0),
    'outstanding', COALESCE(SUM(s.due_amount), 0)
  )
  FROM public.sales AS s
  WHERE s.user_id = voice_api.current_user_id()
    AND (p_from IS NULL OR s.sale_date >= p_from)
    AND (p_to IS NULL OR s.sale_date <= p_to)
  HAVING voice_api.current_user_id() IS NOT NULL;
$voice_sales_summary$;

ALTER FUNCTION voice_api.sales_summary(date, date) OWNER TO voice_api_owner;

-- ----------------------------------------------------------------------------
-- 3. Defense-in-depth RLS for the voice query owner
--
-- Only our named policy is replaced. Application policies are untouched.
-- The preflight above guarantees RLS is enabled, so this policy is effective.
-- ----------------------------------------------------------------------------
DO $voice_owner_policies$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'products', 'categories', 'suppliers', 'customers', 'sales', 'dues',
    'payments'
  ]
  LOOP
    EXECUTE format(
      'DROP POLICY IF EXISTS voice_api_owner_select ON public.%I', t
    );
    EXECUTE format(
      'CREATE POLICY voice_api_owner_select ON public.%I '
      || 'FOR SELECT TO voice_api_owner '
      || 'USING (user_id = voice_api.current_user_id())',
      t
    );
  END LOOP;
END
$voice_owner_policies$;

-- ----------------------------------------------------------------------------
-- 4. Narrow public-schema ACL change
--
-- PUBLIC keeps all object privileges; only schema-level USAGE and CREATE are
-- removed. Every existing non-voice role gets USAGE back, preserving the
-- effective access it had before this migration and avoiding breakage of
-- Supabase-internal or custom roles. Object privileges remain unchanged, so
-- existing table/function grants continue to work.
-- ----------------------------------------------------------------------------
REVOKE USAGE, CREATE ON SCHEMA public FROM PUBLIC;
REVOKE CREATE ON SCHEMA public
  FROM anon, authenticated, voice_api_owner, voice_readonly,
       voice_session_writer;
REVOKE USAGE ON SCHEMA public FROM voice_readonly, voice_session_writer;
GRANT USAGE ON SCHEMA public TO voice_api_owner;

DO $voice_public_usage_grants$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT rolname
    FROM pg_roles
    WHERE rolname NOT IN (
      'voice_api_owner', 'voice_readonly', 'voice_session_writer'
    )
  LOOP
    EXECUTE format('GRANT USAGE ON SCHEMA public TO %I', r.rolname);
  END LOOP;
END
$voice_public_usage_grants$;

-- ----------------------------------------------------------------------------
-- 5. Strip direct public-schema object privileges from the voice roles
--
-- The login roles must reach inventory only through voice_api functions. The
-- NOLOGIN owner needs SELECT on the seven inventory tables plus DML on the
-- server-only session registry.
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL TABLES IN SCHEMA public
  FROM voice_readonly, voice_session_writer, voice_api_owner;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public
  FROM voice_readonly, voice_session_writer, voice_api_owner;
REVOKE ALL ON ALL ROUTINES IN SCHEMA public
  FROM voice_readonly, voice_session_writer, voice_api_owner;

GRANT SELECT ON TABLE
  public.products,
  public.categories,
  public.suppliers,
  public.customers,
  public.sales,
  public.dues,
  public.payments
TO voice_api_owner;

REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLE
  public.products,
  public.categories,
  public.suppliers,
  public.customers,
  public.sales,
  public.dues,
  public.payments
FROM voice_api_owner;

-- The session registry is owned by voice_api_owner. Re-assert its exact
-- surface after the schema-wide revoke above.
REVOKE ALL ON public.voice_sessions
  FROM PUBLIC, anon, authenticated, service_role,
       voice_readonly, voice_session_writer;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.voice_sessions
  TO voice_api_owner;

-- payments is SELECT-only for the application. Close inherited PUBLIC writes
-- and any direct non-SELECT privileges, then re-grant only SELECT.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON TABLE public.payments
  FROM PUBLIC;
REVOKE ALL ON TABLE public.payments FROM anon, authenticated;
GRANT SELECT ON TABLE public.payments TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. Re-assert the exact voice_api execution surface
--
-- Re-run the grants instead of relying on the earlier migration, so a drifted
-- database converges to the approved surface.
-- ----------------------------------------------------------------------------
REVOKE ALL ON SCHEMA voice_api
  FROM PUBLIC, anon, authenticated, service_role,
       voice_readonly, voice_session_writer;
GRANT USAGE ON SCHEMA voice_api TO voice_readonly, voice_session_writer;

REVOKE ALL ON ALL ROUTINES IN SCHEMA voice_api
  FROM PUBLIC, anon, authenticated, service_role,
       voice_readonly, voice_session_writer;

GRANT EXECUTE ON FUNCTION voice_api.products(text, integer) TO voice_readonly;
GRANT EXECUTE ON FUNCTION voice_api.categories() TO voice_readonly;
GRANT EXECUTE ON FUNCTION voice_api.suppliers(text, integer) TO voice_readonly;
GRANT EXECUTE ON FUNCTION voice_api.customers(text, integer) TO voice_readonly;
GRANT EXECUTE ON FUNCTION voice_api.sales(date, date, bigint, integer) TO voice_readonly;
GRANT EXECUTE ON FUNCTION voice_api.dues(bigint, integer) TO voice_readonly;
GRANT EXECUTE ON FUNCTION voice_api.payments(bigint, date, date, integer) TO voice_readonly;
GRANT EXECUTE ON FUNCTION voice_api.customer_balance(bigint) TO voice_readonly;
GRANT EXECUTE ON FUNCTION voice_api.sales_summary(date, date) TO voice_readonly;
GRANT EXECUTE ON FUNCTION voice_api.dashboard_summary() TO voice_readonly;

GRANT EXECUTE ON FUNCTION voice_api.create_session(text, uuid, integer)
  TO voice_session_writer;
GRANT EXECUTE ON FUNCTION voice_api.revoke_session(text, uuid)
  TO voice_session_writer;
GRANT EXECUTE ON FUNCTION voice_api.purge_expired_sessions()
  TO voice_session_writer;

-- Preserve the finance migration's intended application grants explicitly.
GRANT SELECT ON public.payments TO authenticated;
GRANT EXECUTE ON FUNCTION
  public.create_sale_with_stock(bigint, bigint, numeric, numeric, numeric, numeric, date)
TO authenticated;
GRANT EXECUTE ON FUNCTION
  public.record_customer_payment(bigint, numeric, date, text)
TO authenticated;
GRANT EXECUTE ON FUNCTION public.delete_sale_and_restock(bigint)
TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. Best-effort expired-session purge
--
-- Supabase may or may not have pg_cron installed. When present, grant EXECUTE
-- to the migration runner because pg_cron jobs execute as that user, remove
-- every existing job with this name by id, then schedule the purge.
-- ----------------------------------------------------------------------------
DO $voice_purge_schedule$
DECLARE
  job record;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    EXECUTE format(
      'GRANT USAGE ON SCHEMA voice_api TO %I',
      current_user
    );
    EXECUTE format(
      'GRANT EXECUTE ON FUNCTION voice_api.purge_expired_sessions() TO %I',
      current_user
    );

    FOR job IN
      SELECT jobid FROM cron.job WHERE jobname = 'voice-purge-expired'
    LOOP
      PERFORM cron.unschedule(job.jobid);
    END LOOP;

    PERFORM cron.schedule(
      'voice-purge-expired',
      '*/15 * * * *',
      'SELECT voice_api.purge_expired_sessions();'
    );

    RAISE NOTICE 'Scheduled voice-purge-expired every 15 minutes';
  ELSE
    RAISE NOTICE
      'pg_cron is not installed; schedule voice_api.purge_expired_sessions() manually';
  END IF;
EXCEPTION
  WHEN undefined_table OR undefined_function OR insufficient_privilege THEN
    RAISE NOTICE
      'Could not schedule voice session purge; schedule voice_api.purge_expired_sessions() manually';
END
$voice_purge_schedule$;

-- ----------------------------------------------------------------------------
-- 8. Postflight: verify the schema ACL result
-- ----------------------------------------------------------------------------
DO $voice_acl_postflight$
DECLARE
  t text;
  acl_priv text;
  problems text[] := ARRAY[]::text[];
BEGIN
  IF EXISTS (
    SELECT 1
    FROM pg_namespace n
    CROSS JOIN LATERAL aclexplode(
      COALESCE(n.nspacl, acldefault('n', n.nspowner))
    ) acl
    WHERE n.nspname = 'public'
      AND acl.grantee = 0
      AND acl.privilege_type IN ('USAGE', 'CREATE')
  ) THEN
    problems := array_append(
      problems,
      'PUBLIC still has USAGE/CREATE on schema public'
    );
  END IF;

  IF has_schema_privilege('voice_readonly', 'public', 'USAGE')
     OR has_schema_privilege('voice_readonly', 'public', 'CREATE') THEN
    problems := array_append(
      problems,
      'voice_readonly still has public USAGE/CREATE'
    );
  END IF;

  IF has_schema_privilege('voice_session_writer', 'public', 'USAGE')
     OR has_schema_privilege('voice_session_writer', 'public', 'CREATE') THEN
    problems := array_append(
      problems,
      'voice_session_writer still has public USAGE/CREATE'
    );
  END IF;

  IF NOT has_schema_privilege('voice_api_owner', 'public', 'USAGE') THEN
    problems := array_append(
      problems,
      'voice_api_owner lost public USAGE'
    );
  END IF;

  IF has_schema_privilege('voice_api_owner', 'public', 'CREATE') THEN
    problems := array_append(
      problems,
      'voice_api_owner still has public CREATE'
    );
  END IF;

  IF NOT has_schema_privilege('anon', 'public', 'USAGE') THEN
    problems := array_append(problems, 'anon lost public USAGE');
  END IF;

  IF NOT has_schema_privilege('authenticated', 'public', 'USAGE') THEN
    problems := array_append(
      problems,
      'authenticated lost public USAGE'
    );
  END IF;

  IF NOT has_schema_privilege('service_role', 'public', 'USAGE') THEN
    problems := array_append(problems, 'service_role lost public USAGE');
  END IF;

  IF has_schema_privilege('anon', 'public', 'CREATE') THEN
    problems := array_append(problems, 'anon still has public CREATE');
  END IF;

  IF has_schema_privilege('authenticated', 'public', 'CREATE') THEN
    problems := array_append(
      problems,
      'authenticated still has public CREATE'
    );
  END IF;

  FOREACH t IN ARRAY ARRAY[
    'products', 'categories', 'suppliers', 'customers', 'sales', 'dues',
    'payments'
  ]
  LOOP
    FOREACH acl_priv IN ARRAY ARRAY[
      'SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES',
      'TRIGGER'
    ]
    LOOP
      IF has_table_privilege(
        'voice_readonly', format('public.%I', t), acl_priv
      ) THEN
        problems := array_append(
          problems,
          format('voice_readonly still has %s on public.%s', acl_priv, t)
        );
      END IF;

      IF has_table_privilege(
        'voice_session_writer', format('public.%I', t), acl_priv
      ) THEN
        problems := array_append(
          problems,
          format(
            'voice_session_writer still has %s on public.%s',
            acl_priv,
            t
          )
        );
      END IF;
    END LOOP;

    IF NOT has_table_privilege(
      'voice_api_owner', format('public.%I', t), 'SELECT'
    ) THEN
      problems := array_append(
        problems,
        format('voice_api_owner lost SELECT on public.%s', t)
      );
    END IF;

    FOREACH acl_priv IN ARRAY ARRAY[
      'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER'
    ]
    LOOP
      IF has_table_privilege(
        'voice_api_owner', format('public.%I', t), acl_priv
      ) THEN
        problems := array_append(
          problems,
          format('voice_api_owner still has %s on public.%s', acl_priv, t)
        );
      END IF;
    END LOOP;
  END LOOP;

  IF NOT has_table_privilege(
    'authenticated', 'public.payments', 'SELECT'
  ) THEN
    problems := array_append(
      problems,
      'authenticated lost SELECT on public.payments'
    );
  END IF;

  IF has_table_privilege('anon', 'public.payments', 'SELECT') THEN
    problems := array_append(
      problems,
      'anon still has SELECT on public.payments'
    );
  END IF;

  FOREACH acl_priv IN ARRAY ARRAY[
    'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER'
  ]
  LOOP
    IF has_table_privilege(
      'authenticated', 'public.payments', acl_priv
    ) THEN
      problems := array_append(
        problems,
        format('authenticated still has %s on public.payments', acl_priv)
      );
    END IF;
  END LOOP;

  FOREACH acl_priv IN ARRAY ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE']
  LOOP
    IF has_table_privilege(
      'voice_readonly', 'public.voice_sessions', acl_priv
    ) THEN
      problems := array_append(
        problems,
        format('voice_readonly still has %s on voice_sessions', acl_priv)
      );
    END IF;

    IF has_table_privilege(
      'voice_session_writer', 'public.voice_sessions', acl_priv
    ) THEN
      problems := array_append(
        problems,
        format(
          'voice_session_writer still has %s on voice_sessions',
          acl_priv
        )
      );
    END IF;

    IF NOT has_table_privilege(
      'voice_api_owner', 'public.voice_sessions', acl_priv
    ) THEN
      problems := array_append(
        problems,
        format('voice_api_owner lost %s on voice_sessions', acl_priv)
      );
    END IF;
  END LOOP;

  IF array_length(problems, 1) > 0 THEN
    RAISE EXCEPTION
      'Voice ACL postflight failed: %',
      array_to_string(problems, '; ');
  END IF;
END
$voice_acl_postflight$;

COMMIT;
