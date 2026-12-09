-- Battle control, HP, boss and guild-action API functions.
-- Every function here is service-role only; teacher authorization happens in the
-- game-api Edge Function before any teacher-only function is called.

create or replace function public.ll_student_name(p_student_id text) returns text
language sql stable set search_path = ''
as $$
  select public.ll_roster_name(s.first_name, s.last_name) from public.students s where s.student_id = p_student_id
$$;

-- ---------------------------------------------------------------------------
-- HP: redefine apply_hp_batch so results carry baseHP like the Apps Script API.
-- ---------------------------------------------------------------------------
create or replace function public.apply_hp_batch(
  p_request_id text,
  p_session_id text,
  p_entries jsonb,
  p_note text default ''
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_fingerprint text;
  v_existing public.mutation_receipts%rowtype;
  v_entry jsonb;
  v_student_id text;
  v_delta integer;
  v_before integer;
  v_after integer;
  v_base integer;
  v_results jsonb := '[]'::jsonb;
  v_result jsonb;
  v_count integer;
  v_distinct_count integer;
begin
  if coalesce(p_request_id, '') = '' or jsonb_typeof(p_entries) <> 'array' or jsonb_array_length(p_entries) = 0 then
    raise exception 'Missing request ID or HP entries';
  end if;
  select count(*), count(distinct coalesce(value->>'studentId', value->>'student_id', ''))
    into v_count, v_distinct_count from jsonb_array_elements(p_entries);
  if v_count <> v_distinct_count then raise exception 'Duplicate student in HP batch'; end if;
  v_fingerprint := md5(concat_ws('|', coalesce(p_session_id, ''), p_entries::text, coalesce(p_note, '')));

  insert into public.mutation_receipts(operation, request_id, request_fingerprint)
  values ('hp_batch', p_request_id, v_fingerprint)
  on conflict (operation, request_id) do nothing;
  if not found then
    select * into v_existing from public.mutation_receipts
      where operation = 'hp_batch' and request_id = p_request_id;
    if v_existing.request_fingerprint <> v_fingerprint then
      raise exception 'Request ID was already used for a different HP action';
    end if;
    return coalesce(v_existing.result, jsonb_build_object('ok', true)) || jsonb_build_object('deduped', true);
  end if;

  perform ps.student_id from public.player_state ps
    where ps.student_id in (
      select coalesce(value->>'studentId', value->>'student_id', '')
      from jsonb_array_elements(p_entries)
    ) order by ps.student_id for update;

  for v_entry in select value from jsonb_array_elements(p_entries) loop
    v_student_id := coalesce(v_entry->>'studentId', v_entry->>'student_id', '');
    v_delta := coalesce((v_entry->>'delta')::integer, 0);
    if v_student_id = '' or v_delta = 0 then raise exception 'Invalid HP entry'; end if;
    select base_hp, current_hp into v_base, v_before from public.player_state where student_id = v_student_id;
    if not found then raise exception 'Player state not found for %', v_student_id; end if;
    v_after := greatest(0, least(v_base, v_before + v_delta));
    update public.player_state set current_hp = v_after, updated_at = now() where student_id = v_student_id;
    insert into public.hp_transactions(request_id, session_id, student_id, delta, before_hp, after_hp, note)
    values (p_request_id || ':' || v_student_id, coalesce(p_session_id, ''), v_student_id, v_delta, v_before, v_after, coalesce(v_entry->>'note', p_note, ''));
    v_results := v_results || jsonb_build_array(jsonb_build_object(
      'studentId', v_student_id, 'baseHP', v_base, 'before', v_before, 'after', v_after, 'delta', v_delta));
  end loop;

  v_result := jsonb_build_object('ok', true, 'requestId', p_request_id, 'sessionId', coalesce(p_session_id, ''),
    'count', v_count, 'results', v_results, 'hpLastWriteIso', now(), 'now', now());
  update public.mutation_receipts set result = v_result where operation = 'hp_batch' and request_id = p_request_id;
  return v_result;
end;
$$;

-- Restore boss deltas' dedupe flag shape as well.
create or replace function public.apply_boss_delta(
  p_request_id text,
  p_boss_instance_id text,
  p_boss_key text,
  p_delta integer,
  p_action_type text default 'ATTACK',
  p_round integer default null,
  p_homeroom text default '',
  p_guild text default '',
  p_source text default ''
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_fingerprint text;
  v_existing public.mutation_receipts%rowtype;
  v_boss public.boss_instances%rowtype;
  v_after integer;
  v_result jsonb;
begin
  if coalesce(p_request_id, '') = '' or coalesce(p_boss_instance_id, '') = '' or coalesce(p_delta, 0) = 0 then
    raise exception 'Missing request ID, boss instance, or nonzero delta';
  end if;
  v_fingerprint := md5(concat_ws('|', p_boss_instance_id, p_boss_key, p_delta, p_action_type, p_round, p_homeroom, p_guild));

  insert into public.mutation_receipts(operation, request_id, request_fingerprint)
  values ('boss_delta', p_request_id, v_fingerprint)
  on conflict (operation, request_id) do nothing;
  if not found then
    select * into v_existing from public.mutation_receipts
      where operation = 'boss_delta' and request_id = p_request_id;
    if v_existing.request_fingerprint <> v_fingerprint then
      raise exception 'Request ID was already used for a different boss action';
    end if;
    return coalesce(v_existing.result, jsonb_build_object('ok', true)) || jsonb_build_object('deduped', true);
  end if;

  select * into v_boss from public.boss_instances
    where boss_instance_id = p_boss_instance_id for update;
  if not found then raise exception 'Boss instance not found'; end if;

  v_after := greatest(0, least(v_boss.max_hp, v_boss.current_hp + p_delta));
  update public.boss_instances set current_hp = v_after, updated_at = now()
    where boss_instance_id = p_boss_instance_id;
  insert into public.boss_events(request_id, boss_instance_id, boss_key, action_type, round, homeroom, guild, delta, new_hp, source)
  values (p_request_id, p_boss_instance_id, coalesce(nullif(p_boss_key, ''), v_boss.boss_key), upper(coalesce(p_action_type, 'ATTACK')), p_round, coalesce(p_homeroom, ''), coalesce(p_guild, ''), p_delta, v_after, coalesce(p_source, ''));

  v_result := jsonb_build_object(
    'ok', true, 'requestId', p_request_id, 'bossInstanceId', p_boss_instance_id,
    'bossKey', coalesce(nullif(p_boss_key, ''), v_boss.boss_key), 'bossName', v_boss.boss_name,
    'maxHP', v_boss.max_hp, 'currentHP', v_after, 'updatedAt', now()
  );
  update public.mutation_receipts set result = v_result where operation = 'boss_delta' and request_id = p_request_id;
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Battle control derived fields (syncBattleControlDerivedFields_ + boss + sessions)
-- ---------------------------------------------------------------------------
create or replace function public.ll_battle_sync_derived() returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  -- One UPDATE reads a consistent pre-update snapshot, matching the sheet logic.
  with snap as (
    select c.homeroom, c.status, c.quest, c.round, c.turn, c.pair_to, c.active_battle_session_id,
      case when c.pair_to <> '' and c.pair_to <> c.homeroom and t.homeroom is not null and t.pair_to = ''
           then c.pair_to else c.homeroom end as leader
    from public.battle_controls c
    left join public.battle_controls t on t.homeroom = c.pair_to
  ), eff as (
    select s.homeroom, s.status, s.leader, (s.leader <> s.homeroom) as is_follower,
      case when s.leader <> s.homeroom then l.quest else s.quest end as eq,
      case when s.leader <> s.homeroom then l.round else s.round end as er,
      case when s.leader <> s.homeroom then l.turn else s.turn end as et,
      case when s.leader <> s.homeroom then l.active_battle_session_id else s.active_battle_session_id end as own_sid
    from snap s join public.battle_controls l on l.homeroom = s.leader
  ), calc as (
    select e.*,
      case when e.status in ('ACTIVE','PAUSED') and e.eq <> ''
           then coalesce(nullif(e.own_sid, ''), 'battle_' || e.leader || '_' || public.ll_quest_to_boss_key(e.eq))
           else '' end as sid
    from eff e
  )
  update public.battle_controls c set
    leader_homeroom = k.leader,
    active_battle_session_id = k.sid,
    boss_key = case when k.status = 'ACTIVE' and k.eq <> '' then public.ll_quest_to_boss_key(k.eq) else '' end,
    boss_instance_id = case when k.sid <> '' and k.status = 'ACTIVE' then 'boss_' || k.sid else '' end,
    current_state_summary = case
      when k.status <> 'ACTIVE' then 'Inactive'
      when k.is_follower then 'Paired to ' || k.leader || ' - DO NOT EDIT'
      when k.eq = '' then 'Active - choose quest'
      when k.et = 'BOSS' then 'Boss Turn'
      when k.et = 'GUILD' then 'Guild Turn - all guilds may act'
      else 'Active' end,
    quest = case when k.is_follower then k.eq else c.quest end,
    round = case when k.is_follower then k.er else c.round end,
    turn = case when k.is_follower then k.et else c.turn end,
    last_updated = now()
  from calc k where k.homeroom = c.homeroom;

  -- Boss instances for every active leader. Existing HP is never reset by a sync.
  insert into public.boss_instances(boss_instance_id, boss_key, boss_name, max_hp, current_hp)
  select c.boss_instance_id, c.boss_key, public.ll_boss_name_from_key(c.boss_key), 2000, 2000
  from public.battle_controls c
  where c.status = 'ACTIVE' and c.leader_homeroom = c.homeroom and c.boss_instance_id <> '' and c.boss_key <> ''
  on conflict (boss_instance_id) do update
    set boss_key = excluded.boss_key, boss_name = excluded.boss_name, updated_at = now();

  -- Battle sessions mirror the running battles; sessions with no control rows are ended.
  insert into public.battle_sessions(session_id, leader_homeroom, homerooms, quest, status, round, turn, boss_key, boss_instance_id)
  select c.active_battle_session_id,
         max(c.leader_homeroom),
         array_agg(c.homeroom order by c.homeroom),
         max(c.quest) filter (where c.leader_homeroom = c.homeroom),
         case when bool_or(c.status = 'ACTIVE') then 'ACTIVE' else 'PAUSED' end,
         max(c.round) filter (where c.leader_homeroom = c.homeroom),
         coalesce(max(c.turn) filter (where c.leader_homeroom = c.homeroom), 'BOSS'),
         public.ll_quest_to_boss_key(max(c.quest) filter (where c.leader_homeroom = c.homeroom)),
         'boss_' || c.active_battle_session_id
  from public.battle_controls c
  where c.active_battle_session_id <> '' and c.leader_homeroom <> ''
  group by c.active_battle_session_id
  on conflict (session_id) do update set
    leader_homeroom = excluded.leader_homeroom, homerooms = excluded.homerooms, quest = excluded.quest,
    status = excluded.status, round = excluded.round, turn = excluded.turn, boss_key = excluded.boss_key,
    boss_instance_id = excluded.boss_instance_id, ended_at = null, updated_at = now();

  update public.battle_sessions s set status = 'ENDED', ended_at = coalesce(s.ended_at, now()), updated_at = now()
  where s.status <> 'ENDED'
    and not exists (select 1 from public.battle_controls c where c.active_battle_session_id = s.session_id);
end;
$$;

create or replace function public.ll_battle_control_json() returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'now', now(), 'rows', coalesce(jsonb_agg(jsonb_build_object(
    'homeroom', c.homeroom, 'status', c.status, 'quest', c.quest, 'round', c.round, 'turn', c.turn,
    'pairTo', c.pair_to, 'leaderHomeroom', c.leader_homeroom,
    'activeBattleSessionId', c.active_battle_session_id, 'sessionId', c.active_battle_session_id,
    'bossKey', c.boss_key, 'bossInstanceId', c.boss_instance_id,
    'currentStateSummary', c.current_state_summary, 'lastUpdated', c.last_updated,
    'guildAttacks', case when c.turn = 'GUILD' then 'OPEN' else 'CLOSED' end
  ) order by c.homeroom), '[]'::jsonb))
  from public.battle_controls c
$$;

create or replace function public.api_battle_control() returns jsonb
language sql stable security definer set search_path = ''
as $$ select public.ll_battle_control_json() $$;

create or replace function public.api_battle_context(p_homeroom text) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare r public.battle_controls%rowtype; l public.battle_controls%rowtype;
begin
  select * into r from public.battle_controls where homeroom = public.ll_norm_text(p_homeroom);
  if not found then raise exception 'Homeroom not found in Battle_Control: %', p_homeroom; end if;
  select * into l from public.battle_controls where homeroom = coalesce(nullif(r.leader_homeroom, ''), r.homeroom);
  if not found then l := r; end if;
  return jsonb_build_object('ok', true, 'homeroom', r.homeroom, 'leaderHomeroom', coalesce(nullif(r.leader_homeroom, ''), r.homeroom),
    'activeBattleSessionId', l.active_battle_session_id, 'bossKey', l.boss_key, 'bossInstanceId', l.boss_instance_id,
    'round', l.round, 'turn', l.turn, 'quest', l.quest, 'status', l.status, 'now', now());
end $$;

-- ---------------------------------------------------------------------------
-- Regular-battle teacher actions (all serialized by one advisory lock)
-- ---------------------------------------------------------------------------
create or replace function public.ll_clear_battle_row(p_homeroom text) returns void
language sql security definer set search_path = ''
as $$
  update public.battle_controls set status = 'INACTIVE', quest = '', round = 1, turn = 'BOSS', pair_to = '',
    leader_homeroom = '', active_battle_session_id = '', boss_key = '', boss_instance_id = '',
    current_state_summary = 'Inactive', last_updated = now()
  where homeroom = p_homeroom
$$;

create or replace function public.api_battle_start(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_leader text := public.ll_norm_text(coalesce(p->>'homeroom', p->>'leaderHomeroom', ''));
  v_pair text := public.ll_norm_text(coalesce(p->>'pairTo', ''));
  v_quest text := public.ll_norm_text(coalesce(p->>'quest', ''));
  v_turn text := upper(public.ll_norm_text(coalesce(nullif(p->>'turn', ''), 'GUILD')));
  v_hp integer := greatest(0, floor(public.ll_num(p->>'bossHP', 0))::integer);
  v_sid text; v_names text; v_boss text; v_hp_result jsonb;
  r record;
begin
  if v_leader = '' then raise exception 'Missing homeroom.'; end if;
  if v_quest = '' then raise exception 'Missing quest.'; end if;
  if v_pair <> '' and v_pair = v_leader then raise exception 'Pair class must be different from the leader class.'; end if;
  if v_turn not in ('BOSS','GUILD') then raise exception 'Turn must be BOSS or GUILD.'; end if;

  perform pg_advisory_xact_lock(7001);
  if not exists (select 1 from public.battle_controls where homeroom = v_leader) then
    raise exception 'Homeroom not found in Battle_Control: %', v_leader;
  end if;
  if v_pair <> '' and not exists (select 1 from public.battle_controls where homeroom = v_pair) then
    raise exception 'Paired homeroom not found in Battle_Control: %', v_pair;
  end if;

  select string_agg(distinct c.homeroom, ', ') into v_names from public.battle_controls c
  where c.status in ('ACTIVE','PAUSED')
    and (c.homeroom in (v_leader, nullif(v_pair, '')) or c.pair_to in (v_leader, nullif(v_pair, '')) or c.leader_homeroom in (v_leader, nullif(v_pair, '')));
  if v_names is not null then
    raise exception 'Cannot start battle: % already belong to an active or paused battle. End that battle first.', v_names;
  end if;

  for r in select homeroom from public.battle_controls
           where homeroom in (v_leader, v_pair) or pair_to = v_leader or leader_homeroom = v_leader loop
    perform public.ll_clear_battle_row(r.homeroom);
  end loop;

  v_sid := 'battle_' || v_leader || '_' || public.ll_quest_to_boss_key(v_quest) || '_' || replace(gen_random_uuid()::text, '-', '');
  update public.battle_controls set status = 'ACTIVE', quest = v_quest, round = 1, turn = v_turn, pair_to = '',
    leader_homeroom = v_leader, active_battle_session_id = v_sid, last_updated = now() where homeroom = v_leader;
  if v_pair <> '' then
    update public.battle_controls set status = 'ACTIVE', quest = v_quest, round = 1, turn = v_turn, pair_to = v_leader,
      leader_homeroom = v_leader, active_battle_session_id = v_sid, last_updated = now() where homeroom = v_pair;
  end if;
  perform public.ll_battle_sync_derived();

  if v_hp > 0 then
    select boss_instance_id into v_boss from public.battle_controls where homeroom = v_leader;
    if coalesce(v_boss, '') <> '' then
      update public.boss_instances set max_hp = v_hp, current_hp = v_hp, updated_at = now() where boss_instance_id = v_boss;
      v_hp_result := jsonb_build_object('ok', true, 'bossInstanceId', v_boss, 'maxHP', v_hp, 'currentHP', v_hp);
    end if;
  end if;

  return jsonb_build_object('ok', true, 'started', true, 'sessionId', v_sid, 'bossHP', case when v_hp > 0 then to_jsonb(v_hp) else '""'::jsonb end,
    'bossHpResult', v_hp_result, 'battle', public.ll_battle_control_json(), 'now', now());
end $$;

-- Rows belonging to a session (by session id or boss instance id), locked.
create or replace function public.ll_battle_session_rows(p_session text) returns setof public.battle_controls
language plpgsql security definer set search_path = ''
as $$
declare v_sid text := public.ll_norm_text(p_session);
begin
  if v_sid = '' then raise exception 'Missing battle session.'; end if;
  perform pg_advisory_xact_lock(7001);
  if not exists (select 1 from public.battle_controls where active_battle_session_id = v_sid or boss_instance_id = v_sid) then
    raise exception 'No Battle_Control rows found for session: %', v_sid;
  end if;
  return query select * from public.battle_controls where active_battle_session_id = v_sid or boss_instance_id = v_sid for update;
end $$;

create or replace function public.api_battle_advance(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_sid text := coalesce(p->>'sessionId', p->>'activeBattleSessionId', '');
  v_turn text := upper(public.ll_norm_text(coalesce(nullif(p->>'turn', ''), 'GUILD')));
  v_round integer;
begin
  if v_turn not in ('BOSS','GUILD') then raise exception 'Turn must be BOSS or GUILD.'; end if;
  select coalesce((select m.round from public.ll_battle_session_rows(v_sid) m where m.leader_homeroom = m.homeroom limit 1),
                  (select m.round from public.ll_battle_session_rows(v_sid) m limit 1)) + 1 into v_round;
  update public.battle_controls set round = v_round, turn = v_turn, last_updated = now()
    where active_battle_session_id = public.ll_norm_text(v_sid) or boss_instance_id = public.ll_norm_text(v_sid);
  perform public.ll_battle_sync_derived();
  return jsonb_build_object('ok', true, 'advanced', true, 'round', v_round, 'turn', v_turn,
    'battle', public.ll_battle_control_json(), 'now', now());
end $$;

create or replace function public.api_battle_set_turn(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_sid text := coalesce(p->>'sessionId', p->>'activeBattleSessionId', '');
  v_turn text := upper(public.ll_norm_text(coalesce(p->>'turn', '')));
begin
  if v_turn not in ('BOSS','GUILD') then raise exception 'Turn must be BOSS or GUILD.'; end if;
  perform 1 from public.ll_battle_session_rows(v_sid) limit 1;
  update public.battle_controls set turn = v_turn, last_updated = now()
    where active_battle_session_id = public.ll_norm_text(v_sid) or boss_instance_id = public.ll_norm_text(v_sid);
  perform public.ll_battle_sync_derived();
  return jsonb_build_object('ok', true, 'turn', v_turn, 'battle', public.ll_battle_control_json(), 'now', now());
end $$;

create or replace function public.api_battle_pause(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_sid text := coalesce(p->>'sessionId', p->>'activeBattleSessionId', '');
begin
  perform 1 from public.ll_battle_session_rows(v_sid) limit 1;
  update public.battle_controls set status = 'PAUSED', last_updated = now()
    where active_battle_session_id = public.ll_norm_text(v_sid) or boss_instance_id = public.ll_norm_text(v_sid);
  perform public.ll_battle_sync_derived();
  return jsonb_build_object('ok', true, 'paused', true, 'battle', public.ll_battle_control_json(), 'now', now());
end $$;

create or replace function public.api_battle_resume(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_sid text := coalesce(p->>'sessionId', p->>'activeBattleSessionId', '');
begin
  perform 1 from public.ll_battle_session_rows(v_sid) limit 1;
  update public.battle_controls set status = 'ACTIVE', last_updated = now()
    where active_battle_session_id = public.ll_norm_text(v_sid) or boss_instance_id = public.ll_norm_text(v_sid);
  perform public.ll_battle_sync_derived();
  return jsonb_build_object('ok', true, 'resumed', true, 'battle', public.ll_battle_control_json(), 'now', now());
end $$;

create or replace function public.api_battle_end(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_sid text := coalesce(p->>'sessionId', p->>'activeBattleSessionId', ''); r record;
begin
  for r in select homeroom from public.ll_battle_session_rows(v_sid) loop
    perform public.ll_clear_battle_row(r.homeroom);
  end loop;
  perform public.ll_battle_sync_derived();
  return jsonb_build_object('ok', true, 'ended', true, 'battle', public.ll_battle_control_json(), 'now', now());
end $$;

create or replace function public.api_battle_sync() returns jsonb
language plpgsql security definer set search_path = ''
as $$
begin
  perform pg_advisory_xact_lock(7001);
  perform public.ll_battle_sync_derived();
  return jsonb_build_object('ok', true, 'derived', jsonb_build_object('ok', true, 'synced', true, 'at', now()),
    'battle', public.ll_battle_control_json(), 'now', now());
end $$;

-- ---------------------------------------------------------------------------
-- HP API (log / logbatch) with the active-battle checks inside the transaction
-- ---------------------------------------------------------------------------
create or replace function public.api_hp_log(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_session text := public.ll_norm_text(coalesce(p->>'sessionId', ''));
  v_note text := public.ll_norm_text(coalesce(p->>'note', ''));
  v_request text := public.ll_norm_text(coalesce(p->>'requestId', ''));
  v_entries jsonb;
  v_cleaned jsonb;
  v_ids text[];
  v_allowed text[];
  v_ok_count integer;
  v_result jsonb;
begin
  if v_session = '' then raise exception 'Missing sessionId'; end if;
  if jsonb_typeof(p->'entries') = 'array' then v_entries := p->'entries';
  elsif coalesce(p->>'studentId', '') <> '' then
    v_entries := jsonb_build_array(jsonb_build_object('studentId', p->>'studentId', 'delta', p->'delta', 'note', p->>'note'));
  else v_entries := '[]'::jsonb; end if;
  if jsonb_array_length(v_entries) = 0 then raise exception 'Missing entries'; end if;

  select coalesce(jsonb_agg(jsonb_build_object('studentId', sid, 'delta', d, 'note', n)), '[]'::jsonb)
  into v_cleaned
  from (
    select public.ll_norm_id(e->>'studentId') as sid,
           round(public.ll_num(e->>'delta', 0))::integer as d,
           public.ll_norm_text(coalesce(nullif(e->>'note', ''), v_note)) as n
    from jsonb_array_elements(v_entries) e
  ) x where sid <> '' and d <> 0;
  if jsonb_array_length(v_cleaned) = 0 then raise exception 'No valid entries'; end if;

  -- Share-lock the battle rows so the battle cannot end/pause mid-write.
  select array_agg(homeroom) into v_allowed from (
    select homeroom from public.battle_controls
    where active_battle_session_id = v_session and status = 'ACTIVE' for share) b;
  if v_allowed is null then raise exception 'No active battle is available for this session.'; end if;

  select array_agg(e->>'studentId') into v_ids from jsonb_array_elements(v_cleaned) e;
  select count(*) into v_ok_count from public.students s
    where s.student_id = any (v_ids) and s.roster_status = 'ACTIVE' and s.homeroom = any (v_allowed);
  if v_ok_count <> cardinality(v_ids) then
    raise exception 'HP entries do not match the active battle roster.';
  end if;

  v_result := public.apply_hp_batch(coalesce(nullif(v_request, ''), 'auto:' || gen_random_uuid()::text), v_session, v_cleaned, v_note);
  if coalesce(jsonb_typeof(p->'entries'), '') <> 'array' and jsonb_array_length(v_cleaned) = 1 then
    v_result := v_result || jsonb_build_object('studentId', v_ids[1],
      'baseHP', v_result->'results'->0->'baseHP', 'before', v_result->'results'->0->'before', 'after', v_result->'results'->0->'after');
  end if;
  return v_result;
end $$;

create or replace function public.api_hp_all() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true,
    'hp', coalesce(jsonb_agg(jsonb_build_object('studentId', ps.student_id, 'baseHP', ps.base_hp, 'currentHP', ps.current_hp)
                             order by ps.student_id), '[]'::jsonb),
    'hpLastWriteIso', (select max(created_at) from public.hp_transactions),
    'now', now())
  from public.player_state ps join public.students s on s.student_id = ps.student_id and s.roster_status = 'ACTIVE'
$$;

create or replace function public.api_guild_totals(p_homeroom text default '') returns jsonb
language sql stable security definer set search_path = ''
as $$
  with t as (
    select s.homeroom as "Homeroom", coalesce(nullif(s.guild, ''), 'Unguilded') as "Guild",
           count(*)::int as "Members", sum(ps.base_hp)::int as "TotalBaseHP", sum(ps.current_hp)::int as "TotalCurrentHP"
    from public.students s join public.player_state ps on ps.student_id = s.student_id
    where s.roster_status = 'ACTIVE' and (coalesce(p_homeroom, '') = '' or s.homeroom = p_homeroom)
    group by 1, 2
  )
  select jsonb_build_object('ok', true, 'updatedAt', now(), 'rows', coalesce(jsonb_agg(jsonb_build_object(
    'UpdatedAt', now(), 'Homeroom', "Homeroom", 'Guild', "Guild", 'Members', "Members",
    'TotalBaseHP', "TotalBaseHP", 'TotalCurrentHP', "TotalCurrentHP",
    'PctHP', case when "TotalBaseHP" > 0 then round("TotalCurrentHP"::numeric / "TotalBaseHP", 4) else 0 end
  ) order by "Homeroom", "Guild"), '[]'::jsonb)) from t
$$;

-- ---------------------------------------------------------------------------
-- Boss
-- ---------------------------------------------------------------------------
create or replace function public.api_boss_state(p_instance text, p_key text default '') returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_id text := public.ll_norm_text(p_instance); b public.boss_instances%rowtype; v_key text := public.ll_norm_text(p_key);
begin
  if v_id = '' then raise exception 'Missing bossInstanceId'; end if;
  select * into b from public.boss_instances where boss_instance_id = v_id;
  if not found then
    -- A boss row may only be (re)created for an instance the battle controls actually own.
    perform 1 from public.battle_controls where boss_instance_id = v_id and status = 'ACTIVE';
    if not found then raise exception 'Boss instance not found.'; end if;
    insert into public.boss_instances(boss_instance_id, boss_key, boss_name, max_hp, current_hp)
    values (v_id, v_key, public.ll_boss_name_from_key(v_key), 2000, 2000) on conflict (boss_instance_id) do nothing;
    select * into b from public.boss_instances where boss_instance_id = v_id;
  end if;
  return jsonb_build_object('ok', true, 'now', now(), 'boss', jsonb_build_object(
    'bossInstanceId', b.boss_instance_id, 'bossKey', b.boss_key, 'bossName', b.boss_name,
    'maxHP', b.max_hp, 'currentHP', b.current_hp, 'updatedAt', b.updated_at));
end $$;

create or replace function public.api_boss_delta(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_request text := public.ll_norm_text(coalesce(p->>'requestId', ''));
  v_instance text := public.ll_norm_text(coalesce(p->>'bossInstanceId', ''));
  v_key text := public.ll_norm_text(coalesce(p->>'bossKey', ''));
  v_delta integer := round(public.ll_num(p->>'delta', 0))::integer;
  v_homeroom text := public.ll_norm_text(coalesce(p->>'homeroom', ''));
  v_guild text := public.ll_norm_text(coalesce(p->>'guild', ''));
  v_round integer := floor(public.ll_num(p->>'round', 0))::integer;
  v_action text := upper(coalesce(nullif(public.ll_norm_text(p->>'actionType'), ''), 'ATTACK'));
  c public.battle_controls%rowtype;
  v_receipt jsonb;
begin
  if v_instance = '' then raise exception 'Missing bossInstanceId'; end if;
  if v_delta = 0 then raise exception 'Invalid delta'; end if;
  if v_request = '' then raise exception 'Missing requestId'; end if;

  -- A retried request returns its original result even if the round has since moved on.
  select result into v_receipt from public.mutation_receipts where operation = 'boss_delta' and request_id = v_request;
  if v_receipt is null then
    if v_homeroom = '' then raise exception 'Missing battle context.'; end if;
    -- The share lock blocks a concurrent turn/round change until this attack commits.
    select * into c from public.battle_controls where homeroom = v_homeroom for share;
    if not found or c.status <> 'ACTIVE' then raise exception 'No active battle is available for this homeroom.'; end if;
    if c.turn <> 'GUILD' then raise exception 'Boss attacks are closed during Boss Turn.'; end if;
    if v_round <> c.round then raise exception 'This attack belongs to a different round.'; end if;
    if c.boss_instance_id <> v_instance then raise exception 'Boss does not match the active battle.'; end if;
    if v_guild <> '' and not public.ll_valid_guild(v_guild) then raise exception 'Invalid guild.'; end if;
  end if;
  return public.apply_boss_delta(v_request, v_instance, v_key, v_delta, v_action, nullif(v_round, 0), v_homeroom, v_guild,
    public.ll_norm_text(coalesce(p->>'source', '')));
end $$;

-- ---------------------------------------------------------------------------
-- Guild actions (replaces the Firestore guildActions collection)
-- ---------------------------------------------------------------------------
create or replace function public.api_guild_action_submit(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_session text := public.ll_norm_text(coalesce(p->>'sessionId', ''));
  v_homeroom text := public.ll_norm_text(coalesce(p->>'homeroom', ''));
  v_guild text := public.ll_norm_text(coalesce(p->>'guild', ''));
  v_action text := upper(public.ll_norm_text(coalesce(p->>'action', '')));
  v_round integer := floor(public.ll_num(p->>'round', 0))::integer;
  ev jsonb := p->'event';
  c public.battle_controls%rowtype;
  v_request text; v_amount integer; v_inserted integer := 0;
begin
  if v_session = '' or v_homeroom = '' then raise exception 'Missing battle context.'; end if;
  if not public.ll_valid_guild(v_guild) then raise exception 'Invalid guild.'; end if;
  if v_action not in ('WAITING','ATTACK','HEAL','STRIKE') then raise exception 'Invalid guild action.'; end if;
  if v_round < 1 then raise exception 'Invalid round.'; end if;

  select * into c from public.battle_controls where homeroom = v_homeroom and active_battle_session_id = v_session for share;
  if not found or c.status <> 'ACTIVE' then raise exception 'No active battle is available for this homeroom.'; end if;
  if c.round <> v_round then raise exception 'This action belongs to a different round.'; end if;

  insert into public.guild_actions(session_id, round, homeroom, guild, action, updated_at)
  values (v_session, v_round, v_homeroom, v_guild, v_action, now())
  on conflict (session_id, round, homeroom, guild) do update set action = excluded.action, updated_at = now();

  if ev is not null and jsonb_typeof(ev) = 'object' then
    if v_action = 'WAITING' then raise exception 'A waiting status cannot carry an event.'; end if;
    v_request := public.ll_norm_text(coalesce(ev->>'requestId', ''));
    if v_request = '' then raise exception 'Missing event requestId.'; end if;
    v_amount := greatest(0, round(public.ll_num(ev->>'amount', 0))::integer);
    insert into public.guild_action_events(request_id, session_id, round, homeroom, guild, action, amount, targets)
    values (v_request, v_session, v_round, v_homeroom, v_guild, v_action, v_amount,
            case when jsonb_typeof(ev->'targets') = 'array' then ev->'targets' else '[]'::jsonb end)
    on conflict (session_id, request_id) do nothing;
    get diagnostics v_inserted = row_count;
  end if;
  return jsonb_build_object('ok', true, 'deduped', (ev is not null and v_inserted = 0), 'now', now());
end $$;

create or replace function public.api_guild_actions_get(p_session text) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'sessionId', public.ll_norm_text(p_session), 'now', now(),
    'actions', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', a.session_id || '_' || a.round || '_' || a.homeroom || '_' || a.guild,
        'sessionId', a.session_id, 'round', a.round, 'homeroom', a.homeroom, 'guild', a.guild,
        'action', a.action, 'updatedAt', a.updated_at,
        'history', coalesce((
          select jsonb_agg(jsonb_build_object('action', e.action, 'round', e.round, 'amount', e.amount,
            'requestId', e.request_id, 'targets', e.targets, 'at', (extract(epoch from e.created_at) * 1000)::bigint)
            order by e.created_at)
          from public.guild_action_events e
          where e.session_id = a.session_id and e.round = a.round and e.homeroom = a.homeroom and e.guild = a.guild), '[]'::jsonb)
      ) order by a.round, a.homeroom, a.guild)
      from public.guild_actions a where a.session_id = public.ll_norm_text(p_session)), '[]'::jsonb))
$$;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
