-- 14_scales.sql  -- floor scale capture (2026-12-01)
--
-- Weight arrives from a PowerShell agent on the factory laptop over outbound
-- HTTPS. The agent is deliberately dumb: read serial, parse, median a window,
-- post. Everything clever (gaylord segmentation, lb/ft, peaks) happens here,
-- because this is the half that can be fixed without walking to the floor.
--
-- Security model, unchanged from the rest of the tracker: RLS on, zero
-- policies, api_* SECURITY DEFINER functions are the entire boundary.
-- search_path is pinned to public, extensions (pgcrypto lives in extensions).

-- ---------------------------------------------------------------- scales --
-- One row per physical indicator. Keys match extruder_runs' rpm columns
-- (backer/bond/liner) so weight and RPM can be lined up per extruder.
create table if not exists public.scales (
  key         text primary key,
  label       text not null default '',
  section     text not null default 'Baseline',
  unit        text not null default 'lb',
  active      boolean not null default true,     -- physically installed
  sort_order  integer not null default 0,
  notes       text not null default ''
);

insert into public.scales (key, label, section, sort_order) values
  ('backer',    'Baseline - backer',    'Baseline',  10),
  ('bond',      'Baseline - bond',      'Baseline',  20),
  ('liner',     'Baseline - liner',     'Baseline',  30),
  ('coverline', 'Coverline',            'Coverline', 40)
on conflict (key) do nothing;

-- Only one scale is wired as of 2026-12-01 and the others are not installed.
update public.scales set active = false where key in ('bond','liner','coverline');

-- --------------------------------------------------------------- devices --
-- The factory laptop authenticates with a device key, NOT a user login. That
-- machine is physically exposed, so the worst a stolen key buys is fake
-- weights - it cannot read or write anything else.
create table if not exists public.scale_devices (
  id          uuid primary key default gen_random_uuid(),
  name        text not null default '',
  key_hash    text not null,
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  created_by  text not null default '',
  last_seen   timestamptz
);

-- ------------------------------------------------------------------ live --
-- Exactly one row per scale, updated in place. This is what an OD reading
-- stamps from, so the read stays O(1) no matter how much history accumulates.
create table if not exists public.scale_live (
  scale_key    text primary key references public.scales(key) on delete cascade,
  lb           numeric,
  stable       boolean not null default false,
  net          boolean not null default false,
  spread_lb    numeric,          -- max-min across the agent's window
  n_frames     integer,
  sampled_at   timestamptz not null,
  received_at  timestamptz not null default now(),
  device_id    uuid references public.scale_devices(id) on delete set null
);

-- --------------------------------------------------------------- history --
-- Appended on meaningful change plus heartbeat (~2/min idle). Gaylord
-- segmentation reads from here: a jump UP is a new load, the settled peak
-- after it is the full gaylord, the last settled value before the drop is
-- what was left, and peak-minus-final is what the extruder ate.
create table if not exists public.scale_samples (
  id           bigserial primary key,
  scale_key    text not null references public.scales(key) on delete cascade,
  lb           numeric not null,
  stable       boolean not null default false,
  net          boolean not null default false,
  spread_lb    numeric,
  n_frames     integer,
  sampled_at   timestamptz not null,
  received_at  timestamptz not null default now(),
  device_id    uuid references public.scale_devices(id) on delete set null
);

create index if not exists scale_samples_key_time
  on public.scale_samples (scale_key, sampled_at desc);

-- ------------------------------------------------------ reading stamping --
-- Shape: {"backer": {"lb": 1104.6, "age_s": 2.4, "stable": true, "material": "..."}}
-- A scale whose weight was too old records age_s and a null lb, never a stale
-- number: a frozen weight reads as 0.000 lb/ft, which looks like a measurement
-- rather than a fault.
alter table public.readings
  add column if not exists scale_weights jsonb not null default '{}'::jsonb;

-- How old a weight may be before it is recorded as absent.
insert into public.settings (key, value)
values ('scale_stale_seconds', '180')
on conflict (key) do nothing;

-- RLS on, no policies: nothing is directly readable or writable.
alter table public.scales        enable row level security;
alter table public.scale_devices enable row level security;
alter table public.scale_live    enable row level security;
alter table public.scale_samples enable row level security;

-- ---------------------------------------------------------------------------
-- APPLIED 2026-12-01 as these named migrations on mkgbaprutwznmvegpqak:
--   scales_schema                  (the DDL above)
--   scales_rpc_and_stamp           _scale_stamp(), _reading_json() + ScaleWeights
--   readings_stamp_scale_weights   api_add_readings() stamps OD rows
--   scales_push_status_device      api_scale_push / api_scale_status /
--                                  api_create_scale_device
--
-- The live database is the source of truth, as it is for every other migration
-- in this folder. Pull a current definition with pg_get_functiondef() rather
-- than trusting a copy here. Supabase's migration history has the full text of
-- each of the four above.
--
-- Verified when applied:
--   push accepted a known scale, rejected an inactive one and an unknown one
--   a fresh weight stamped with lb + age_s + stable + material
--   a weight aged past scale_stale_seconds stamped lb = NULL, stale = true
--     (NOT the last known number - that is the whole point)
--   a scale switched off for a work order produced no key at all
--   every api_* and _* function still has search_path pinned
-- ---------------------------------------------------------------------------
