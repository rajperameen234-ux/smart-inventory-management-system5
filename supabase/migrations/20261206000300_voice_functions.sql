-- ============================================================================
-- Smart Inventory — voice_api functions
--
-- These are the ONLY database objects the voice login roles may execute.
-- They are owned by `voice_api_owner` (NOLOGIN, NOBYPASSRLS) and are
-- SECURITY DEFINER, so they can read the shop's base tables without granting
-- either login role any table privilege.
--
-- Every read function:
--   * filters `user_id = voice_api.current_user_id()`, where that helper
--     resolves the caller's conversation id (set per transaction) through
--     public.voice_sessions and only while the session is unexpired,
--   * uses fixed SQL (no dynamic SQL, no user-controlled identifiers),
--   * takes no `user_id` argument,
--   * returns only the columns the agent needs (never `user_id`),
--   * is STABLE and cannot write.
--
-- The three session functions are SECURITY DEFINER too, but they are
-- VOLATILE and write only to public.voice_sessions. Only
-- `voice_session_writer` may execute them.
--
-- A missing / expired / unknown conversation id makes current_user_id() NULL,
-- so every read function returns zero rows.
--
-- SAFE / NON-DESTRUCTIVE: creates a schema, helper and functions. It never
-- changes an existing table, row or policy used by the app.
--
-- HOW TO APPLY: paste this whole file into the Supabase SQL Editor and run it
-- as the `postgres` role, after 20261206000200_voice_roles.sql.
--
-- Idempotent: every statement can be re-run without damage.
-- ============================================================================

CREATE SCHEMA IF NOT EXISTS voice_api;

-- Changing a schema owner requires the new owner to hold CREATE on the
-- database. Grant it only for the ownership transfer and remove it immediately.
DO $voice_schema_owner$
BEGIN
  EXECUTE format(
    'GRANT CREATE ON DATABASE %I TO voice_api_owner',
    current_database()
  );
  EXECUTE 'ALTER SCHEMA voice_api OWNER TO voice_api_owner';
  EXECUTE format(
    'REVOKE CREATE ON DATABASE %I FROM voice_api_owner',
    current_database()
  );
EXCEPTION
  WHEN OTHERS THEN
    EXECUTE format(
      'REVOKE CREATE ON DATABASE %I FROM voice_api_owner',
      current_database()
    );
    RAISE;
END
$voice_schema_owner$;

REVOKE ALL ON SCHEMA voice_api FROM PUBLIC;
GRANT USAGE ON SCHEMA voice_api TO voice_readonly;
GRANT USAGE ON SCHEMA voice_api TO voice_session_writer;

-- ----------------------------------------------------------------------------
-- 1. Tenant resolver (private helper, owner-run)
--
-- SECURITY DEFINER (owned by voice_api_owner) so it can read the server-only
-- session registry even though the login roles cannot. STABLE because the
-- answer cannot change within a single statement. The conversation id is
-- supplied per transaction by the tools function via
--   SELECT set_config('app.voice_conversation_id', $1, true);
-- and is never trusted as a user id: it is only a lookup key.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION voice_api.current_user_id()
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_current_user$
  SELECT s.user_id
  FROM public.voice_sessions AS s
  WHERE s.conversation_id =
        NULLIF(current_setting('app.voice_conversation_id', true), '')
    AND s.expires_at > now()
  LIMIT 1;
$voice_current_user$;

ALTER FUNCTION voice_api.current_user_id() OWNER TO voice_api_owner;

-- ----------------------------------------------------------------------------
-- 2. Session lifecycle functions (server-only, writer executes these)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION voice_api.create_session(
  p_conversation_id text,
  p_user_id uuid,
  p_ttl_seconds integer DEFAULT 7200
)
RETURNS timestamptz
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_create_session$
  INSERT INTO public.voice_sessions (conversation_id, user_id, expires_at)
  SELECT
    btrim(p_conversation_id),
    p_user_id,
    now() + make_interval(
      secs => LEAST(
        GREATEST(COALESCE(p_ttl_seconds, 7200), 60),
        14400
      )
    )
  WHERE p_conversation_id IS NOT NULL
    AND char_length(btrim(p_conversation_id)) BETWEEN 1 AND 200
    AND p_user_id IS NOT NULL
  ON CONFLICT (conversation_id) DO UPDATE
    SET expires_at = GREATEST(
      voice_sessions.expires_at,
      EXCLUDED.expires_at
    )
    WHERE voice_sessions.user_id = EXCLUDED.user_id
  RETURNING expires_at;
