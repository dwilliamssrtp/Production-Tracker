-- 22_phones.sql   (applied to the live project 2026-12-22 as tracker_22_phones)
--
-- Registered phones, a plant-network rule for operators, and an activity log.
--
-- HOW IT FITS
-- Every api_ function already calls _require() before doing anything, so the network rule
-- and the activity log both live there. Nothing in the browser can skip them.
--
-- SAFE TO APPLY ON ITS OWN
-- Both rules start OFF. Until an Admin turns them on, printed tags keep signing people in
-- with the shared key exactly as before. The only change on day one is that activity
-- starts being recorded.
--
-- WHO THE RULES APPLY TO
-- Operators only (phones, scanned tags, Operator logins). Admin and Quality logins work
-- from anywhere, so a changed plant address can always be fixed from home.
--
-- WHAT IS NOT COVERED
-- The reel-photos bucket is public: a photo link works anywhere, for anyone holding it.

-- ------------------------------------------------------------------ tables

create table if not exists phones (
  id              uuid primary key default gen_random_uuid(),
  operator_name   text not null,
  active          boolean not null default true,
  enroll_hash     text,              -- the one-time code in the setup QR, hashed
  enroll_expires  timestamptz,
  key_hash        text unique,       -- the key kept on the phone, hashed
  created_at      timestamptz not null default now(),
  created_by      text,
  registered_at   timestamptz,
  last_seen       timestamptz,
  last_ip         inet,
  user_agent      text
);

create table if not exists activity_log (
  id         bigint generated always as identity primary key,
  ts         timestamptz not null default now(),
  phone_id   uuid references phones(id) on delete set null,
  who        text not null,          -- copied, so history outlives a deleted phone
  role       text,
  action     text not null,
  pipe_code  text,
  ip         inet,
  blocked    boolean not null default false,
  detail     text
);
create index if not exists activity_log_ts_idx    on activity_log (ts desc);
create index if not exists activity_log_phone_idx on activity_log (phone_id, id desc);

alter table sessions add column if not exists phone_id uuid references phones(id) on delete cascade;
create index if not exists sessions_phone_idx on sessions (phone_id);

-- Same model as every other table: RLS on, no policies, api_ functions are the only way in.
alter table phones       enable row level security;
alter table activity_log enable row level security;
revoke all on phones, activity_log from public, anon, authenticated;

-- ------------------------------------------------------------------ helpers

-- cf-connecting-ip is set by the Supabase platform on every request. x-forwarded-for is
-- deliberately not used as a fallback, because a caller can put anything in it.
create or replace function _client_ip() returns inet
language plpgsql stable set search_path to 'public', 'extensions' as $$
begin
  return nullif(nullif(current_setting('request.headers', true), '')::jsonb ->> 'cf-connecting-ip', '')::inet;
exception when others then
  return null;
end $$;

create or replace function _setting(p_key text) returns text
language sql stable security definer set search_path to 'public', 'extensions' as $$
  select coalesce((select value from settings where key = p_key), '')
$$;

-- An address we cannot read counts as outside.
create or replace function _network_ok() returns boolean
language sql stable security definer set search_path to 'public', 'extensions' as $$
  select _setting('EnforcePlantNetwork') <> '1'
      or coalesce((select bool_or(_client_ip() <<= trim(n)::inet)
                     from unnest(string_to_array(_setting('PlantNetworks'), ',')) n
                    where trim(n) <> ''), false)
$$;

create or replace function _log_blocked(p_who text, p_phone uuid, p_action text, p_detail text) returns void
language plpgsql security definer set search_path to 'public', 'extensions' as $$
begin
  -- Anyone on the internet can cause these, so unknown callers are capped per hour.
  if p_phone is null and (select count(*) from activity_log
        where blocked and phone_id is null and ts > now() - interval '1 hour') >= 100 then
    return;
  end if;
  -- A known phone retrying in someone's pocket is one event, not hundreds.
  if p_phone is not null and exists (select 1 from activity_log
        where blocked and phone_id = p_phone and detail = p_detail
          and ip is not distinct from _client_ip() and ts > now() - interval '5 minutes') then
    return;
  end if;
  insert into activity_log (phone_id, who, role, action, ip, blocked, detail)
  values (p_phone, p_who, 'Operator', p_action, _client_ip(), true, p_detail);
end $$;

-- ------------------------------------------------------------------ the gate

create or replace function _require(p_token text, p_roles text[]) returns accounts
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare
  acct    accounts;
  ph      phones;
  act     text;
  new_id  bigint;
