-- 26_extruder_history.sql. Applied 2026-12-29.
-- Read-only history for the extruder history page. Adds one function, changes no data.
-- Averages readings into equal time steps so any range draws quickly. Footage uses the
-- highest value in each step, because averaging across a reset gives a footage that never
-- happened. Lowest and highest come from every stored reading, not from the averages, so a
-- short temperature spike is never hidden.
create or replace function public.api_extruder_history(
  p_token text, p_from timestamptz, p_to timestamptz, p_step int default 60,
  p_machine text default 'extruder_line')
returns jsonb language plpgsql security definer set search_path to 'public', 'extensions'
as $$
declare
  cols text[] := array['t35_bl1','t35_bl2','t35_bl3','t35_bl4','t35_bl5',
    't20_bl1','t20_bl2','t20_bl3','t125_bl1','t125_bl2','t125_bl3',
    'footage_ft','speed_fpm','ext35_rpm','ext20_rpm','ext125_rpm',
    'bl_psi','ext20_psi','ext125_psi','bl_melt','ext20_melt','ext125_melt'];
  c text; step int; inner_sql text := ''; row_sql text := ''; stat_sql text := '';
  rows_j jsonb; stat_j jsonb;
begin
  perform _require(p_token, array['Admin','Operator']);
  if p_from is null or p_to is null or p_to <= p_from then
    raise exception 'The end date must be after the start date';
  end if;
  if p_to - p_from > interval '32 days' then
    raise exception 'Pick a range of 31 days or less';
  end if;
  -- Never more than about 1500 steps, whatever the page asks for.
  step := greatest(coalesce(p_step, 60), 60, ceil(extract(epoch from p_to - p_from) / 1500.0)::int);

  -- Column names come only from the fixed list above.
  foreach c in array cols loop
    inner_sql := inner_sql || format(', %s(%I) as %I, min(%I) as %I, max(%I) as %I',
      case when c = 'footage_ft' then 'max' else 'avg' end, c, c, c, c || '_lo', c, c || '_hi');
    row_sql := row_sql || format(', round(%I, 1)', c);
    stat_sql := stat_sql || format(', jsonb_build_array(min(%I), max(%I))', c || '_lo', c || '_hi');
  end loop;

  execute format($q$
    with b as materialized (
      select floor(extract(epoch from sampled_at) / $4)::bigint * $4 as t %s
        from extruder_samples
       where machine = $1 and sampled_at >= $2 and sampled_at < $3
       group by 1)
    select (select coalesce(jsonb_agg(jsonb_build_array(t %s) order by t), '[]'::jsonb) from b),
           (select jsonb_build_array(%s) from b)
  $q$, inner_sql, row_sql, substr(stat_sql, 3))
  into rows_j, stat_j using p_machine, p_from, p_to, step;

  return jsonb_build_object('step', step, 'cols', to_jsonb(cols), 'rows', rows_j, 'range', stat_j);
end $$;

revoke all on function public.api_extruder_history(text, timestamptz, timestamptz, int, text) from public;
grant execute on function public.api_extruder_history(text, timestamptz, timestamptz, int, text) to anon, authenticated;
