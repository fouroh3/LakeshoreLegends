-- World authoring + Shrine: teacher tools for Trials, bounties and quest/NPC content,
-- student catalogs, bounty accepting, and attribute spending by student session (no store PIN).

-- ---------------------------------------------------------------------------
-- Shrine: spend XP on attribute points (honours the store window and per-call cap)
-- ---------------------------------------------------------------------------
create or replace function public.api_world_spend_xp(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  s public.store_settings%rowtype; v_id text := public.ll_norm_id(coalesce(p->>'studentId', ''));
  v_request text := public.ll_norm_text(coalesce(p->>'requestId', ''));
  v_raw jsonb; v_purchases jsonb; v_total integer; v_cost integer; ps public.player_state%rowtype; v_dedup jsonb; r record; v_result jsonb;
begin
  select * into s from public.store_settings where id;
  if s.store_locked then raise exception 'The Shrine is closed right now.'; end if;
  if jsonb_typeof(p->'purchases') = 'array' and jsonb_array_length(p->'purchases') > 0 then v_raw := p->'purchases';
  else v_raw := jsonb_build_array(jsonb_build_object('target', p->>'target', 'points', p->>'points')); end if;
  select coalesce(jsonb_agg(jsonb_build_object('target', t, 'points', pts) order by first_seen), '[]'), coalesce(sum(pts), 0)::int
    into v_purchases, v_total
  from (select upper(coalesce(e->>'target', '')) as t, sum(greatest(1, round(public.ll_num(e->>'points', 1))::int)) as pts, min(ord) as first_seen
        from jsonb_array_elements(v_raw) with ordinality as x(e, ord) group by 1) g;
  if exists (select 1 from jsonb_array_elements(v_purchases) e where e->>'target' not in ('STR','DEX','CON','INT','WIS','CHA')) then
    raise exception 'Invalid attribute.'; end if;
  if v_total < 1 then raise exception 'Invalid points.'; end if;
  if v_total > s.max_points_per_open then raise exception 'That is more points than the Shrine allows at once.'; end if;
  v_dedup := public.ll_receipt_begin('world_spend_xp', v_request, md5(v_id || '|' || v_purchases::text));
  if v_dedup is not null then return v_dedup; end if;
  ps := public.ll_active_player(v_id);
  select * into ps from public.player_state where student_id = v_id for update;
  v_cost := s.xp_per_point * v_total;
  if ps.xp_balance < v_cost then raise exception 'Not enough XP.'; end if;
  for r in select e->>'target' as t, (e->>'points')::int as pts from jsonb_array_elements(v_purchases) e loop
    update public.player_state set bonus_attributes = jsonb_set(bonus_attributes, array[r.t],
        to_jsonb(round(public.ll_num(bonus_attributes->>r.t, 0))::int + r.pts)) where student_id = v_id;
    insert into public.xp_transactions(request_id, student_id, transaction_type, xp, target, points, balance_before, balance_after, note, window_label, open_nonce)
      values (nullif(v_request, '') || ':' || r.t, v_id, 'SPEND', s.xp_per_point * r.pts, r.t, r.pts, ps.xp_balance, ps.xp_balance - v_cost, 'Shrine', s.window_label, s.open_nonce);
  end loop;
  update public.player_state set xp_balance = xp_balance - v_cost, updated_at = now() where student_id = v_id;
  v_result := jsonb_build_object('ok', true, 'purchases', v_purchases, 'costXp', v_cost, 'balanceAfter', ps.xp_balance - v_cost,
    'attributes', public.ll_attr_snapshot(v_id)->'final');
  return public.ll_receipt_end('world_spend_xp', v_request, v_result);
end $$;

create or replace function public.api_shrine_status(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'open', not store_locked, 'xpPerPoint', xp_per_point, 'maxPoints', max_points_per_open,
    'window', window_label,
    'xp', coalesce((select xp_balance from public.player_state where student_id = public.ll_norm_id(coalesce(p->>'studentId', ''))), 0),
    'attributes', public.ll_attr_snapshot(public.ll_norm_id(coalesce(p->>'studentId', '')))->'final')
  from public.store_settings where id
$$;

-- ---------------------------------------------------------------------------
-- Students: Trial catalog, bounty board, accepting a bounty, published content
-- ---------------------------------------------------------------------------
create or replace function public.api_trial_catalog(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'trials', coalesce(jsonb_agg(jsonb_build_object(
    'id', b.id, 'name', b.name, 'unit', b.unit, 'skillId', b.skill_id, 'questions', (select count(*) from public.trial_questions q where q.bank_id = b.id and q.active),
    'doneToday', exists (select 1 from public.trial_attempts a where a.student_id = public.ll_norm_id(coalesce(p->>'studentId', '')) and a.bank_id = b.id and a.rewarded
      and (a.submitted_at at time zone 'America/Edmonton')::date = (now() at time zone 'America/Edmonton')::date)
  ) order by b.unit, b.name), '[]'::jsonb))
  from public.trial_banks b where b.published and exists (select 1 from public.trial_questions q where q.bank_id = b.id and q.active)
$$;

create or replace function public.api_bounty_board(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$
  with me as (select student_id, homeroom from public.students where student_id = public.ll_norm_id(coalesce(p->>'studentId', '')) and roster_status = 'ACTIVE')
  select jsonb_build_object('ok', true, 'bounties', coalesce(jsonb_agg(jsonb_build_object(
    'id', b.id, 'title', b.title, 'description', b.deed_description, 'xp', b.xp, 'tokens', b.tokens, 'items', b.items, 'closesAt', b.closes_at,
    'status', c.status) order by b.opens_at desc), '[]'::jsonb))
  from public.bounties b cross join me
  left join public.bounty_claims c on c.bounty_id = b.id and c.student_id = me.student_id
  where (b.homeroom = '' or b.homeroom = me.homeroom) and b.opens_at <= now() and (b.closes_at is null or b.closes_at > now())
$$;

create or replace function public.api_accept_bounty(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_b bigint := (p->>'bountyId')::bigint; st public.students%rowtype; b public.bounties%rowtype;
begin
  select * into st from public.students where student_id = v_id and roster_status = 'ACTIVE';
  if not found then raise exception 'Student not found.'; end if;
  select * into b from public.bounties where id = v_b and opens_at <= now() and (closes_at is null or closes_at > now())
    and (homeroom = '' or homeroom = st.homeroom);
  if not found then raise exception 'That bounty is not open to you.'; end if;
  insert into public.bounty_claims(bounty_id, student_id) values (v_b, v_id) on conflict (bounty_id, student_id) do nothing;
  return jsonb_build_object('ok', true, 'bountyId', v_b);
end $$;

-- Published arcs, chapters, NPCs and quests, for the world to load at sign-in.
create or replace function public.api_content_published(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true,
    'arcs', coalesce((select jsonb_agg(to_jsonb(a) - 'published' order by sort_order) from public.content_arcs a where published), '[]'),
    'chapters', coalesce((select jsonb_agg(to_jsonb(c) - 'published' order by sort_order) from public.content_chapters c where published), '[]'),
    'npcs', coalesce((select jsonb_agg(to_jsonb(n) - 'published') from public.npc_defs n where published), '[]'),
    'quests', coalesce((select jsonb_agg(to_jsonb(q) - 'published') from public.content_quests q where published), '[]'))
$$;

-- ---------------------------------------------------------------------------
-- Teachers: Trial banks
-- ---------------------------------------------------------------------------
create or replace function public.api_admin_trial_banks(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'banks', coalesce(jsonb_agg(jsonb_build_object(
    'id', b.id, 'name', b.name, 'unit', b.unit, 'skillId', b.skill_id, 'xpReward', b.xp_reward, 'materialReward', b.material_reward, 'published', b.published,
    'questions', coalesce((select jsonb_agg(jsonb_build_object('id', q.id, 'type', q.question_type, 'prompt', q.prompt, 'answer', q.answer,
        'choices', to_jsonb(q.choices), 'tolerance', q.tolerance, 'explanation', q.explanation, 'active', q.active) order by q.id)
      from public.trial_questions q where q.bank_id = b.id), '[]'::jsonb)) order by b.unit, b.name), '[]'::jsonb))
  from public.trial_banks b
$$;

-- Saves a bank and replaces its questions in one step.
create or replace function public.api_admin_save_trial_bank(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := regexp_replace(lower(trim(coalesce(p->>'id', ''))), '[^a-z0-9-]+', '-', 'g');
  v_name text := public.ll_norm_text(coalesce(p->>'name', '')); v_skill text := public.ll_norm_text(coalesce(p->>'skillId', ''));
  q jsonb; v_n integer := 0; v_type text;
begin
  if v_id = '' then v_id := regexp_replace(lower(v_name), '[^a-z0-9]+', '-', 'g'); end if;
  v_id := trim(both '-' from v_id);
  if v_id = '' or v_name = '' then raise exception 'A Trial needs a name.'; end if;
  if not exists (select 1 from public.skill_defs where id = v_skill) then raise exception 'Unknown skill: %', v_skill; end if;
  if jsonb_typeof(p->'questions') <> 'array' then raise exception 'Send the questions as a list.'; end if;
  for q in select * from jsonb_array_elements(p->'questions') loop
    v_type := coalesce(nullif(q->>'type', ''), 'text');
    if v_type not in ('choice','number','text') then raise exception 'Question type must be choice, number or text.'; end if;
    if public.ll_norm_text(coalesce(q->>'prompt', '')) = '' or public.ll_norm_text(coalesce(q->>'answer', '')) = '' then raise exception 'Every question needs a prompt and an answer.'; end if;
    if v_type = 'number' and (replace(q->>'answer', ',', '') !~ '^-?[0-9]+(\.[0-9]+)?$') then raise exception 'A number question needs a numeric answer: %', q->>'prompt'; end if;
    if v_type = 'choice' and not (q->>'answer') = any (select jsonb_array_elements_text(coalesce(q->'choices', '[]'))) then
      raise exception 'The answer must be one of the choices: %', q->>'prompt'; end if;
    v_n := v_n + 1;
  end loop;
  insert into public.trial_banks(id, name, unit, skill_id, xp_reward, material_reward, published, updated_at)
    values (v_id, v_name, public.ll_norm_text(coalesce(p->>'unit', '')), v_skill, greatest(0, coalesce((p->>'xpReward')::int, 0)),
            coalesce(p->'materialReward', '[]'), coalesce((p->>'published')::boolean, false), now())
    on conflict (id) do update set name = excluded.name, unit = excluded.unit, skill_id = excluded.skill_id, xp_reward = excluded.xp_reward,
      material_reward = excluded.material_reward, published = excluded.published, updated_at = now();
  delete from public.trial_questions where bank_id = v_id;
  insert into public.trial_questions(bank_id, question_type, prompt, answer, choices, tolerance, explanation, active)
    select v_id, coalesce(nullif(e->>'type', ''), 'text'), public.ll_norm_text(e->>'prompt'), trim(e->>'answer'),
           coalesce(array(select jsonb_array_elements_text(coalesce(e->'choices', '[]'))), '{}'),
           greatest(0, coalesce((e->>'tolerance')::numeric, 0)), coalesce(e->>'explanation', ''), coalesce((e->>'active')::boolean, true)
    from jsonb_array_elements(p->'questions') e;
  return jsonb_build_object('ok', true, 'id', v_id, 'questions', v_n);
end $$;

create or replace function public.api_admin_delete_trial_bank(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_id text := coalesce(p->>'id', '');
begin
  if exists (select 1 from public.trial_attempts where bank_id = v_id) then
    update public.trial_banks set published = false, updated_at = now() where id = v_id;
    return jsonb_build_object('ok', true, 'unpublished', true);
  end if;
  delete from public.trial_banks where id = v_id;
  return jsonb_build_object('ok', true, 'deleted', true);
end $$;

-- ---------------------------------------------------------------------------
-- Teachers: bounties (completing one is a Deed with bountyId)
-- ---------------------------------------------------------------------------
create or replace function public.api_admin_bounties(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'bounties', coalesce(jsonb_agg(jsonb_build_object(
    'id', b.id, 'homeroom', b.homeroom, 'title', b.title, 'description', b.deed_description, 'xp', b.xp, 'tokens', b.tokens, 'items', b.items,
    'opensAt', b.opens_at, 'closesAt', b.closes_at, 'createdBy', b.created_by,
    'claims', coalesce((select jsonb_agg(jsonb_build_object('studentId', c.student_id, 'name', s.display_name, 'status', c.status) order by s.display_name)
       from public.bounty_claims c join public.students s on s.student_id = c.student_id where c.bounty_id = b.id), '[]'::jsonb)
  ) order by b.opens_at desc), '[]'::jsonb))
  from public.bounties b
$$;

create or replace function public.api_admin_save_bounty(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_id bigint := nullif(p->>'id', '')::bigint; v_title text := public.ll_norm_text(coalesce(p->>'title', '')); v_item text;
  v_xp integer := greatest(0, coalesce((p->>'xp')::int, 0)); v_tokens integer := greatest(0, coalesce((p->>'tokens')::int, 0)); v_items jsonb := coalesce(p->'items', '[]');
begin
  if v_title = '' then raise exception 'A bounty needs a title.'; end if;
  if v_xp = 0 and v_tokens = 0 and jsonb_array_length(v_items) = 0 then raise exception 'A bounty needs a reward.'; end if;
  for v_item in select jsonb_array_elements_text(v_items) loop
    if public.ll_item_id(v_item) is null then raise exception 'Unknown item: %', v_item; end if;
  end loop;
  if v_id is null then
    insert into public.bounties(homeroom, title, deed_description, xp, tokens, items, opens_at, closes_at, created_by)
      values (public.ll_norm_text(coalesce(p->>'homeroom', '')), v_title, coalesce(p->>'description', ''), v_xp, v_tokens, v_items,
              coalesce(nullif(p->>'opensAt', '')::timestamptz, now()), nullif(p->>'closesAt', '')::timestamptz, public.ll_norm_text(coalesce(p->>'teacher', '')))
      returning id into v_id;
  else
    update public.bounties set homeroom = public.ll_norm_text(coalesce(p->>'homeroom', '')), title = v_title, deed_description = coalesce(p->>'description', ''),
      xp = v_xp, tokens = v_tokens, items = v_items, closes_at = nullif(p->>'closesAt', '')::timestamptz where id = v_id;
    if not found then raise exception 'Bounty not found.'; end if;
  end if;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;

create or replace function public.api_admin_close_bounty(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
begin
  update public.bounties set closes_at = now() where id = (p->>'id')::bigint and (closes_at is null or closes_at > now());
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------------
-- Teachers: story content (arcs, chapters, NPCs, quests) as JSON documents
-- ---------------------------------------------------------------------------
create or replace function public.api_admin_content_list(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  return jsonb_build_object('ok', true,
    'arcs', coalesce((select jsonb_agg(to_jsonb(a) order by sort_order) from public.content_arcs a), '[]'),
    'chapters', coalesce((select jsonb_agg(to_jsonb(c) order by sort_order) from public.content_chapters c), '[]'),
    'npcs', coalesce((select jsonb_agg(to_jsonb(n) order by id) from public.npc_defs n), '[]'),
    'quests', coalesce((select jsonb_agg(to_jsonb(q) order by id) from public.content_quests q), '[]'));
end $$;

create or replace function public.api_admin_content_save(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare k text := coalesce(p->>'kind', ''); d jsonb := p->'item';
  v_id text := regexp_replace(lower(trim(coalesce(d->>'id', ''))), '[^a-z0-9-]+', '-', 'g');
begin
  if v_id = '' or coalesce(d->>'title', d->>'name', '') = '' then raise exception 'Give it an id and a title.'; end if;
  if k = 'arc' then
    insert into public.content_arcs(id, title, term, sort_order, published, updated_at)
      values (v_id, d->>'title', coalesce(d->>'term', ''), coalesce((d->>'sort_order')::int, 0), coalesce((d->>'published')::boolean, false), now())
      on conflict (id) do update set title = excluded.title, term = excluded.term, sort_order = excluded.sort_order, published = excluded.published, updated_at = now();
  elsif k = 'chapter' then
    insert into public.content_chapters(id, arc_id, title, unit, zone, sort_order, published, updated_at)
      values (v_id, d->>'arc_id', d->>'title', coalesce(d->>'unit', ''), coalesce(d->>'zone', ''), coalesce((d->>'sort_order')::int, 0), coalesce((d->>'published')::boolean, false), now())
      on conflict (id) do update set arc_id = excluded.arc_id, title = excluded.title, unit = excluded.unit, zone = excluded.zone,
        sort_order = excluded.sort_order, published = excluded.published, updated_at = now();
  elsif k = 'npc' then
    if jsonb_typeof(coalesce(d->'dialogue', '{}')) <> 'object' then raise exception 'Dialogue must be an object.'; end if;
    insert into public.npc_defs(id, name, portrait_url, zone, spot, dialogue, published, updated_at)
      values (v_id, coalesce(d->>'name', d->>'title'), coalesce(d->>'portrait_url', ''), coalesce(d->>'zone', ''), coalesce(d->>'spot', ''),
              coalesce(d->'dialogue', '{"start":null,"nodes":{}}'), coalesce((d->>'published')::boolean, false), now())
      on conflict (id) do update set name = excluded.name, portrait_url = excluded.portrait_url, zone = excluded.zone, spot = excluded.spot,
        dialogue = excluded.dialogue, published = excluded.published, updated_at = now();
  elsif k = 'quest' then
    if jsonb_typeof(coalesce(d->'steps', '[]')) <> 'array' then raise exception 'Steps must be a list.'; end if;
    insert into public.content_quests(id, chapter_id, kind, title, summary, giver_npc_id, requires, steps, rewards, published, updated_at)
      values (v_id, nullif(d->>'chapter_id', ''), coalesce(nullif(d->>'kind', ''), 'side'), d->>'title', coalesce(d->>'summary', ''), nullif(d->>'giver_npc_id', ''),
              d->'requires', coalesce(d->'steps', '[]'), coalesce(d->'rewards', '[]'), coalesce((d->>'published')::boolean, false), now())
      on conflict (id) do update set chapter_id = excluded.chapter_id, kind = excluded.kind, title = excluded.title, summary = excluded.summary,
        giver_npc_id = excluded.giver_npc_id, requires = excluded.requires, steps = excluded.steps, rewards = excluded.rewards,
        published = excluded.published, updated_at = now();
  else raise exception 'Unknown content kind.';
  end if;
  return jsonb_build_object('ok', true, 'kind', k, 'id', v_id);
end $$;

create or replace function public.api_admin_content_delete(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare k text := coalesce(p->>'kind', ''); v_id text := coalesce(p->>'id', '');
begin
  if k = 'arc' then delete from public.content_arcs where id = v_id;
  elsif k = 'chapter' then delete from public.content_chapters where id = v_id;
  elsif k = 'npc' then delete from public.npc_defs where id = v_id;
  elsif k = 'quest' then delete from public.content_quests where id = v_id;
  else raise exception 'Unknown content kind.'; end if;
  return jsonb_build_object('ok', true);
end $$;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('api_world_spend_xp','api_shrine_status','api_trial_catalog','api_bounty_board','api_accept_bounty',
             'api_content_published','api_admin_trial_banks','api_admin_save_trial_bank','api_admin_delete_trial_bank','api_admin_bounties',
             'api_admin_save_bounty','api_admin_close_bounty','api_admin_content_list','api_admin_content_save','api_admin_content_delete') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