begin
  acct := _session_account(p_token);
  if acct.id is null then
    raise exception 'auth' using errcode = '28000', hint = 'session_invalid';
  end if;
  if not (acct.role = any(p_roles)) then
    raise exception 'Your login is not allowed to do that' using errcode = '42501';
  end if;

  act := regexp_replace(coalesce(current_setting('request.path', true), ''), '^.*/', '');

  if acct.role = 'Operator' and not _network_ok() then
    raise exception 'The tracker only works on the plant Wi-Fi. Connect to it and try again.'
      using errcode = '42501', hint = 'network_blocked';
  end if;

  -- One row per request. Read-only requests cannot write, and the screens that refresh
  -- themselves every few seconds are not something a person did.
  if act <> '' and act <> 'api_get_pipe'
     and current_setting('transaction_read_only') = 'off'
     and coalesce(current_setting('srtp.log_id', true), '') = ''
     and act !~ '(_status|_devices|_day|_day_measured|_scale_admin|_phone_panel|_activity)$' then
    select p.* into ph from sessions s join phones p on p.id = s.phone_id where s.token = p_token;
    insert into activity_log (phone_id, who, role, action, ip)
    values (ph.id, coalesce(ph.operator_name, acct.name, acct.username), acct.role, act, _client_ip())
    returning id into new_id;
    perform set_config('srtp.log_id', new_id::text, true);
  end if;

  return acct;
end $$;

-- The photo uploader calls api_ping from Supabase's servers, not from the phone, so the
-- network rule must not apply to it or every photo upload fails. It returns no data, and
-- api_add_photo, which the phone calls itself, is still checked.
create or replace function api_ping(p_token text) returns jsonb
language plpgsql stable security definer set search_path to 'public', 'extensions' as $$
begin
  if (_session_account(p_token)).id is null then
    raise exception 'auth' using errcode = '28000', hint = 'session_invalid';
  end if;
  return jsonb_build_object('ok', true, 'time', now(), 'build', 'supabase-1');
end $$;

-- Records which reel. Saves also come through api_get_pipe on their way out, so for those
-- the reel is filled in on the row already written. Opening the same reel again within
-- ten minutes is the screen refreshing, not a new visit.
create or replace function _log_reel(p_token text, p_pipe text) returns void
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare
  lid   text := coalesce(current_setting('srtp.log_id', true), '');
  acct  accounts;
  ph    phones;
  nm    text;
  prev  activity_log;
begin
  if current_setting('transaction_read_only') = 'on' then return; end if;
  if lid <> '' then
    update activity_log set pipe_code = p_pipe where id = lid::bigint;
    return;
  end if;
  acct := _session_account(p_token);
  select p.* into ph from sessions s join phones p on p.id = s.phone_id where s.token = p_token;
  nm := coalesce(ph.operator_name, acct.name, acct.username);

  select * into prev from activity_log
   where who = nm and phone_id is not distinct from ph.id and action = 'api_get_pipe'
   order by id desc limit 1;
  if prev.pipe_code = p_pipe and prev.ts > now() - interval '10 minutes' then return; end if;

  insert into activity_log (phone_id, who, role, action, pipe_code, ip)
  values (ph.id, nm, acct.role, 'api_get_pipe', p_pipe, _client_ip());
end $$;

