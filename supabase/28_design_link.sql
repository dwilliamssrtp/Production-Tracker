-- SRTP Production Tracker — link a work order to a Pricing Tool design / MDS
--
-- The tracker and the Pricing Tool share this database. This lets an admin start a work
-- order from a saved design or, better, from an issued MDS revision, and records which one
-- the job was built to.
--
-- Three rules this file exists to hold:
--
--  1. NO PRICES LEAVE. designs.inputs carries margin, designs.summary carries cost and
--     sell, and an MDS snapshot carries $/lb per layer. Everything returned here is built
--     from an allow-list, so a new priced field added over there is hidden by default.
--  2. THE MDS OUTRANKS THE DESIGN. Hand edits on an MDS live in mds_documents.overrides,
--     not in the design. LP1025 and LP1050 were changed to KN 15-2 longs that way while
--     the designs still say KN 15-3. The overrides are therefore sent along with it.
--  3. THE WORK ORDER KEEPS ITS OWN COPY. Targets are copied into work_orders.spec by the
--     form. The link never feeds a running job; it only says when its source has moved.

alter table work_orders
  add column if not exists design_id   uuid references designs(id)       on delete set null,
  add column if not exists mds_id      uuid references mds_documents(id) on delete set null,
  add column if not exists design_link jsonb;

create index if not exists work_orders_design_id_idx on work_orders(design_id);
create index if not exists work_orders_mds_id_idx    on work_orders(mds_id);

-- Keep only the named keys of an object.
create or replace function public._pick(j jsonb, keys text[])
returns jsonb language sql immutable
set search_path to 'public', 'extensions'
as $$
  select coalesce(jsonb_object_agg(e.key, e.value), '{}'::jsonb)
    from jsonb_each(case when jsonb_typeof(j) = 'object' then j else '{}'::jsonb end) e
   where e.key = any(keys)
$$;

-- The engine inputs that decide what gets built. No margin, no price book.
create or replace function public._design_build(d designs)
returns jsonb language sql stable
set search_path to 'public', 'extensions'
as $$
  select _pick(d.inputs, array['app','psi','degF','sour','color','colorPct','longs','longsQty',
    'pitch','passes','xbraid','tBraid','tPitch','tPasses','service','years','sizeKey',
    'baseStack','cghCode','lengthFt','reelLenFt','reelSP','reelHub','reelT'])
$$;

-- What an MDS revision prints: its frozen dimensions plus its hand edits.
create or replace function public._mds_build(m mds_documents)
returns jsonb language sql stable
set search_path to 'public', 'extensions'
as $$
  select jsonb_build_object(
    'solved', _pick(m.snapshot->'solved', array['productName','sizeKey','psi','degF','lengthFt',
        'liner','bond','backer','jacket','colorMB','linerLabel','bondLabel','backerLabel',
        'jacketLabel','colorLabel','skinThk','bondThk','backerThk','specWT','linerID','baseOD',
        'jacketID','jacketOD','jacketThk','xbraid','longsName','longsQty','pitch','pitch2',
        'pitch3','passes','A57','A58','A59','lenBase','lenBraid','lenFinished','nReels','is24T']),
    'inputs', _pick(m.snapshot->'inputs', array['cghCode','colorPct']),
    'overrides', coalesce((
        select jsonb_object_agg(e.key, e.value)
          from jsonb_each(case when jsonb_typeof(m.overrides) = 'object'
                               then m.overrides else '{}'::jsonb end) e
         where e.key ~ '^[1-4]\.' or e.key in ('prod', 'kv.len')), '{}'::jsonb))
$$;

create or replace function public.api_list_build_sources(p_token text)
returns jsonb language plpgsql stable security definer
set search_path to 'public', 'extensions'
as $$
begin
  perform _require(p_token, array['Admin']);
  return jsonb_build_object(
    'designs', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', d.id, 'name', d.name, 'client', _js(d.client),
               'updatedAt', _jt(d.updated_at),
               'inputs', _design_build(d), 'stamp', md5(_design_build(d)::text))
             order by lower(d.name))
        from designs d), '[]'::jsonb),
    'mds', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', m.id, 'designId', m.design_id, 'title', _js(m.title),
               'docNumber', _js(m.doc_number), 'revision', _js(m.revision),
               'client', _js(m.client), 'updatedAt', _jt(m.updated_at),
               'build', _mds_build(m), 'stamp', md5(_mds_build(m)::text))
             order by m.updated_at desc)
        from mds_documents m), '[]'::jsonb));
end $$;

-- p_stamp is the fingerprint the form was filled from, not a fresh one: if the source was
-- edited while the form was open, the work order must show as out of date straight away.
-- p_targets records, field by field, what the source said and what the job was saved with.
create or replace function public.api_link_work_order_source(
  p_token text, p_code text, p_design_id uuid, p_mds_id uuid, p_stamp text, p_targets jsonb)
