-- SRTP Production Tracker — Coverline thickness checks never carry a computed ID
-- Run after 19_revoke_internal_helpers.sql. Idempotent.
--
-- The bore is set at Baseline. Coverline extrudes a cover over already-finished pipe, so
-- the pipe's ID at Coverline IS the Baseline ID, always — nothing Coverline does can move
-- it. OD and wall thickness DO change at Coverline (that is the cover going on), so both
-- are still measured and still stored.
--
-- What was wrong was the arithmetic: computed_id = od - 2 x avg wall treats the measured
-- wall as the bore wall. At Coverline the measured wall is the cover, so the result is not
-- the pipe's ID and is not any other useful dimension either. It was being stored and
-- shown as "Computed ID" on Coverline checks.
--
-- Now: computed_id is null for any check whose section is Coverline. Avg wall and ovality
-- are unchanged — those are real measurements of the cover. The front end hides the
-- computed-ID tile, table column and report row for Coverline to match.
--
-- Rows already stored keep whatever computed_id they were given; this only changes what
-- new checks record. The front end no longer displays it for Coverline either way.

create or replace function api_add_thickness_check(
  p_token text, p_pipe_code text, p_section text, p_position text,
  p_operator text, p_timestamp timestamptz, p_od numeric, p_points numeric[], p_layer text default '')
returns jsonb
language plpgsql volatile security definer set search_path = public, extensions
as $$
declare
  pc    text := trim(coalesce(p_pipe_code, ''));
  pts   numeric[] := coalesce(p_points, '{}');
  lyr   text := coalesce(p_layer, '');
  avg_t numeric;
  new_c thickness_checks;
begin
  perform _require(p_token, array['Admin','Operator']);
  if not exists (select 1 from pipes where pipe_code = pc) then raise exception 'Reel not found: %', pc; end if;

  select avg(x) into avg_t from unnest(pts) x where x is not null;

  insert into thickness_checks (pipe_code, section, position, layer, ts, operator, od, points,
                                avg_thickness, computed_id, ovality)
  values (pc, p_section, coalesce(p_position,''), lyr, coalesce(p_timestamp, now()),
          coalesce(p_operator,''), p_od, pts,
          round(avg_t, 4),
          -- ID = OD - 2 x average wall, and only where the average IS the bore wall:
          --   * not for one layer of a two-layer baseline wall — the average of one layer
          --     says nothing about the bore, so an ID from it would be confidently wrong;
          --   * not at Coverline at all — the wall measured there is the cover over
          --     finished pipe, and the ID is the Baseline ID by definition.
          -- liveThicknessCalc in the front end applies the same rule, so what the operator
          -- sees while typing matches what gets stored.
          case when p_od is null or avg_t is null
                 or lyr not in ('', 'Full wall')
                 or p_section = 'Coverline'
               then null else round(p_od - 2*avg_t, 4) end,
          (select round(max(x) - min(x), 4) from unnest(pts) x where x is not null))
  returning * into new_c;

  perform _touch_pipe(pc);
  return _with_pipe(p_token, pc, _thickness_json(new_c));
end;
$$;

grant execute on function api_add_thickness_check(text,text,text,text,text,timestamptz,numeric,numeric[],text) to anon, authenticated;

-- Verify. Expect overloads 1, anon_can_call true, has_coverline_rule true.
select
  (select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname='api_add_thickness_check')         as overloads,
  (select has_function_privilege('anon', p.oid, 'execute') from pg_proc p
    join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname='api_add_thickness_check')         as anon_can_call,
  (select pg_get_functiondef(p.oid) like '%p_section = ''Coverline''%' from pg_proc p
    join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname='api_add_thickness_check')         as has_coverline_rule;

-- ---------------------------------------------------------------------------
-- Re-harden. REQUIRED, not optional.
-- ---------------------------------------------------------------------------
-- CREATE OR REPLACE FUNCTION drops any setting the new definition doesn't restate, so
-- replacing a function silently un-pins its search_path. Same loop as 06_harden.sql;
-- every migration that replaces a function ends with it.
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as fn
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c
                      where c = 'search_path=public, extensions')
  loop
    execute format('alter function %s set search_path = public, extensions', r.fn);
  end loop;
end $$;

do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as fn
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname like '\_%'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', r.fn);
  end loop;
end $$;

-- Expect both 0.
select
  (select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public'
      and not exists (select 1 from unnest(coalesce(p.proconfig,'{}')) c
                      where c='search_path=public, extensions'))   as wrong_search_path,
  (select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname like '\_%'
      and (has_function_privilege('anon', p.oid, 'execute')
        or has_function_privilege('authenticated', p.oid, 'execute'))) as internal_exposed;
