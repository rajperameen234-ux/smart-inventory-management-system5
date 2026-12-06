-- ============================================================================
-- Smart Inventory — voice assistant database roles
--
-- Three roles, each with one job:
--
--   voice_api_owner  NOLOGIN, NOBYPASSRLS. Owns the session table, the
--                    voice_api schema and every SECURITY DEFINER function. It
--                    gets SELECT only on the inventory tables, so a bug in a
--                    function cannot write business data.
--
--   voice_readonly   LOGIN, NOBYPASSRLS, read-only transactions. No table
--                    privileges. Can EXECUTE the 10 read-only tools only.
--
--   voice_session_writer
--                    LOGIN, NOBYPASSRLS. No table privileges. Can EXECUTE the
--                    three session-lifecycle functions only. This is the role
--                    used by the `elevenlabs-session` Edge Function.
--
-- The voice tools never connect as `postgres`, with the service-role key, or
-- as any role that can bypass Row Level Security.
--
-- SAFE / NON-DESTRUCTIVE: creates roles, changes ownership of the new voice
-- objects, and revokes. It never changes an existing table, row, policy or
-- function used by the app.
--
-- HOW TO APPLY: paste this whole file into the Supabase SQL Editor and run it
-- as the `postgres` role, after 20261206000100_voice_sessions.sql.
--
-- AFTER APPLYING (once, by hand, never committed):
--   1. Give the login roles passwords:
--        ALTER ROLE voice_readonly PASSWORD '<a long random secret>';
--        ALTER ROLE voice_session_writer PASSWORD '<a long random secret>';
--   2. Put the resulting connection strings into the Edge Function secrets:
--        VOICE_DB_URL         (Supavisor transaction pooler, port 6543,
--                              user `voice_readonly.<project-ref>`)
--        VOICE_SESSION_DB_URL (Supavisor transaction pooler, port 6543,
--                              user `voice_session_writer.<project-ref>`)
--
-- Idempotent: every statement can be re-run without damage.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Create the roles only when missing
-- ----------------------------------------------------------------------------
DO $voice_roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'voice_api_owner') THEN
    EXECUTE 'CREATE ROLE voice_api_owner '
         || 'NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE '
         || 'NOREPLICATION NOBYPASSRLS';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'voice_readonly') THEN
    EXECUTE 'CREATE ROLE voice_readonly '
         || 'LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE '
         || 'NOREPLICATION NOBYPASSRLS';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_roles WHERE rolname = 'voice_session_writer'
  ) THEN
    EXECUTE 'CREATE ROLE voice_session_writer '
         || 'LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE '
         || 'NOREPLICATION NOBYPASSRLS';
  END IF;
END
$voice_roles$;

-- ----------------------------------------------------------------------------
-- 2. Enforce exact attributes on every run (guards against drift)
-- ----------------------------------------------------------------------------
ALTER ROLE voice_api_owner
  NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION
  NOBYPASSRLS;

ALTER ROLE voice_readonly
  LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION
  NOBYPASSRLS;

ALTER ROLE voice_session_writer
  LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION
  NOBYPASSRLS;

-- ----------------------------------------------------------------------------
-- 3. Harden the tool connection
--
-- `default_transaction_read_only = on` turns every statement into a read-only
-- statement, so even a future bug in the tools function cannot write. The
-- search_path is pinned so unqualified lookups resolve only inside voice_api.
-- Timeouts keep a hung query from pinning a pooler slot.
-- ----------------------------------------------------------------------------
ALTER ROLE voice_readonly SET default_transaction_read_only = on;
ALTER ROLE voice_readonly SET search_path = voice_api, pg_catalog;
ALTER ROLE voice_readonly SET statement_timeout = '15s';
ALTER ROLE voice_readonly SET lock_timeout = '5s';
ALTER ROLE voice_readonly SET idle_in_transaction_session_timeout = '30s';

