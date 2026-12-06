-- ============================================================================
-- Smart Inventory — add read-only profit fields to existing voice tools
--
-- This migration does not create new roles, tables, policies, or grants. It
-- only replaces the bodies of three existing read-only voice functions so the
-- assistant can answer profit questions with historical sale costs:
--
--   voice_api.products     now includes purchase_price
--   voice_api.sales        now includes the frozen unit_cost
--   voice_api.sales_summary now includes cost_of_goods and gross_profit
--
-- The function signatures are unchanged, so existing EXECUTE grants and the
-- Edge Function tool map continue to work without permission changes.
--
-- Historical rows with a NULL sale.unit_cost fall back to the product's current
-- purchase_price, matching the Profit page's legacy-row fallback.
--
-- HOW TO APPLY: paste this whole file into the Supabase SQL Editor and run it
-- as the `postgres` role, after 20261206000500_voice_security_hardening.sql.
--
-- Idempotent: every statement can be re-run without damage.
-- ============================================================================

DO $voice_profit_preflight$
DECLARE
  sig text;
  problems text[] := ARRAY[]::text[];
BEGIN
  FOREACH sig IN ARRAY ARRAY[
    'voice_api.products(text, integer)',
    'voice_api.sales(date, date, bigint, integer)',
    'voice_api.sales_summary(date, date)'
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

  IF array_length(problems, 1) > 0 THEN
    RAISE EXCEPTION
      'Voice profit migration preflight failed: %',
      array_to_string(problems, '; ');
  END IF;
END
$voice_profit_preflight$;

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
           purchase_price, minimum_stock, created_at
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
    SELECT s.id, s.customer_id, s.product_id, s.quantity, s.total_amount,
           s.paid_amount, s.due_amount, s.sale_date, s.unit_price,
           COALESCE(s.unit_cost, p.purchase_price) AS unit_cost,
           s.discount, s.product_name
    FROM public.sales AS s
    LEFT JOIN public.products AS p
      ON p.id = s.product_id
     AND p.user_id = s.user_id
    WHERE s.user_id = voice_api.current_user_id()
      AND (p_from IS NULL OR s.sale_date >= p_from)
      AND (p_to IS NULL OR s.sale_date <= p_to)
      AND (p_customer_id IS NULL OR s.customer_id = p_customer_id)
    ORDER BY s.sale_date DESC, s.id DESC
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 1000)
  ) AS t;
$voice_sales$;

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
    'revenue', ROUND(COALESCE(SUM(s.total_amount), 0), 2),
    'paid', ROUND(COALESCE(SUM(s.paid_amount), 0), 2),
    'outstanding', ROUND(COALESCE(SUM(s.due_amount), 0), 2),
    'cost_of_goods', ROUND(
      COALESCE(
        SUM(COALESCE(s.unit_cost, p.purchase_price, 0) * s.quantity),
        0
      ),
      2
    ),
    'gross_profit', ROUND(
      COALESCE(SUM(s.total_amount), 0) -
      COALESCE(
        SUM(COALESCE(s.unit_cost, p.purchase_price, 0) * s.quantity),
        0
      ),
      2
    )
  )
  FROM public.sales AS s
  LEFT JOIN public.products AS p
    ON p.id = s.product_id
   AND p.user_id = s.user_id
  WHERE s.user_id = voice_api.current_user_id()
    AND (p_from IS NULL OR s.sale_date >= p_from)
    AND (p_to IS NULL OR s.sale_date <= p_to)
  HAVING voice_api.current_user_id() IS NOT NULL;
$voice_sales_summary$;
