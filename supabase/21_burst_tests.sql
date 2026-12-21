-- SRTP Production Tracker — digital burst test report (replaces paper QF-057)
--
-- Applied to the LIVE project mkgbaprutwznmvegpqak on 2026-12-16.
-- This file IS complete and can be re-run as-is.
--
-- WHY THE RECORD IS KEYED ON THE BRAID LOT, NOT THE REEL
-- A burst test qualifies a *braid material lot*, not a length of pipe. One test can cover
-- a lot that several work orders and many reels were built from, and a lot can be tested
-- with no reel in hand at all. So braid_lot is the identifying field; work_order_code,
-- pipe_code and reel_no are optional provenance for the sample that was destroyed.
--
-- WHY THE VERDICT IS COMPUTED HERE AND NOT IN THE BROWSER
-- computed_verdict is the database's own reading of the numbers. The Quality rep's own
-- pass/fail lands in `verdict`, separately, and the two are kept side by side forever: a
-- rep signing Pass over a computed Fail is a legitimate, documented act (API 15S lets the
-- authorised representative judge), but it must be *visible*, not silent. If the browser
-- computed the verdict, a stale build or a hand-edited field could make them agree when
-- they do not.

create table if not exists burst_tests (
  id                uuid primary key default gen_random_uuid(),

  -- identity
  braid_lot         text not null,
  part_number       text not null default '',
  date_code         text not null default '',
  test_date         date,
  customer          text not null default '',
  application       text not null default '',
  sales_order       text not null default '',
  run_mo            text not null default '',
  reel_no           text not null default '',

  -- optional provenance
  work_order_code   text,
  pipe_code         text,
  design_id         uuid,            -- public.designs(id) in the Pricing Tool; see note below
  design_name       text not null default '',

  -- limits, and where they came from
  limit_source      text not null default 'Typed',   -- Design | Typed
  limit_rule        text not null default '',        -- '1.5 x MAOP', 'FAT 1.84 x MAOP (TN)', ...
  maop_psi          numeric,
  min_burst_psi     numeric,
  max_op_temp       numeric,
  max_op_temp_unit  text not null default 'F',
  max_elong_od_pct  numeric,
  max_elong_long_pct numeric,

  -- test conditions
  end_condition     text not null default '',        -- Free | Restrained
  sample_length     text not null default '',
  condition_time_hr numeric,
  condition_temp_f  numeric,
  ref_dia_0         numeric,
  ref_dia_maop      numeric,
  ref_len_0         numeric,
  ref_len_maop      numeric,

  -- result
  max_burst_psi     numeric,
  time_to_failure   text not null default '',
  failure_mode      text not null default '',
  failure_location  text not null default '',
  comments          text not null default '',
  operator          text not null default '',

  -- data logger import
  logger_filename   text not null default '',
  logger_device     text not null default '',
  logger_serial     text not null default '',
  logger_samples    integer,
  logger_interval_s numeric,
  logger_started_at timestamptz,
  logger_burst_at   timestamptz,
  logger_cycles     integer,
  logger_series     jsonb,                           -- [[iso, psi], ...] verbatim

  -- verdicts
  computed_verdict  text not null default '',        -- Pass | Fail | '' (no limit to judge against)
  computed_reason   text not null default '',
  verdict           text not null default '',        -- the rep's own selection
  verdict_notes     text not null default '',
  signed_by         text not null default '',
  signed_role       text not null default '',
  signed_at         timestamptz,

  created_at        timestamptz not null default now(),
  created_by        text not null default '',
  updated_at        timestamptz not null default now(),
  updated_by        text not null default ''
);

-- design_id is deliberately NOT a foreign key. `designs` belongs to the Pricing Tool in
-- this same project; a hard reference would make deleting an old design fail because a
-- years-old test certificate still points at it. The name is copied in alongside so the
-- record still reads correctly if the design is ever removed.

comment on table burst_tests is
  'Digital QF-057 burst test. Keyed on the braid material lot the test qualifies; work order, reel and design are optional provenance for the destroyed sample.';
comment on column burst_tests.computed_verdict is
  'The database''''s own reading of the numbers. The Quality rep''''s selection lands in verdict; the two are kept side by side so an override is visible.';

