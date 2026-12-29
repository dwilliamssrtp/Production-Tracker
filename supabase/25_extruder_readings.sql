-- 25_extruder_readings.sql. Applied 2026-12-29. Stores and returns RPM, barrel pressure and melt temperature for all
-- three extruders. The 3.5 in already had columns: ext35_rpm, bl_psi, bl_melt.
-- Adds blank columns only; no existing reading is changed. The two functions are patched in
-- place, and the whole change is refused if either is not the version this was written for.
alter table public.extruder_samples add column if not exists ext20_rpm numeric, add column if not exists ext125_rpm numeric,
  add column if not exists ext20_psi numeric, add column if not exists ext125_psi numeric,
  add column if not exists ext20_melt numeric, add column if not exists ext125_melt numeric;
alter table public.extruder_live add column if not exists ext20_rpm numeric, add column if not exists ext125_rpm numeric,
  add column if not exists ext20_psi numeric, add column if not exists ext125_psi numeric,
  add column if not exists ext20_melt numeric, add column if not exists ext125_melt numeric;

do $patch$
declare
  cols text[] := array['ext20_rpm','ext125_rpm','ext20_psi','ext125_psi','ext20_melt','ext125_melt'];
  p text := pg_get_functiondef('public.api_extruder_push(text,jsonb)'::regprocedure);
  s text := pg_get_functiondef('public.api_extruder_status(text)'::regprocedure);
  a text := E't125_bl3,\n       sampled_at';
  b text := 'nullif(item ->> ''t125_bl3'','''')::numeric,';
  c text := 's.t125_bl3,';
  d text := 't125_bl3 = excluded.t125_bl3,';
  e text := '''SpeedFpm'',  r.speed_fpm,';
  f text := 'as speed_fpm,';
begin
  if position('ext20_rpm' in p) > 0 or position('ext20_rpm' in s) > 0 then raise exception 'already applied'; end if;
  if (length(p) - length(replace(p, a, ''))) / length(a) <> 2 or (length(p) - length(replace(p, b, ''))) / length(b) <> 1
     or (length(p) - length(replace(p, c, ''))) / length(c) <> 1 or (length(p) - length(replace(p, d, ''))) / length(d) <> 1
     or (length(s) - length(replace(s, e, ''))) / length(e) <> 1 or (length(s) - length(replace(s, f, ''))) / length(f) <> 1
  then raise exception 'api_extruder_push or api_extruder_status is not the expected version'; end if;

  p := replace(p, a, 't125_bl3, ' || array_to_string(cols, ', ') || E',\n       sampled_at');
  p := replace(p, b, b || (select string_agg(format(E'\n       nullif(item ->> %L,'''')::numeric,', x), '') from unnest(cols) x));
  p := replace(p, c, c || (select string_agg(' s.' || x || ',', '') from unnest(cols) x));
  p := replace(p, d, d || (select string_agg(format(E'\n          %1$s = excluded.%1$s,', x), '') from unnest(cols) x));
  s := replace(s, f, f || (select string_agg(format(E'\n           max(%1$s) filter (where source=''plc'') as %1$s,', x), '')
                             from unnest(cols || array['ext35_rpm','bl_psi','bl_melt']) x));
  s := replace(s, e, e || E'\n      ''Extruders'', jsonb_build_object('
    || E'\n        ''3.5'',  jsonb_build_object(''Rpm'', r.ext35_rpm,  ''Psi'', r.bl_psi,     ''Melt'', r.bl_melt),'
    || E'\n        ''2.0'',  jsonb_build_object(''Rpm'', r.ext20_rpm,  ''Psi'', r.ext20_psi,  ''Melt'', r.ext20_melt),'
    || E'\n        ''1.25'', jsonb_build_object(''Rpm'', r.ext125_rpm, ''Psi'', r.ext125_psi, ''Melt'', r.ext125_melt)),');
  execute p;
  execute s;
end $patch$;