$voice_create_session$;

ALTER FUNCTION voice_api.create_session(text, uuid, integer)
  OWNER TO voice_api_owner;

CREATE OR REPLACE FUNCTION voice_api.revoke_session(
  p_conversation_id text,
  p_user_id uuid
)
RETURNS boolean
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_revoke_session$
  WITH deleted AS (
    DELETE FROM public.voice_sessions
    WHERE conversation_id = btrim(p_conversation_id)
      AND user_id = p_user_id
    RETURNING 1
  )
  SELECT EXISTS (SELECT 1 FROM deleted);
$voice_revoke_session$;

ALTER FUNCTION voice_api.revoke_session(text, uuid)
  OWNER TO voice_api_owner;

CREATE OR REPLACE FUNCTION voice_api.purge_expired_sessions()
RETURNS integer
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_purge_sessions$
  WITH deleted AS (
    DELETE FROM public.voice_sessions
    WHERE expires_at <= now()
    RETURNING 1
  )
  SELECT COUNT(*)::integer FROM deleted;
$voice_purge_sessions$;

ALTER FUNCTION voice_api.purge_expired_sessions()
  OWNER TO voice_api_owner;

-- ----------------------------------------------------------------------------
-- 3. Read-only entity functions (return JSON rows; `user_id` is never exposed)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION voice_api.products(
  p_search text DEFAULT NULL,
  p_limit integer DEFAULT 100
)
RETURNS SETOF jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_products$
  SELECT to_jsonb(t)
  FROM (
    SELECT id, name, supplier AS category, stock, price AS selling_price,
           minimum_stock, created_at
    FROM public.products
    WHERE user_id = voice_api.current_user_id()
      AND (
        p_search IS NULL OR btrim(p_search) = ''
        OR name ILIKE '%' || p_search || '%'
        OR COALESCE(sku, '') ILIKE '%' || p_search || '%'
      )
    ORDER BY id
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 100), 1), 500)
  ) AS t;
$voice_products$;

ALTER FUNCTION voice_api.products(text, integer) OWNER TO voice_api_owner;

CREATE OR REPLACE FUNCTION voice_api.categories()
RETURNS SETOF jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_categories$
  SELECT to_jsonb(t)
  FROM (
    SELECT id, name, description
    FROM public.categories
    WHERE user_id = voice_api.current_user_id()
    ORDER BY id
  ) AS t;
$voice_categories$;

ALTER FUNCTION voice_api.categories() OWNER TO voice_api_owner;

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

CREATE OR REPLACE FUNCTION voice_api.customers(
  p_search text DEFAULT NULL,
  p_limit integer DEFAULT 100
)
RETURNS SETOF jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_customers$
  SELECT to_jsonb(t)
  FROM (
    SELECT
      id,
      name,
      CASE
        WHEN phone IS NULL OR btrim(phone) = '' THEN NULL
        ELSE '***' || right(regexp_replace(phone, '\D', '', 'g'), 4)
      END AS phone
    FROM public.customers
    WHERE user_id = voice_api.current_user_id()
      AND (
        p_search IS NULL OR btrim(p_search) = ''
        OR name ILIKE '%' || p_search || '%'
        OR phone ILIKE '%' || p_search || '%'
      )
    ORDER BY id
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 100), 1), 500)
  ) AS t;
$voice_customers$;

ALTER FUNCTION voice_api.customers(text, integer) OWNER TO voice_api_owner;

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

CREATE OR REPLACE FUNCTION voice_api.dues(
  p_customer_id bigint DEFAULT NULL,
  p_limit integer DEFAULT 200
)
RETURNS SETOF jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_dues$
  SELECT to_jsonb(t)
  FROM (
    SELECT id, customer_id, total_due, paid_amount, remaining_due, due_date, status
    FROM public.dues
    WHERE user_id = voice_api.current_user_id()
      AND (p_customer_id IS NULL OR customer_id = p_customer_id)
    ORDER BY due_date, id
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 1000)
  ) AS t;
$voice_dues$;

ALTER FUNCTION voice_api.dues(bigint, integer) OWNER TO voice_api_owner;