returns jsonb language plpgsql security definer
set search_path to 'public', 'extensions'
as $$
declare
  acct accounts;
  v_code text := trim(coalesce(p_code, ''));
  d designs; m mds_documents; v_design uuid := p_design_id;
begin
  acct := _require(p_token, array['Admin']);
  if not exists (select 1 from work_orders where code = v_code) then
    raise exception 'Work order not found: %', v_code;
  end if;

  if p_design_id is null and p_mds_id is null then
    update work_orders set design_id = null, mds_id = null, design_link = null,
           last_updated = now() where code = v_code;
    return jsonb_build_object('code', v_code, 'linked', false);
  end if;

  if p_mds_id is not null then
    select * into m from mds_documents where id = p_mds_id;
    if m.id is null then raise exception 'That MDS no longer exists in the Pricing Tool'; end if;
    v_design := m.design_id;
  end if;
  if v_design is not null then
    select * into d from designs where id = v_design;
    if d.id is null then raise exception 'That design no longer exists in the Pricing Tool'; end if;
  end if;

  update work_orders set
    design_id = v_design, mds_id = p_mds_id, last_updated = now(),
    design_link = jsonb_build_object(
      'name',     coalesce(nullif(d.name, ''), m.title, ''),
      'kind',     case when p_mds_id is not null then 'mds' else 'design' end,
      'revision', case when p_mds_id is not null then coalesce(m.revision, '') else '' end,
      'source',   case when p_mds_id is not null then _mds_build(m) else _design_build(d) end,
      'stamp',    coalesce(p_stamp, ''),
      'targets',  coalesce(p_targets, '{}'::jsonb),
      'by',       coalesce(acct.name, acct.username),
      'at',       now())
  where code = v_code;
  return jsonb_build_object('code', v_code, 'linked', true);
end $$;

-- What a screen needs to know about the link. Goes to operators too, so it is only a name,
-- a revision and whether the source has moved.
create or replace function public._design_link_json(w work_orders)
returns jsonb language sql stable
set search_path to 'public', 'extensions'
as $$
  select case when w.design_link is null then null else jsonb_build_object(
    'DesignId', w.design_id, 'MdsId', w.mds_id,
    'Kind', w.design_link->>'kind', 'Name', w.design_link->>'name',
    'Revision', w.design_link->>'revision',
    'LinkedBy', w.design_link->>'by', 'LinkedAt', w.design_link->>'at',
    'State', case
      when w.design_link->>'kind' = 'mds' then coalesce((
        select case when md5(_mds_build(m)::text) <> w.design_link->>'stamp' then 'changed'
                    when exists (select 1 from mds_documents n
                                  where n.design_id = w.design_id and n.id <> w.mds_id
                                    and n.created_at > (w.design_link->>'at')::timestamptz)
                    then 'superseded' else 'current' end
          from mds_documents m where m.id = w.mds_id), 'deleted')
      else coalesce((
        select case when md5(_design_build(d)::text) <> w.design_link->>'stamp'
                    then 'changed' else 'current' end
          from designs d where d.id = w.design_id), 'deleted') end) end
$$;

create or replace function public._wo_json(w work_orders)
returns jsonb language sql stable
set search_path to 'public', 'extensions'
as $$
  select coalesce(w.spec, '{}'::jsonb) || jsonb_build_object(
    'Code',          w.code,
    'CreatedAt',     _jt(w.created_at),
    'CreatedBy',     _js(w.created_by),
    'Customer',      _js(w.customer),
    'ProductCode',   _js(w.product_code),
    'PipeSize',      _js(w.pipe_size),
    'EmailTo',       _js(w.email_to),
    'ProjectLength', _jn(w.project_length),
    'Archived',      to_jsonb(w.archived),
    'ArchivedAt',    _jt(w.archived_at),
    'ArchivedBy',    _js(w.archived_by),
    'Historical',    to_jsonb(w.historical),
    'DesignLink',    _design_link_json(w))
$$;

-- Helpers are internal. Supabase grants anon by default, so it is named explicitly.
revoke all on function public._pick(jsonb, text[])             from public, anon, authenticated;
revoke all on function public._design_build(designs)           from public, anon, authenticated;
revoke all on function public._mds_build(mds_documents)        from public, anon, authenticated;
revoke all on function public._design_link_json(work_orders)   from public, anon, authenticated;
revoke all on function public._wo_json(work_orders)            from public, anon, authenticated;

revoke all on function public.api_list_build_sources(text) from public;
revoke all on function public.api_link_work_order_source(text, text, uuid, uuid, text, jsonb) from public;
grant execute on function public.api_list_build_sources(text) to anon, authenticated;
grant execute on function public.api_link_work_order_source(text, text, uuid, uuid, text, jsonb) to anon, authenticated;