-- The session writer must be able to INSERT/DELETE through the SECURITY
-- DEFINER session functions, but it has no direct table privilege.
ALTER ROLE voice_session_writer SET default_transaction_read_only = off;
ALTER ROLE voice_session_writer SET search_path = voice_api, pg_catalog;
ALTER ROLE voice_session_writer SET statement_timeout = '10s';
ALTER ROLE voice_session_writer SET lock_timeout = '5s';
ALTER ROLE voice_session_writer SET idle_in_transaction_session_timeout = '30s';

-- ----------------------------------------------------------------------------
-- 4. Hand ownership of the server-only session registry to voice_api_owner
--
-- Changing a table owner requires the new owner to hold CREATE on the table's
-- schema. Grant it only for the ownership transfer and remove it immediately;
-- voice_api_owner needs USAGE, not CREATE, after this block.
-- ----------------------------------------------------------------------------
GRANT USAGE ON SCHEMA public TO voice_api_owner;

DO $voice_session_owner$
BEGIN
  EXECUTE 'GRANT CREATE ON SCHEMA public TO voice_api_owner';
  EXECUTE 'ALTER TABLE public.voice_sessions OWNER TO voice_api_owner';
  EXECUTE 'REVOKE CREATE ON SCHEMA public FROM voice_api_owner';
EXCEPTION
  WHEN OTHERS THEN
    EXECUTE 'REVOKE CREATE ON SCHEMA public FROM voice_api_owner';
    RAISE;
END
$voice_session_owner$;

REVOKE ALL ON public.voice_sessions FROM PUBLIC;
REVOKE ALL ON public.voice_sessions FROM anon;
REVOKE ALL ON public.voice_sessions FROM authenticated;
REVOKE ALL ON public.voice_sessions FROM voice_readonly;
REVOKE ALL ON public.voice_sessions FROM voice_session_writer;

DO $voice_service_revoke$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    EXECUTE 'REVOKE ALL ON public.voice_sessions FROM service_role';
  END IF;
END
$voice_service_revoke$;

-- ----------------------------------------------------------------------------
-- 5. voice_api_owner may SELECT the inventory tables (and nothing else)
--
-- The functions are SECURITY DEFINER owned by this role, so these are the
-- only base-object privileges it needs. RLS policies for this role are added
-- in the owner-policy migration after the helper functions exist.
-- ----------------------------------------------------------------------------
DO $voice_owner_select$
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
        'GRANT SELECT ON public.%I TO voice_api_owner', t
      );
      EXECUTE format(
        'REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER '
        || 'ON public.%I FROM voice_api_owner', t
      );
    END IF;
  END LOOP;
END
$voice_owner_select$;

-- ----------------------------------------------------------------------------
-- 6. Deny every application write path to both login roles
--
-- The three write RPCs are already revoked from PUBLIC and granted only to
-- `authenticated` by the finance migration. This explicit revoke keeps them
-- unreachable even if a future migration ever grants EXECUTE to PUBLIC by
-- mistake. `to_regprocedure` makes the block a no-op on a database where a
-- given function has not been created yet.
-- ----------------------------------------------------------------------------
DO $voice_write_fn_revoke$
DECLARE
  sig text;
BEGIN
  FOREACH sig IN ARRAY ARRAY[
    'public.create_sale_with_stock(bigint, bigint, numeric, numeric, numeric, numeric, date)',
    'public.record_customer_payment(bigint, numeric, date, text)',
    'public.delete_sale_and_restock(bigint)'
  ]
  LOOP
    IF to_regprocedure(sig) IS NOT NULL THEN
      EXECUTE format(
        'REVOKE ALL ON FUNCTION %s FROM voice_readonly', sig
      );
      EXECUTE format(
        'REVOKE ALL ON FUNCTION %s FROM voice_session_writer', sig
      );
    END IF;
  END LOOP;
END
$voice_write_fn_revoke$;