CREATE OR REPLACE FUNCTION voice_api.payments(
  p_customer_id bigint DEFAULT NULL,
  p_from date DEFAULT NULL,
  p_to date DEFAULT NULL,
  p_limit integer DEFAULT 200
)
RETURNS SETOF jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_payments$
  SELECT to_jsonb(t)
  FROM (
    SELECT id, customer_id, sale_id, amount, paid_at, created_at
    FROM public.payments
    WHERE user_id = voice_api.current_user_id()
      AND (p_customer_id IS NULL OR customer_id = p_customer_id)
      AND (p_from IS NULL OR paid_at >= p_from)
      AND (p_to IS NULL OR paid_at <= p_to)
    ORDER BY paid_at DESC, id DESC
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 1000)
  ) AS t;
$voice_payments$;

ALTER FUNCTION voice_api.payments(bigint, date, date, integer)
  OWNER TO voice_api_owner;

-- ----------------------------------------------------------------------------
-- 4. Aggregate helpers (computed in the database, tenant-filtered)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION voice_api.customer_balance(p_customer_id bigint)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_customer_balance$
  SELECT jsonb_build_object(
    'customer_id', c.id,
    'name', c.name,
    'phone', CASE
      WHEN c.phone IS NULL OR btrim(c.phone) = '' THEN NULL
      ELSE '***' || right(regexp_replace(c.phone, '\D', '', 'g'), 4)
    END,
    'total_purchases', COALESCE(s.total_purchases, 0),
    'total_paid', COALESCE(s.total_paid, 0),
    'outstanding', COALESCE(s.total_purchases, 0) - COALESCE(s.total_paid, 0),
    'sale_count', COALESCE(s.sale_count, 0),
    'last_purchase', s.last_purchase
  )
  FROM public.customers AS c
  LEFT JOIN (
    SELECT customer_id,
           SUM(total_amount) AS total_purchases,
           SUM(paid_amount) AS total_paid,
           COUNT(*) AS sale_count,
           MAX(sale_date) AS last_purchase
    FROM public.sales
    WHERE user_id = voice_api.current_user_id()
    GROUP BY customer_id
  ) AS s ON s.customer_id = c.id
  WHERE c.user_id = voice_api.current_user_id()
    AND c.id = p_customer_id;
$voice_customer_balance$;

ALTER FUNCTION voice_api.customer_balance(bigint) OWNER TO voice_api_owner;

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

CREATE OR REPLACE FUNCTION voice_api.dashboard_summary()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $voice_dashboard_summary$
  SELECT jsonb_build_object(
    'product_count', (
      SELECT COUNT(*) FROM public.products
      WHERE user_id = voice_api.current_user_id()
    ),
    'category_count', (
      SELECT COUNT(*) FROM public.categories
      WHERE user_id = voice_api.current_user_id()
    ),
    'supplier_count', (
      SELECT COUNT(*) FROM public.suppliers
      WHERE user_id = voice_api.current_user_id()
    ),
    'customer_count', (
      SELECT COUNT(*) FROM public.customers
      WHERE user_id = voice_api.current_user_id()
    ),
    'low_stock_count', (
      SELECT COUNT(*) FROM public.products
      WHERE user_id = voice_api.current_user_id()
        AND stock > 0
        AND stock <= COALESCE(minimum_stock, 10)
    ),
    'out_of_stock_count', (
      SELECT COUNT(*) FROM public.products
      WHERE user_id = voice_api.current_user_id()
        AND stock <= 0
    ),
    'stock_value', (
      SELECT COALESCE(SUM(stock * COALESCE(price, 0)), 0)
      FROM public.products
      WHERE user_id = voice_api.current_user_id()
    ),
    'outstanding_dues', (
      SELECT COALESCE(SUM(remaining_due), 0)
      FROM public.dues
      WHERE user_id = voice_api.current_user_id()
    )
  )
  WHERE voice_api.current_user_id() IS NOT NULL;
$voice_dashboard_summary$;

ALTER FUNCTION voice_api.dashboard_summary() OWNER TO voice_api_owner;

-- ----------------------------------------------------------------------------
-- 5. Reset and grant the exact execution surface
--
-- No role may execute anything it does not need. The resolver is private; the
-- 10 read tools go to voice_readonly; the 3 session functions go to
-- voice_session_writer. The app's browser roles get nothing.
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA voice_api FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA voice_api FROM anon;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA voice_api FROM authenticated;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA voice_api FROM voice_readonly;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA voice_api FROM voice_session_writer;

DO $voice_service_revoke$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    EXECUTE 'REVOKE ALL ON ALL FUNCTIONS IN SCHEMA voice_api FROM service_role';
  END IF;
END
$voice_service_revoke$;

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
