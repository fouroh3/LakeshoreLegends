-- Starting a battle for one class (no pair) was refused whenever ANY other battle was active, because the
-- empty pair value matched the empty pair_to of the other battle's leader row. Ignore an empty pair.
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

revoke all on function public.api_battle_start(jsonb) from public, anon, authenticated;
grant execute on function public.api_battle_start(jsonb) to service_role;
