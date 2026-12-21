-- 19_revoke_internal_helpers.sql
--
-- Takes the underscore-prefixed helper functions off the public API surface.
--
-- WHY
-- PostgREST publishes EVERY function in `public` at /rest/v1/rpc/<name>, and Postgres
-- grants EXECUTE to PUBLIC by default. So the internal helpers -- the ones called only
-- from inside other functions -- were reachable from any browser holding the publishable
-- key, and that key ships inside index.html by design.
--
-- Unlike every api_ function, these take no p_token. There was no session check to fail.
-- Three of them are SECURITY DEFINER, so they ran with owner rights and went straight
-- past row-level security:
--
--   _scale_segments(pc, p_section)        -- scale segments for any reel code, no sign-in
--   _scale_segments_live(pc, p_section)   -- same, live feed
--   _scale_snapshot(...)                  -- reads AND writes a snapshot row
--
-- The other four are SECURITY INVOKER, so RLS (enabled, no policies) already returned
-- nothing to anon. They are revoked anyway: nothing outside the database should be able
-- to reach them, and relying on "RLS happens to stop it" is one schema change away from
-- being wrong.
--
-- The grant must come off PUBLIC, not just anon. Revoking from anon while the PUBLIC
-- grant stands changes nothing -- the role still holds the privilege through PUBLIC.
--
-- NOTHING BREAKS
-- The api_ functions that call these are SECURITY DEFINER and execute as their owner,
-- which keeps EXECUTE. No client code calls them: index.html goes through api_* only.

REVOKE ALL ON FUNCTION public._scale_segments(text, text)                   FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._scale_segments_live(text, text)              FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._scale_snapshot(text, text, text, text, text) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public._braider_is_scheduled(text)                   FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._scale_cycles(text, timestamptz, timestamptz, numeric, numeric, integer, integer, numeric)
                                                                            FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._scale_event_json(public.reel_scale_events)   FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._scale_stamp(public.work_orders, text)        FROM PUBLIC, anon, authenticated;

-- Verify (expect anon_exec = f, auth_exec = f on all seven):
--
--   select p.oid::regprocedure::text as sig,
--          has_function_privilege('anon', p.oid, 'EXECUTE')          as anon_exec,
--          has_function_privilege('authenticated', p.oid, 'EXECUTE') as auth_exec
--   from pg_proc p join pg_namespace n on n.oid = p.pronamespace
--   where n.nspname = 'public' and p.proname like '\_%'
--   order by 1;