-- Body is the live definition as of 2026-12-22 plus the _log_reel line. It was STABLE,
-- which the API runs read-only; it has to be volatile to record the visit.
create or replace function api_get_pipe(p_token text, p_pipe_code text) returns jsonb
language plpgsql volatile security definer set search_path to 'public', 'extensions' as $$
declare pc text := trim(coalesce(p_pipe_code,'')); pp pipes; ww work_orders;
begin
  perform _require(p_token, array['Admin','Operator','Quality']);
  select * into pp from pipes where pipe_code = pc;
  if pp.pipe_code is null then raise exception 'Reel not found: %', pc; end if;
  select * into ww from work_orders where code = pp.work_order_code;
  if ww.code is null then raise exception 'Work order not found for reel: %', pc; end if;
  perform _log_reel(p_token, pc);
  return jsonb_build_object(
    'pipe',       _pipe_json(pp),
    'workOrder',  _wo_json(ww),
    'readings',         coalesce((select jsonb_agg(_reading_json(r)   order by r.ts)        from readings r         where r.pipe_code = pc), '[]'::jsonb),
    'thicknessChecks',  coalesce((select jsonb_agg(_thickness_json(c) order by c.ts)        from thickness_checks c where c.pipe_code = pc), '[]'::jsonb),
    'notes',            coalesce((select jsonb_agg(_note_json(n)      order by n.ts)        from notes n            where n.pipe_code = pc), '[]'::jsonb),
    'photos',           coalesce((select jsonb_agg(_photo_json(ph)    order by ph.ts)       from photos ph          where ph.pipe_code = pc), '[]'::jsonb),
    'materialUsage',    coalesce((select jsonb_agg(_material_json(m)  order by m.ts)        from material_usage m   where m.pipe_code = pc), '[]'::jsonb),
    'problemReports',   coalesce((select jsonb_agg(_problem_json(pr)  order by pr.ts)       from problem_reports pr where pr.pipe_code = pc), '[]'::jsonb),
    'downtimeEvents',   coalesce((select jsonb_agg(_downtime_json(d)  order by d.start_time) from downtime_events d where d.pipe_code = pc), '[]'::jsonb),
    'extruderRuns',     coalesce((select jsonb_agg(_extruder_json(e)  order by e.ts)        from extruder_runs e    where e.pipe_code = pc), '[]'::jsonb),
    'scaleEvents',      coalesce((select jsonb_agg(_scale_event_json(se) order by se.ts)    from reel_scale_events se where se.pipe_code = pc), '[]'::jsonb),
    'scaleSegments',    jsonb_build_object(
                          'Baseline',  _scale_segments(pc, 'Baseline'),
                          'Coverline', _scale_segments(pc, 'Coverline')),
    'siblingPipes',     coalesce((select jsonb_agg(_pipe_json(sp)     order by sp.pipe_code) from pipes sp          where sp.work_order_code = pp.work_order_code), '[]'::jsonb)
  );
end $$;

-- ------------------------------------------------------------------ phone side
-- Refusals are RETURNED ({ok:false, error}) rather than raised: an exception would roll
-- back the activity_log row that records the attempt.

create or replace function _phone_session(p_phone phones) returns jsonb
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare acct accounts; tok text;
begin
  select * into acct from accounts where username = '(qr-scan)' and active limit 1;
  if acct.id is null then raise exception 'Operator account is missing'; end if;
  delete from sessions where expires_at < now();
  tok := encode(gen_random_bytes(24), 'hex');
  insert into sessions (token, account_id, kind, expires_at, phone_id)
  values (tok, acct.id, 'phone', now() + interval '12 hours', p_phone.id);
  update phones set last_seen = now(), last_ip = _client_ip() where id = p_phone.id;
  return jsonb_build_object('ok', true, 'token', tok,
    'account', _public_account(acct) || jsonb_build_object('name', p_phone.operator_name, 'phoneName', p_phone.operator_name));
end $$;

create or replace function api_phone_enroll(p_code text, p_user_agent text) returns jsonb
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare ph phones; k text;
begin
  if not _network_ok() then
    perform _log_blocked('Unregistered phone', null, 'api_phone_enroll', 'Tried to register outside the plant network');
    return jsonb_build_object('ok', false, 'code', 'network_blocked',
      'error', 'Connect to the plant Wi-Fi, then scan the setup code again.');
  end if;

  k := encode(gen_random_bytes(32), 'hex');
  -- Claimed in one statement, so two phones scanning together cannot both win.
  update phones
     set key_hash = encode(digest(k, 'sha256'), 'hex'),
         enroll_hash = null, enroll_expires = null,
         registered_at = now(), user_agent = left(coalesce(p_user_agent, ''), 300)
   where enroll_hash = encode(digest(coalesce(p_code, ''), 'sha256'), 'hex')
     and enroll_expires > now() and active
  returning * into ph;

  if ph.id is null then
    perform _log_blocked('Unregistered phone', null, 'api_phone_enroll', 'Setup code used, expired or wrong');
    return jsonb_build_object('ok', false, 'code', 'bad_code',
      'error', 'That setup code has expired or was already used. Ask the controller for a new one.');
  end if;

  -- A replacement phone takes over; anything still signed in on the old one ends.
  delete from sessions where phone_id = ph.id;
  insert into activity_log (phone_id, who, role, action, ip)
  values (ph.id, ph.operator_name, 'Operator', 'api_phone_enroll', _client_ip());
  return _phone_session(ph) || jsonb_build_object('phoneKey', k);
end $$;

