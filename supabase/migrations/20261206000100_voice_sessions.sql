-- ============================================================================
-- Smart Inventory — server-only voice assistant session registry
--
-- The voice agent must answer ONLY for the shop owner whose conversation it is
-- serving. The browser never receives a reusable user token; instead the
-- `elevenlabs-session` Edge Function verifies the caller's Supabase JWT, asks
-- ElevenLabs for a signed conversation URL, and records the resulting
-- conversation_id -> user_id binding here.
--
-- The `elevenlabs-tools` Edge Function later looks a tool call's
-- conversation_id up in this table to discover the tenant. A missing,
-- expired or foreign conversation therefore yields no tenant and every query
-- returns nothing (deny-by-default).
--
-- The table is server-only. It is intentionally NOT readable or writable by
-- `anon` or `authenticated`; the browser has no reason to see conversation
-- bindings. Ownership is moved to `voice_api_owner` in the roles migration.
--
-- SAFE / NON-DESTRUCTIVE: creates one new table and its indexes.
--
-- HOW TO APPLY: paste this whole file into the Supabase SQL Editor and run it
-- once (the publishable/anon key cannot run DDL).
--
-- Idempotent: every statement can be re-run without damage.
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.voice_sessions (
  -- ElevenLabs conversation id (the same value sent as the
  -- `system__conversation_id` tool parameter). One row per live conversation.
  conversation_id text PRIMARY KEY,

  -- The authenticated shop owner the conversation belongs to. This is
  -- verified by the Edge Function from the Supabase JWT; it deliberately has
  -- no FK to auth.users because the dedicated NOLOGIN table owner must not be
  -- granted privileges on the auth schema. Stale rows expire and are purged.
  user_id    uuid NOT NULL,

  -- When this binding stops being trusted. The tools function refuses to
  -- resolve a tenant after this instant, so a leaked conversation id cannot
  -- be replayed indefinitely.
  expires_at timestamptz NOT NULL,

  created_at timestamptz NOT NULL DEFAULT now()
);

-- Older copies of this table used a FK to auth.users. The FK's internal
-- triggers run as the table owner, which would force that dedicated role to
-- hold privileges on the auth schema. Drop it for least privilege; user_id is
-- still server-verified and sessions expire.
ALTER TABLE public.voice_sessions
  DROP CONSTRAINT IF EXISTS voice_sessions_user_id_fkey;

-- Drop any differently named FK that still involves user_id. The session
-- registry is deliberately owner-local and must not depend on auth privileges.
DO $voice_session_fk_cleanup$
DECLARE
  fk record;
BEGIN
  FOR fk IN
    SELECT con.conname
    FROM pg_constraint con
    JOIN pg_attribute att
      ON att.attrelid = con.conrelid
     AND att.attnum = ANY (con.conkey)
    WHERE con.contype = 'f'
      AND con.conrelid = 'public.voice_sessions'::regclass
      AND att.attname = 'user_id'
  LOOP
    EXECUTE format(
      'ALTER TABLE public.voice_sessions DROP CONSTRAINT %I',
      fk.conname
    );
  END LOOP;
END
$voice_session_fk_cleanup$;

COMMENT ON TABLE public.voice_sessions IS
  'Server-only conversation_id -> user_id bindings for the read-only voice assistant. Written by the elevenlabs-session Edge Function; read only by the trusted voice_api functions.';

COMMENT ON COLUMN public.voice_sessions.expires_at IS
  'Hard cut-off after which the conversation_id no longer resolves to a tenant.';

-- Fast tenant lookup during tool calls and a cheap sweep target for cleanup.
CREATE INDEX IF NOT EXISTS voice_sessions_user_idx
  ON public.voice_sessions (user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS voice_sessions_expires_idx
  ON public.voice_sessions (expires_at);

ALTER TABLE public.voice_sessions ENABLE ROW LEVEL SECURITY;

-- Older copies of this file created owner SELECT/INSERT/DELETE policies.
-- Drop them all; there is no browser policy in the hardened design.
DROP POLICY IF EXISTS "voice_sessions_select_own" ON public.voice_sessions;
DROP POLICY IF EXISTS "voice_sessions_insert_own" ON public.voice_sessions;
DROP POLICY IF EXISTS "voice_sessions_delete_own" ON public.voice_sessions;

-- No browser or service-role access. The two dedicated login roles get their
-- privileges in the roles migration; the Edge Functions never use the
-- service-role key for this table.
REVOKE ALL ON public.voice_sessions FROM PUBLIC;
REVOKE ALL ON public.voice_sessions FROM anon;
REVOKE ALL ON public.voice_sessions FROM authenticated;

DO $voice_service_revoke$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    EXECUTE 'REVOKE ALL ON public.voice_sessions FROM service_role';
  END IF;
END
$voice_service_revoke$;
