-- 27_extruder_run.sql. Applied 2026-12-29.
-- One reel's Baseline run, worked out from the stored extruder readings. Read-only.
-- The window is the reel's own Baseline start to complete. Inside it only time with the
-- puller moving counts, so nights, breakdowns and warm-up never drag the averages.
-- "Final" is the last reading while still making pipe, not when Complete was pressed.
create or replace function public.api_extruder_run(p_token text, p_pipe_code text)
returns jsonb language plpgsql security definer set search_path to 'public', 'extensions'
as $$
declare
  pc text := trim(coalesce(p_pipe_code, ''));
  t0 timestamptz; t1 timestamptz; od_at timestamptz; out_j jsonb; others jsonb;
begin
  perform _require(p_token, array['Admin','Operator']);
  select bl_started_at, coalesce(bl_completed_at, now()) into t0, t1 from pipes where pipe_code = pc;
  if t0 is null then return jsonb_build_object('Basis', null); end if;

  -- Two reels open on the line at once would both claim the same pipe. Say so.
  select coalesce(jsonb_agg(pipe_code order by bl_started_at), '[]'::jsonb) into others
    from pipes where pipe_code <> pc and not coalesce(archived, false)
     and bl_started_at < t1 and coalesce(bl_completed_at, now()) > t0;

  with s as (
    select sampled_at as at, footage_ft as ft, speed_fpm, coalesce(speed_fpm, 0) >= 0.5 as run,
           ext35_rpm, ext20_rpm, ext125_rpm, bl_psi, ext20_psi, ext125_psi, bl_melt, ext20_melt, ext125_melt,
           lag(footage_ft) over w as pf, lag(sampled_at) over w as pa, lead(sampled_at) over w as na
      from extruder_samples
     where machine = 'extruder_line' and source = 'plc' and sampled_at between t0 and t1
    window w as (order by sampled_at)
  ), d as materialized (
    select *, extract(epoch from na - at) as gap,
           case when na - at <= interval '120 seconds' then extract(epoch from na - at) else 0 end as dt,
           -- Same reset rule as api_extruder_resets.
           coalesce(pf - ft >= 2 and (ft <= 1 + extract(epoch from at - pa) * 50 / 60 or at - pa > interval '60 seconds'), false) as reset
      from s
  ), b as (
    select min(at) filter (where run) as a, max(at) filter (where run) as z from d
  ), v as (
    select k, sum(x * dt) / nullif(sum(dt) filter (where x is not null), 0) as av, min(x) as lo, max(x) as hi,
           (array_agg(x order by at desc) filter (where x is not null))[1] as fin
      from d cross join lateral (values ('ext35_rpm', ext35_rpm), ('ext20_rpm', ext20_rpm), ('ext125_rpm', ext125_rpm),
             ('bl_psi', bl_psi), ('ext20_psi', ext20_psi), ('ext125_psi', ext125_psi),
             ('bl_melt', bl_melt), ('ext20_melt', ext20_melt), ('ext125_melt', ext125_melt), ('speed_fpm', speed_fpm)) as c(k, x)
     where run group by k
  ), m as (
    select distinct date_trunc('minute', at) as mi from d where run
  ), t as (
    select k, avg(x) as av, min(x) as lo, max(x) as hi, (array_agg(x order by sampled_at desc) filter (where x is not null))[1] as fin
      from extruder_samples e join m on m.mi = date_trunc('minute', e.sampled_at)
      cross join lateral (values ('t35_bl1', t35_bl1), ('t35_bl2', t35_bl2), ('t35_bl3', t35_bl3), ('t35_bl4', t35_bl4), ('t35_bl5', t35_bl5),
             ('t20_bl1', t20_bl1), ('t20_bl2', t20_bl2), ('t20_bl3', t20_bl3),
             ('t125_bl1', t125_bl1), ('t125_bl2', t125_bl2), ('t125_bl3', t125_bl3)) as c(k, x)
     where e.machine = 'extruder_line' and e.source = 'panel' and e.sampled_at between t0 and t1
     group by k
  )
  select jsonb_build_object('Basis', case when b.a is not null then 'plc' end,
      'FirstRun', _jt(b.a), 'LastRun', _jt(b.z), 'Others', others,
      'FootageFt', (select round(sum(case when pf is null or ft is null then 0 when reset then ft else ft - pf end), 1) from d),
      'RunMin',    (select round(sum(dt) / 60) from d where run),
      'StopMin',   (select round(coalesce(sum(dt), 0) / 60) from d where not run and at > b.a and at < b.z),
      'NoDataMin', (select round(coalesce(sum(gap), 0) / 60) from d where dt = 0 and at >= b.a and at < b.z),
      'Resets',    (select coalesce(jsonb_agg(jsonb_build_object('At', _jt(at), 'Ft', pf) order by at), '[]'::jsonb) from d where reset),
      'Values',    (select jsonb_object_agg(k, jsonb_build_array(round(av::numeric, 1), round(lo, 1), round(hi, 1), round(fin, 1)))
                      from (select * from v union all select * from t) q))
    into out_j from b;
  if out_j->>'Basis' = 'plc' then return out_j; end if;

  -- Before the PLC was connected there is no telling when pipe was moving. The last OD an
  -- operator logged is a moment it certainly was, so that gives the final barrel temps.
  select max(ts) into od_at from readings
   where pipe_code = pc and section = 'Baseline' and type = 'OD' and coalesce(void_status, '') <> 'Void';
  select jsonb_build_object('Basis', 'last_od', 'LastRun', _jt(sampled_at), 'Others', others, 'Values', (
      select jsonb_object_agg(k, jsonb_build_array(null, null, null, round(x, 1)))
        from (values ('t35_bl1', t35_bl1), ('t35_bl2', t35_bl2), ('t35_bl3', t35_bl3), ('t35_bl4', t35_bl4), ('t35_bl5', t35_bl5),
             ('t20_bl1', t20_bl1), ('t20_bl2', t20_bl2), ('t20_bl3', t20_bl3),
             ('t125_bl1', t125_bl1), ('t125_bl2', t125_bl2), ('t125_bl3', t125_bl3)) as c(k, x)))
    into out_j from extruder_samples
   where machine = 'extruder_line' and source = 'panel' and sampled_at between od_at - interval '10 minutes' and od_at
   order by sampled_at desc limit 1;
  return coalesce(out_j, jsonb_build_object('Basis', null));
end $$;

revoke all on function public.api_extruder_run(text, text) from public;
grant execute on function public.api_extruder_run(text, text) to anon, authenticated;