create index if not exists burst_tests_lot_idx   on burst_tests (lower(braid_lot));
create index if not exists burst_tests_pipe_idx  on burst_tests (pipe_code);
create index if not exists burst_tests_wo_idx    on burst_tests (work_order_code);
create index if not exists burst_tests_date_idx  on burst_tests (test_date desc nulls last);

alter table burst_tests enable row level security;   -- no policies: api_ functions only

-- ------------------------------------------------------------------ the Quality role
-- A new role is denied everywhere by default: every _require spells out the roles it
-- accepts. That is the safe direction, so Quality is opened up one function at a time
-- rather than by widening a wildcard.
alter table accounts drop constraint if exists accounts_role_check;
alter table accounts add constraint accounts_role_check
  check (role = any (array['Admin'::text, 'Operator'::text, 'Quality'::text]));

create or replace function api_ping(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public, extensions
as $$
begin
  perform _require(p_token, array['Admin','Operator','Quality']);
  return jsonb_build_object('ok', true, 'time', now(), 'build', 'supabase-1');
end;
$$;

create or replace function api_change_password(p_token text, p_old text, p_new text)
returns jsonb language plpgsql security definer set search_path = public, extensions
as $$
declare
  acct accounts;
  cur  accounts;
begin
  acct := _require(p_token, array['Admin','Operator','Quality']);
  select * into cur from accounts where id = acct.id;

  if coalesce(cur.password_hash, '') = '' then
    raise exception 'This login has no password to change';
  end if;
  if cur.password_hash <> crypt(coalesce(p_old, ''), cur.password_hash) then
    raise exception 'Current password is incorrect';
  end if;
  if length(coalesce(p_new, '')) < 6 then
    raise exception 'New password must be at least 6 characters';
  end if;

  update accounts set password_hash = crypt(p_new, gen_salt('bf')) where id = acct.id;
  return jsonb_build_object('ok', true);
end;
$$;

create or replace function api_create_account(p_token text, p_username text, p_name text, p_role text, p_password text)
returns jsonb language plpgsql security definer set search_path = public, extensions
as $$
declare
  acct accounts;
begin
  acct := _require(p_token, array['Admin']);
  if trim(coalesce(p_username, '')) = '' then raise exception 'Username is required'; end if;
  if length(coalesce(p_password, '')) < 6 then raise exception 'Password must be at least 6 characters'; end if;
  if p_role not in ('Admin','Operator','Quality') then raise exception 'Unknown role: %', p_role; end if;
  if exists (select 1 from accounts where lower(username) = lower(trim(p_username))) then
    raise exception 'That username is already taken';
  end if;

  insert into accounts (username, name, role, password_hash, created_by)
  values (trim(p_username), coalesce(nullif(trim(coalesce(p_name,'')), ''), trim(p_username)),
          p_role, crypt(p_password, gen_salt('bf')), acct.username);

  return api_list_accounts(p_token);
end;
$$;

create or replace function api_update_account(p_token text, p_account_id uuid, p_name text, p_role text)
returns jsonb language plpgsql security definer set search_path = public, extensions
as $$
declare
  target accounts;
begin
  perform _require(p_token, array['Admin']);
  select * into target from accounts where id = p_account_id;
  if target.id is null or target.username = '(qr-scan)' then raise exception 'Unknown account'; end if;

  if p_role is not null then
    if p_role not in ('Admin','Operator','Quality') then raise exception 'Unknown role: %', p_role; end if;
    if target.role = 'Admin' and p_role <> 'Admin' then perform _assert_not_last_admin(target.id); end if;
  end if;

  update accounts
     set name = coalesce(p_name, name),
         role = coalesce(p_role, role)
   where id = p_account_id;

  return api_list_accounts(p_token);
end;
$$;

-- Quality needs to reach a reel to pre-fill a test from its tag, and the app's heartbeat
-- must answer for it or the header reads "offline" the whole shift. Nothing else on the
-- operator surface is opened up: every write still refuses a Quality token.
create or replace function api_pulse(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public, extensions
as $$
begin
  perform _require(p_token, array['Admin','Operator','Quality']);
  return jsonb_build_object(
    'v', coalesce(extract(epoch from (select max(last_updated) from pipes)), 0),
    'n', (select count(*) from pipes),
    'w', (select count(*) from work_orders where not archived));
end;
$$;

-- ------------------------------------------------------------------ verdict
-- Elongation is a percentage of the zero-pressure reference, so a zero or missing
-- reference means "not measured", not "infinite growth" — those return null and are
-- reported as not checked rather than silently passing.
create or replace function _burst_elong_pct(p_zero numeric, p_at_maop numeric)
returns numeric language sql immutable as $$
  select case when p_zero is null or p_at_maop is null or p_zero = 0 then null
              else (p_at_maop - p_zero) / p_zero * 100 end;
$$;

create or replace function _burst_verdict(t burst_tests, out verdict text, out reason text)
language plpgsql immutable as $$
declare
  dia_pct  numeric := _burst_elong_pct(t.ref_dia_0, t.ref_dia_maop);
  long_pct numeric := _burst_elong_pct(t.ref_len_0, t.ref_len_maop);
  fails    text[]  := '{}';
  checks   text[]  := '{}';
begin
  if t.min_burst_psi is null or t.max_burst_psi is null then
    verdict := '';
    reason  := 'No verdict computed: ' ||
      case when t.min_burst_psi is null then 'no minimum burst on record'
           else 'no burst pressure recorded' end;
    return;
  end if;

  if t.max_burst_psi < t.min_burst_psi then
    fails := fails || format('burst %s psi is below the %s psi minimum',
                             round(t.max_burst_psi, 1), round(t.min_burst_psi, 1));
  else
    checks := checks || format('burst %s psi meets the %s psi minimum',
                               round(t.max_burst_psi, 1), round(t.min_burst_psi, 1));
  end if;

  if dia_pct is null then
    checks := checks || 'OD elongation not measured';
  elsif t.max_elong_od_pct is not null and dia_pct > t.max_elong_od_pct then
    fails := fails || format('OD elongation %s%% exceeds %s%%',
                             round(dia_pct, 2), round(t.max_elong_od_pct, 2));
  else
    checks := checks || format('OD elongation %s%%', round(dia_pct, 2));
  end if;

  if long_pct is null then
    checks := checks || 'longitudinal elongation not measured';
  elsif t.max_elong_long_pct is not null and long_pct > t.max_elong_long_pct then
    fails := fails || format('longitudinal elongation %s%% exceeds %s%%',
                             round(long_pct, 2), round(t.max_elong_long_pct, 2));
  else
    checks := checks || format('longitudinal elongation %s%%', round(long_pct, 2));
  end if;

  if array_length(fails, 1) > 0 then
    verdict := 'Fail';
    reason  := array_to_string(fails, '; ');
  else
    verdict := 'Pass';
    reason  := array_to_string(checks, '; ');
  end if;
end;
$$;

-- jsonb_build_object takes at most 100 arguments, and this record has more than fifty
-- fields, so it is built in two halves and merged. Splitting it is not cosmetic: one
-- object with every pair fails at runtime, not at creation.
create or replace function _burst_json(t burst_tests)
returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', t.id,
    'braidLot', _js(t.braid_lot), 'partNumber', _js(t.part_number), 'dateCode', _js(t.date_code),
    'testDate', to_char(t.test_date, 'YYYY-MM-DD'),
    'customer', _js(t.customer), 'application', _js(t.application),
    'salesOrder', _js(t.sales_order), 'runMo', _js(t.run_mo), 'reelNo', _js(t.reel_no),
    'workOrderCode', _js(t.work_order_code), 'pipeCode', _js(t.pipe_code),
    'designId', t.design_id, 'designName', _js(t.design_name),
    'limitSource', _js(t.limit_source), 'limitRule', _js(t.limit_rule),
    'maopPsi', _jn(t.maop_psi), 'minBurstPsi', _jn(t.min_burst_psi),
    'maxOpTemp', _jn(t.max_op_temp), 'maxOpTempUnit', _js(t.max_op_temp_unit),
    'maxElongOdPct', _jn(t.max_elong_od_pct), 'maxElongLongPct', _jn(t.max_elong_long_pct),
    'endCondition', _js(t.end_condition), 'sampleLength', _js(t.sample_length),
    'conditionTimeHr', _jn(t.condition_time_hr), 'conditionTempF', _jn(t.condition_temp_f),
    'refDia0', _jn(t.ref_dia_0), 'refDiaMaop', _jn(t.ref_dia_maop),
    'refLen0', _jn(t.ref_len_0), 'refLenMaop', _jn(t.ref_len_maop))
  ||
  jsonb_build_object(
    'diaElongPct',  _jn(round(_burst_elong_pct(t.ref_dia_0, t.ref_dia_maop), 3)),
    'longElongPct', _jn(round(_burst_elong_pct(t.ref_len_0, t.ref_len_maop), 3)),
    'maxBurstPsi', _jn(t.max_burst_psi), 'timeToFailure', _js(t.time_to_failure),
    'failureMode', _js(t.failure_mode), 'failureLocation', _js(t.failure_location),
    'comments', _js(t.comments), 'operator', _js(t.operator),
    'loggerFilename', _js(t.logger_filename), 'loggerDevice', _js(t.logger_device),
    'loggerSerial', _js(t.logger_serial), 'loggerSamples', t.logger_samples,
    'loggerIntervalS', _jn(t.logger_interval_s),
    'loggerStartedAt', _jt(t.logger_started_at), 'loggerBurstAt', _jt(t.logger_burst_at),
    'loggerCycles', t.logger_cycles,
    'hasSeries', (t.logger_series is not null),
    'computedVerdict', _js(t.computed_verdict), 'computedReason', _js(t.computed_reason),
    'verdict', _js(t.verdict), 'verdictNotes', _js(t.verdict_notes),
    'signedBy', _js(t.signed_by), 'signedRole', _js(t.signed_role), 'signedAt', _jt(t.signed_at),
    'createdAt', _jt(t.created_at), 'createdBy', _js(t.created_by),
    'updatedAt', _jt(t.updated_at), 'updatedBy', _js(t.updated_by))
$$;

-- ------------------------------------------------------------------ read
create or replace function api_list_burst_tests(
  p_token text, p_braid_lot text default null, p_pipe_code text default null,
  p_work_order_code text default null, p_id uuid default null, p_limit integer default 50)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions
as $$
declare lim integer := least(greatest(coalesce(p_limit, 50), 1), 500);
begin
  perform _require(p_token, array['Admin','Operator','Quality']);
  return jsonb_build_object('tests', coalesce((
    select jsonb_agg(_burst_json(t) order by t.test_date desc nulls last, t.created_at desc)
    from (
      select * from burst_tests b
      where (p_id is null              or b.id = p_id)
        and (p_braid_lot is null       or lower(b.braid_lot) = lower(trim(p_braid_lot)))
        and (p_pipe_code is null       or b.pipe_code = p_pipe_code)
        and (p_work_order_code is null or b.work_order_code = p_work_order_code)
      order by b.test_date desc nulls last, b.created_at desc
      limit lim
    ) t), '[]'::jsonb));
end;
$$;

-- The pressure trace is big and only the chart wants it, so it is fetched on its own
-- rather than riding along with every list.
create or replace function api_get_burst_series(p_token text, p_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions
as $$
declare s jsonb;
begin
  perform _require(p_token, array['Admin','Operator','Quality']);
  select logger_series into s from burst_tests where id = p_id;
  return jsonb_build_object('series', coalesce(s, '[]'::jsonb));
end;
$$;

-- ------------------------------------------------------------------ write
-- One jsonb payload rather than fifty arguments, for the same reason wo_recipes stores
-- `spec` verbatim: a field added to the form must not require a signature change here.
-- Unknown keys are ignored, so an older app build keeps working against a newer schema.
create or replace function api_save_burst_test(p_token text, p_id uuid, p_data jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = public, extensions
as $$
declare
  acct  accounts;
  who   text;
  d     jsonb := coalesce(p_data, '{}'::jsonb);
  lot   text  := trim(coalesce(d->>'braidLot', ''));
  cur   burst_tests;
  t     burst_tests;
  v     record;
begin
  acct := _require(p_token, array['Admin','Operator','Quality']);
  who  := coalesce(acct.name, acct.username);

  if lot = '' then raise exception 'Braid lot # is required — it is what the test qualifies'; end if;

  if p_id is not null then
    select * into cur from burst_tests where id = p_id;
    if cur.id is null then raise exception 'Unknown burst test'; end if;
    -- A signed certificate is evidence. Correcting one means withdrawing the signature
    -- first, which is an Admin act and leaves the old signature in the record.
    if cur.signed_at is not null then
      raise exception 'This test is signed by % and cannot be edited — withdraw the signature first', cur.signed_by;
    end if;
  end if;

  insert into burst_tests as b (
    id, braid_lot, part_number, date_code, test_date, customer, application,
    sales_order, run_mo, reel_no, work_order_code, pipe_code, design_id, design_name,
    limit_source, limit_rule, maop_psi, min_burst_psi, max_op_temp, max_op_temp_unit,
    max_elong_od_pct, max_elong_long_pct, end_condition, sample_length, condition_time_hr,
    condition_temp_f, ref_dia_0, ref_dia_maop, ref_len_0, ref_len_maop,
    max_burst_psi, time_to_failure, failure_mode, failure_location, comments, operator,
    logger_filename, logger_device, logger_serial, logger_samples, logger_interval_s,
    logger_started_at, logger_burst_at, logger_cycles, logger_series,
    created_by, updated_by)
  values (
    coalesce(p_id, gen_random_uuid()), lot,
    coalesce(d->>'partNumber',''), coalesce(d->>'dateCode',''),
    nullif(d->>'testDate','')::date,
    coalesce(d->>'customer',''), coalesce(d->>'application',''),
    coalesce(d->>'salesOrder',''), coalesce(d->>'runMo',''), coalesce(d->>'reelNo',''),
    nullif(d->>'workOrderCode',''), nullif(d->>'pipeCode',''),
    nullif(d->>'designId','')::uuid, coalesce(d->>'designName',''),
    coalesce(nullif(d->>'limitSource',''),'Typed'), coalesce(d->>'limitRule',''),
    nullif(d->>'maopPsi','')::numeric, nullif(d->>'minBurstPsi','')::numeric,
    nullif(d->>'maxOpTemp','')::numeric, coalesce(nullif(d->>'maxOpTempUnit',''),'F'),
    nullif(d->>'maxElongOdPct','')::numeric, nullif(d->>'maxElongLongPct','')::numeric,
    coalesce(d->>'endCondition',''), coalesce(d->>'sampleLength',''),
    nullif(d->>'conditionTimeHr','')::numeric, nullif(d->>'conditionTempF','')::numeric,
    nullif(d->>'refDia0','')::numeric, nullif(d->>'refDiaMaop','')::numeric,
    nullif(d->>'refLen0','')::numeric, nullif(d->>'refLenMaop','')::numeric,
    nullif(d->>'maxBurstPsi','')::numeric, coalesce(d->>'timeToFailure',''),
    coalesce(d->>'failureMode',''), coalesce(d->>'failureLocation',''),
    coalesce(d->>'comments',''), coalesce(d->>'operator',''),
    coalesce(d->>'loggerFilename',''), coalesce(d->>'loggerDevice',''),
    coalesce(d->>'loggerSerial',''), nullif(d->>'loggerSamples','')::integer,
    nullif(d->>'loggerIntervalS','')::numeric,
    nullif(d->>'loggerStartedAt','')::timestamptz, nullif(d->>'loggerBurstAt','')::timestamptz,
    nullif(d->>'loggerCycles','')::integer,
    case when d ? 'loggerSeries' then d->'loggerSeries' else null end,
    who, who)
  on conflict (id) do update set
    braid_lot = excluded.braid_lot, part_number = excluded.part_number,
    date_code = excluded.date_code, test_date = excluded.test_date,
    customer = excluded.customer, application = excluded.application,
    sales_order = excluded.sales_order, run_mo = excluded.run_mo, reel_no = excluded.reel_no,
    work_order_code = excluded.work_order_code, pipe_code = excluded.pipe_code,
    design_id = excluded.design_id, design_name = excluded.design_name,
    limit_source = excluded.limit_source, limit_rule = excluded.limit_rule,
    maop_psi = excluded.maop_psi, min_burst_psi = excluded.min_burst_psi,
    max_op_temp = excluded.max_op_temp, max_op_temp_unit = excluded.max_op_temp_unit,
    max_elong_od_pct = excluded.max_elong_od_pct, max_elong_long_pct = excluded.max_elong_long_pct,
    end_condition = excluded.end_condition, sample_length = excluded.sample_length,
    condition_time_hr = excluded.condition_time_hr, condition_temp_f = excluded.condition_temp_f,
    ref_dia_0 = excluded.ref_dia_0, ref_dia_maop = excluded.ref_dia_maop,
    ref_len_0 = excluded.ref_len_0, ref_len_maop = excluded.ref_len_maop,
    max_burst_psi = excluded.max_burst_psi, time_to_failure = excluded.time_to_failure,
    failure_mode = excluded.failure_mode, failure_location = excluded.failure_location,
    comments = excluded.comments, operator = excluded.operator,
    logger_filename = excluded.logger_filename, logger_device = excluded.logger_device,
    logger_serial = excluded.logger_serial, logger_samples = excluded.logger_samples,
    logger_interval_s = excluded.logger_interval_s,
    logger_started_at = excluded.logger_started_at, logger_burst_at = excluded.logger_burst_at,
    logger_cycles = excluded.logger_cycles,
    -- A re-save from a form that never loaded the trace must not wipe it.
    logger_series = coalesce(excluded.logger_series, b.logger_series),
    updated_at = now(), updated_by = who
  returning * into t;

  select * into v from _burst_verdict(t);
  update burst_tests set computed_verdict = v.verdict, computed_reason = v.reason
   where id = t.id returning * into t;

  return jsonb_build_object('test', _burst_json(t));
end;
$$;

-- ------------------------------------------------------------------ signature
create or replace function api_sign_burst_test(
  p_token text, p_id uuid, p_verdict text, p_notes text default '')
returns jsonb
language plpgsql volatile security definer set search_path = public, extensions
as $$
declare
  acct accounts;
  t    burst_tests;
begin
  acct := _require(p_token, array['Admin','Quality']);
  if p_verdict not in ('Pass','Fail') then raise exception 'Select Pass or Fail'; end if;

  select * into t from burst_tests where id = p_id;
  if t.id is null then raise exception 'Unknown burst test'; end if;
  if t.signed_at is not null then
    raise exception 'Already signed by % on %', t.signed_by, to_char(t.signed_at, 'YYYY-MM-DD');
  end if;
  if t.max_burst_psi is null then
    raise exception 'Record the burst pressure before signing';
  end if;

  -- Overriding the computed verdict is allowed and is exactly why a human signs, but it
  -- has to say why — an unexplained Pass over a computed Fail is the thing an auditor
  -- will ask about, years later, when nobody remembers.
  if t.computed_verdict <> '' and p_verdict <> t.computed_verdict
     and trim(coalesce(p_notes, '')) = '' then
    raise exception 'The numbers compute to %. Signing % needs a note saying why',
      t.computed_verdict, p_verdict;
  end if;

  update burst_tests
     set verdict = p_verdict, verdict_notes = coalesce(p_notes, ''),
         signed_by = coalesce(acct.name, acct.username), signed_role = acct.role,
         signed_at = now(), updated_at = now(), updated_by = coalesce(acct.name, acct.username)
   where id = p_id returning * into t;

  return jsonb_build_object('test', _burst_json(t));
end;
$$;

-- Withdrawing a signature is an Admin act and is recorded in the comments, so the paper
-- trail survives: a certificate that was signed and then reopened must not look as if it
-- had never been signed at all.
create or replace function api_unsign_burst_test(p_token text, p_id uuid, p_reason text)
returns jsonb
language plpgsql volatile security definer set search_path = public, extensions
as $$
declare
  acct accounts;
  t    burst_tests;
begin
  acct := _require(p_token, array['Admin']);
  if trim(coalesce(p_reason, '')) = '' then raise exception 'Say why the signature is being withdrawn'; end if;

  select * into t from burst_tests where id = p_id;
  if t.id is null then raise exception 'Unknown burst test'; end if;
  if t.signed_at is null then raise exception 'This test is not signed'; end if;

  update burst_tests
     set comments = trim(both E'\n' from
           coalesce(comments,'') || E'\n[' || to_char(now(),'YYYY-MM-DD HH24:MI') || '] ' ||
           format('%s signature by %s (%s) withdrawn by %s: %s',
                  t.verdict, t.signed_by, to_char(t.signed_at,'YYYY-MM-DD'),
                  coalesce(acct.name, acct.username), trim(p_reason))),
         verdict = '', verdict_notes = '', signed_by = '', signed_role = '', signed_at = null,
         updated_at = now(), updated_by = coalesce(acct.name, acct.username)
   where id = p_id returning * into t;

  return jsonb_build_object('test', _burst_json(t));
end;
$$;

create or replace function api_delete_burst_test(p_token text, p_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = public, extensions
as $$
declare t burst_tests;
begin
  perform _require(p_token, array['Admin']);
  select * into t from burst_tests where id = p_id;
  if t.id is null then raise exception 'Unknown burst test'; end if;
  if t.signed_at is not null then
    raise exception 'Signed tests are not deleted — withdraw the signature first if it must go';
  end if;
  delete from burst_tests where id = p_id;   -- qualified: see the tracker's DELETE note
  return jsonb_build_object('ok', true);
end;
$$;

-- Helpers are not part of the API surface.
revoke all on function _burst_json(burst_tests)          from anon, authenticated;
revoke all on function _burst_verdict(burst_tests)       from anon, authenticated;
revoke all on function _burst_elong_pct(numeric, numeric) from anon, authenticated;

-- api_get_pipe is long and has nothing to do with burst tests beyond letting Quality open
-- a reel, so its role list is widened in place rather than by pasting a second copy of a
-- function that is maintained elsewhere. Re-running this is safe: the second pass finds
-- the widened list and changes nothing.
do $do$
declare
  src text;
  out_src text;
begin
  select pg_get_functiondef(p.oid) into src
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.prokind = 'f' and p.proname = 'api_get_pipe';
  if src is null then raise exception 'api_get_pipe not found'; end if;

  if position('''Quality''' in src) > 0 then
    raise notice 'api_get_pipe already allows Quality';
    return;
  end if;

  out_src := replace(src, 'array[''Admin'',''Operator'']', 'array[''Admin'',''Operator'',''Quality'']');
  if out_src = src then
    raise exception 'api_get_pipe role list not in the expected shape — widen it by hand';
  end if;
  execute out_src;
end;
$do$;

-- ------------------------------------------------------------------ limit picker
-- The Pricing Tool owns `designs`; the tracker only ever reads a few fields of it, so this
-- exposes exactly those rather than the whole row — cost, margin and price book have no
-- business on a shop-floor tablet.
-- summary->>'burst' is the engine's FAT minimum burst (MAOP x 2.19 for Twaron, x 1.84 for
-- Technora), which is the number QF-057 calls "Min Burst".
create or replace function api_list_burst_designs(p_token text)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions
as $$
begin
  perform _require(p_token, array['Admin','Operator','Quality']);
  return jsonb_build_object('designs', coalesce((
    select jsonb_agg(jsonb_build_object(
             'id',       d.id,
             'name',     d.name,
             'client',   coalesce(d.client, ''),
             'sizeKey',  d.inputs->>'sizeKey',
             'psi',      (d.inputs->>'psi')::numeric,
             'degF',     (d.inputs->>'degF')::numeric,
             'xbraid',   coalesce(d.inputs->>'xbraid', ''),
             'minBurst', (d.summary->>'burst')::numeric)
           order by lower(d.name))
    from designs d), '[]'::jsonb));
end;
$$;

comment on function api_list_burst_designs(text) is
  'Limit picker source for the burst test form. Exposes only the few design fields the shop floor needs; summary.burst is the engine FAT minimum burst that QF-057 calls Min Burst.';