create or replace function api_phone_login(p_key text) returns jsonb
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare ph phones;
begin
  select * into ph from phones where key_hash = encode(digest(coalesce(p_key, ''), 'sha256'), 'hex');
  if ph.id is null then
    perform _log_blocked('Unregistered phone', null, 'api_phone_login', 'Phone key not recognised');
    return jsonb_build_object('ok', false, 'code', 'phone_unknown',
      'error', 'This phone is no longer registered. Ask the controller for a setup code.');
  end if;
  if not ph.active then
    perform _log_blocked(ph.operator_name, ph.id, 'api_phone_login', 'Phone is turned off');
    return jsonb_build_object('ok', false, 'code', 'phone_off',
      'error', 'This phone has been turned off. See the controller.');
  end if;
  if not _network_ok() then
    perform _log_blocked(ph.operator_name, ph.id, 'api_phone_login', 'Outside the plant network');
    return jsonb_build_object('ok', false, 'code', 'network_blocked',
      'error', 'The tracker only works on the plant Wi-Fi. Connect to it and try again.');
  end if;
  insert into activity_log (phone_id, who, role, action, ip)
  values (ph.id, ph.operator_name, 'Operator', 'api_phone_login', _client_ip());
  return _phone_session(ph);
end $$;

-- The shared key on printed tags. Unchanged unless one of the rules is on.
create or replace function api_qr_login(p_key text) returns jsonb
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare
  expected text;
  acct     accounts;
  tok      text;
begin
  if _setting('RequirePhone') = '1' then
    perform _log_blocked('Unregistered phone', null, 'api_qr_login', 'Scanned a tag without being registered');
    return jsonb_build_object('ok', false, 'code', 'phone_required',
      'error', 'This phone is not registered. Ask the controller for a setup code.');
  end if;
  if not _network_ok() then
    perform _log_blocked('Unregistered phone', null, 'api_qr_login', 'Scanned a tag outside the plant network');
    return jsonb_build_object('ok', false, 'code', 'network_blocked',
      'error', 'The tracker only works on the plant Wi-Fi. Connect to it and scan again.');
  end if;

  select value into expected from settings where key = 'OperatorQrKey';
  if coalesce(expected, '') = '' then
    raise exception 'No operator key is configured';
  end if;
  if not (digest(coalesce(p_key, ''), 'sha256') = digest(expected, 'sha256')) then
    raise exception 'This tag is out of date — ask the controller to print a new one';
  end if;
  select * into acct from accounts where username = '(qr-scan)' and active limit 1;
  if acct.id is null then
    raise exception 'Operator account is missing — run 03_seed.sql';
  end if;
  delete from sessions where expires_at < now();
  tok := encode(gen_random_bytes(24), 'hex');
  insert into sessions (token, account_id, kind, expires_at)
  values (tok, acct.id, 'qr', now() + interval '12 hours');
  return jsonb_build_object('token', tok, 'account', _public_account(acct));
end $$;

-- ------------------------------------------------------------------ admin side

create or replace function api_phone_panel(p_token text) returns jsonb
language plpgsql stable security definer set search_path to 'public', 'extensions' as $$
begin
  perform _require(p_token, array['Admin']);
  return jsonb_build_object(
    'myIp',           host(_client_ip()),
    'requirePhone',   _setting('RequirePhone') = '1',
    'enforceNetwork', _setting('EnforcePlantNetwork') = '1',
    'networks',       _setting('PlantNetworks'),
    'phones', coalesce((select jsonb_agg(jsonb_build_object(
        'id', p.id, 'name', p.operator_name, 'active', p.active,
        'registeredAt', p.registered_at, 'lastSeen', p.last_seen, 'lastIp', host(p.last_ip),
        'userAgent', p.user_agent,
        'codePending', p.enroll_hash is not null and p.enroll_expires > now(),
        'blocked7d', (select count(*) from activity_log a
                       where a.phone_id = p.id and a.blocked and a.ts > now() - interval '7 days')
      ) order by lower(p.operator_name)) from phones p), '[]'::jsonb));
end $$;

-- p_id null makes a new phone; an existing id issues a fresh code for it. The phone in
-- use keeps working until the new code is actually scanned.
create or replace function api_phone_code(p_token text, p_id uuid, p_name text) returns jsonb
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare acct accounts; ph phones; c text := encode(gen_random_bytes(16), 'hex'); nm text := trim(coalesce(p_name, ''));
begin
  acct := _require(p_token, array['Admin']);
  if p_id is null then
    if nm = '' or length(nm) > 60 then raise exception 'Enter the operator''s name (up to 60 characters)'; end if;
    if exists (select 1 from phones where lower(operator_name) = lower(nm)) then
      raise exception '% already has a phone. Use New code on that row, or add a last initial.', nm;
    end if;
    insert into phones (operator_name, created_by) values (nm, acct.username) returning * into ph;
  else
    select * into ph from phones where id = p_id;
    if ph.id is null then raise exception 'No such phone'; end if;
    if not ph.active then raise exception 'Turn this phone back on first'; end if;
  end if;
  update phones set enroll_hash = encode(digest(c, 'sha256'), 'hex'),
                    enroll_expires = now() + interval '15 minutes'
   where id = ph.id returning * into ph;
  return jsonb_build_object('code', c, 'name', ph.operator_name, 'expiresAt', ph.enroll_expires);
