-- 24_footage_resets.sql. Applied 2026-12-29. Read-only list of footage resets for the extruder line card.
-- Worked out from the stored readings each time, so the rule can be corrected later.
-- Same rule as footage-agent.ps1: footage falls 2 ft or more to about zero, or falls
-- at all by 2 ft or more across a gap longer than a minute.
-- A PLC power loss also zeroes the counter, and looks the same as a reset here.
create or replace function public.api_extruder_resets(p_token text, p_days int default 7)
returns jsonb language plpgsql security definer set search_path to 'public', 'extensions'
as $$
declare out_j jsonb;
begin
  perform _require(p_token, array['Admin','Operator']);
  with w as (
    select machine, sampled_at as at, footage_ft as ft,
           lag(footage_ft) over (partition by machine order by sampled_at) as pf,
           lag(sampled_at) over (partition by machine order by sampled_at) as pa
      from extruder_samples
     where source = 'plc' and footage_ft is not null
       and sampled_at > now() - make_interval(days => least(greatest(coalesce(p_days, 7), 1), 31))
  ), r as (
    select * from w
     where pf - ft >= 2
       and (ft <= 1 + extract(epoch from at - pa) * 50 / 60 or at - pa > interval '60 seconds')
     order by at desc limit 20
  )
  select coalesce(jsonb_agg(jsonb_build_object('Machine', machine, 'At', _jt(at),
           'LastSeen', _jt(pa), 'FootageBefore', pf, 'FootageAfter', ft) order by at desc), '[]'::jsonb)
    into out_j from r;
  return jsonb_build_object('resets', out_j);
end $$;