end $$;

create or replace function api_phone_set_active(p_token text, p_id uuid, p_active boolean) returns jsonb
language plpgsql security definer set search_path to 'public', 'extensions' as $$
begin
  perform _require(p_token, array['Admin']);
  update phones set active = coalesce(p_active, active), enroll_hash = null, enroll_expires = null where id = p_id;
  if not found then raise exception 'No such phone'; end if;
  if not p_active then delete from sessions where phone_id = p_id; end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function api_phone_delete(p_token text, p_id uuid) returns jsonb
language plpgsql security definer set search_path to 'public', 'extensions' as $$
begin
  perform _require(p_token, array['Admin']);
  delete from phones where id = p_id;     -- its sessions go too; its history stays
  if not found then raise exception 'No such phone'; end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function api_phone_rules(p_token text, p_require boolean, p_enforce boolean, p_networks text) returns jsonb
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare n text; net inet; clean text[] := '{}';
begin
  perform _require(p_token, array['Admin']);

  foreach n in array string_to_array(coalesce(p_networks, ''), ',') loop
    n := trim(n);
    continue when n = '';
    begin net := n::inet;
    exception when others then raise exception '"%" is not a network address', n; end;
    if net <<= '10.0.0.0/8' or net <<= '172.16.0.0/12' or net <<= '192.168.0.0/16'
       or net <<= '127.0.0.0/8' or net <<= 'fc00::/7' or net <<= 'fe80::/10' then
      raise exception '% is an inside address, which looks the same in every building. Use the plant''s public address.', n;
    end if;
    if masklen(net) < (case family(net) when 4 then 20 else 40 end) then
      raise exception '% covers far more than one site', n;
    end if;
    clean := clean || n;
  end loop;

  if p_enforce and cardinality(clean) = 0 then
    raise exception 'Add the plant''s address before turning this on';
  end if;
  if p_enforce and _client_ip() is null then
    raise exception 'The server cannot see network addresses right now, so this would lock every operator out';
  end if;
  if p_require and not exists (select 1 from phones where active and key_hash is not null) then
    raise exception 'Register at least one phone before requiring registration';
  end if;

  insert into settings (key, value) values
    ('RequirePhone',        case when p_require then '1' else '0' end),
    ('EnforcePlantNetwork', case when p_enforce then '1' else '0' end),
    ('PlantNetworks',       array_to_string(clean, ','))
  on conflict (key) do update set value = excluded.value;

  -- Otherwise a tag scanned this morning would stay signed in for the rest of the shift.
  if p_require then delete from sessions where kind = 'qr'; end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function api_activity(p_token text, p_phone uuid, p_blocked boolean, p_before bigint) returns jsonb
language plpgsql stable security definer set search_path to 'public', 'extensions' as $$
begin
  perform _require(p_token, array['Admin']);
  return jsonb_build_object('rows', coalesce((select jsonb_agg(jsonb_build_object(
      'id', a.id, 'ts', a.ts, 'who', a.who, 'role', a.role, 'action', a.action,
      'pipe', a.pipe_code, 'ip', host(a.ip), 'blocked', a.blocked, 'detail', a.detail) order by a.id desc)
    from (select * from activity_log
           where (p_phone is null or phone_id = p_phone)
             and (not coalesce(p_blocked, false) or blocked)
             and (p_before is null or id < p_before)
           order by id desc limit 100) a), '[]'::jsonb));
end $$;

-- ------------------------------------------------------------------ grants
-- See 19_revoke_internal_helpers.sql: the grant has to come off PUBLIC, not just anon.

revoke all on function _client_ip(), _setting(text), _network_ok(), _log_blocked(text, uuid, text, text),
  _require(text, text[]), _log_reel(text, text), _phone_session(phones) from public, anon, authenticated;

grant execute on function api_ping(text), api_get_pipe(text, text), api_qr_login(text),
  api_phone_enroll(text, text), api_phone_login(text), api_phone_panel(text),
  api_phone_code(text, uuid, text), api_phone_set_active(text, uuid, boolean), api_phone_delete(text, uuid),
  api_phone_rules(text, boolean, boolean, text), api_activity(text, uuid, boolean, bigint)
  to anon, authenticated;
