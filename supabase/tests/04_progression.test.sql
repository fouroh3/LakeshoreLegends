-- Progression: legacy mirroring, Renown, skill ranks, techniques, equipment, Deeds and Trials.
\set ON_ERROR_STOP on
set role service_role;

create or replace function pg_temp.expect_error(p_sql text, p_fragment text) returns void language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    if position(lower(p_fragment) in lower(sqlerrm)) = 0 then
      raise exception 'expected error containing "%" but got "%"', p_fragment, sqlerrm;
    end if;
    return;
  end;
  raise exception 'expected error containing "%" but statement succeeded', p_fragment;
end $$;

-- These checks were written for the first pacing (2.5); the default is now 1.0, see 20261229190000_balance.sql.
update public.progression_settings set renown_multiplier = 2.5 where id;

do $$
declare r jsonb; v_attempt bigint; v_answers jsonb := '{}'; q record;
begin
  assert (select count(*) from public.skill_defs) = 21, 'seeded 21 skills';
  assert (select count(*) from public.technique_defs) = 42, 'seeded 42 techniques';

  perform public.api_admin_import_students('{"students":[
    {"first":"Ada","last":"Archer","homeroom":"8-3","guild":"Scholars"},
    {"first":"Ben","last":"Blake","homeroom":"8-3","guild":"Blades"}]}');

  -- Legacy arrays mirror into player_skills, plus the guild's signature skill.
  update public.player_state set roster_skills = array['Investigation'], purchased_skills = array['Sleight of Hand'],
    inventory = '["phoenix_feather","phoenix_feather","Amulet of Insight","fate_mind_fog"]'::jsonb
    where student_id = '8-3-001';
  assert (select array_agg(skill_id order by skill_id) from public.player_skills where student_id = '8-3-001')
    = array['history','investigation','sleight-of-hand'], 'mirrored skills + Scholars signature';
  assert (select qty from public.player_items where student_id = '8-3-001' and item_key = 'phoenix_feather') = 2, 'item qty';
  assert (select item_id from public.player_items where student_id = '8-3-001' and item_key = 'Amulet of Insight') = 'amulet_of_insight', 'name resolves to id';
  assert (select slot from public.player_items where student_id = '8-3-001' and item_key = 'fate_mind_fog') = 'fate', 'fate slot';

  -- Dashboard removes a skill: mirror follows.
  update public.player_state set purchased_skills = '{}' where student_id = '8-3-001';
  assert not exists (select 1 from public.player_skills where student_id = '8-3-001' and skill_id = 'sleight-of-hand'), 'removed skill';

  -- Deeds award XP, tokens and items, and count toward Renown.
  r := public.api_teacher_award_deed('{"studentIds":["8-3-001"],"xp":50,"tokens":6,"items":["Healing Elixir"],"category":"Assignment","unit":"Ratios","note":"Ratio project","requestId":"deed-1"}');
  assert (r->>'awarded')::int = 1, 'deed awarded';
  r := public.api_teacher_award_deed('{"studentIds":["8-3-001"],"xp":50,"tokens":6,"items":["Healing Elixir"],"category":"Assignment","unit":"Ratios","note":"Ratio project","requestId":"deed-1"}');
  assert (r->>'deduped')::boolean, 'deed dedupe';
  r := public.api_progression_state('{"studentId":"8-3-001"}');
  assert (r->>'xp')::int = 50 and (r->>'skillTokens')::int = 6, 'balances: ' || r::text;
  assert (r->>'renown')::int = 50 and (r->>'legendRank')::int = 5, 'renown 50 = rank 5';
  assert jsonb_array_length(r->'unseenDeeds') = 1, 'one unseen deed';
  assert (select qty from public.player_items where student_id = '8-3-001' and item_key = 'healing_elixir') = 1, 'deed item';
  perform public.api_mark_deeds_seen('{"studentId":"8-3-001"}');
  assert jsonb_array_length(public.api_progression_state('{"studentId":"8-3-001"}')->'unseenDeeds') = 0, 'deeds seen';

  -- Learning a new skill (rank 1) writes the legacy array too.
  r := public.api_rank_up_skill('{"studentId":"8-3-001","skillId":"arcana","requestId":"ru-1"}');
  assert (r->>'rank')::int = 1 and (r->>'skillTokens')::int = 5, 'learn arcana: ' || r::text;
  assert (select 'Arcana' = any (purchased_skills) from public.player_state where student_id = '8-3-001'), 'legacy array updated';
  perform pg_temp.expect_error($q$select public.api_rank_up_skill('{"studentId":"8-3-001","skillId":"arcana"}')$q$, 'practice');

  -- Signature skill ranks cost one less: History rank 2 = 1 token once practised.
  update public.player_skills set practice = 20 where student_id = '8-3-001' and skill_id = 'history';
  r := public.api_rank_up_skill('{"studentId":"8-3-001","skillId":"history"}');
  assert (r->>'tokensSpent')::int = 1 and (r->>'rank')::int = 2, 'signature discount: ' || r::text;

  -- Techniques: guild and rank checks, then a swap for the swap fee.
  perform pg_temp.expect_error($q$select public.api_unlock_technique('{"studentId":"8-3-001","techniqueId":"blades.cleave"}')$q$, 'another guild');
  perform pg_temp.expect_error($q$select public.api_unlock_technique('{"studentId":"8-3-001","techniqueId":"scholars.counterspell"}')$q$, 'Legend Rank 7');
  r := public.api_unlock_technique('{"studentId":"8-3-001","techniqueId":"scholars.study-the-foe"}');
  assert (r->>'tokensSpent')::int = 2, 'tier 1 costs 2';
  r := public.api_unlock_technique('{"studentId":"8-3-001","techniqueId":"scholars.arcane-bolt"}');
  assert (r->>'tokensSpent')::int = 1, 'swap costs 1';
  assert (select technique_id from public.player_techniques where student_id = '8-3-001' and tier = 1) = 'scholars.arcane-bolt', 'swapped';

  -- Equipment: slot rules, one item per slot.
  perform public.api_equip_item('{"studentId":"8-3-001","itemKey":"Amulet of Insight","slot":"relic1"}');
  perform pg_temp.expect_error($q$select public.api_equip_item('{"studentId":"8-3-001","itemKey":"phoenix_feather","slot":"relic2"}')$q$, 'does not go');
  perform public.api_equip_item('{"studentId":"8-3-001","itemKey":"phoenix_feather","slot":"belt1"}');
  perform public.api_equip_item('{"studentId":"8-3-001","itemKey":"healing_elixir","slot":"belt1"}');
  assert (select slot from public.player_items where student_id = '8-3-001' and item_key = 'phoenix_feather') is null, 'belt1 replaced';
  perform pg_temp.expect_error($q$select public.api_equip_item('{"studentId":"8-3-001","itemKey":"fate_mind_fog","slot":"relic2"}')$q$, 'cleansed');

  -- Trials: answers never leave the database; grading, practice and daily caps.
  insert into public.trial_banks(id, name, unit, skill_id, material_reward, published) values ('ratio-runes', 'Runes of Ratio', 'Ratios', 'arcana', '[{"material":"moonpetal","qty":1}]', true);
  insert into public.trial_questions(bank_id, question_type, prompt, answer, choices, tolerance) values
    ('ratio-runes','number','3 per 2 vials; how many for 8 vials?','12','{}',0),
    ('ratio-runes','choice','Which equals 4:6?','2:3','{2:3,3:2,4:10,6:4}',0),
    ('ratio-runes','number','Half of 7?','3.5','{}',0.01),
    ('ratio-runes','text','Name for a:b','ratio','{}',0),
    ('ratio-runes','number','10% of 50?','5','{}',0);
  r := public.api_start_trial('{"studentId":"8-3-001","bankId":"ratio-runes"}');
  assert jsonb_array_length(r->'questions') = 5, 'five questions';
  assert not (r::text like '%"answer"%'), 'no answers sent';
  v_attempt := (r->>'attemptId')::bigint;
  for q in select id, answer from public.trial_questions where bank_id = 'ratio-runes' loop
    v_answers := v_answers || jsonb_build_object(q.id::text, case when q.answer = 'ratio' then 'wrong' else ' ' || upper(q.answer) end);
  end loop;
  r := public.api_submit_trial(jsonb_build_object('studentId','8-3-001','attemptId',v_attempt,'answers',v_answers));
  assert (r->>'score')::int = 4 and (r->>'passed')::boolean and (r->>'rewarded')::boolean, 'pass 4/5: ' || r::text;
  assert (r->>'practice')::int = 5, 'practice reward';
  assert (select qty from public.player_materials where student_id = '8-3-001' and material_id = 'moonpetal') = 1, 'material reward';
  perform pg_temp.expect_error(format($q$select public.api_submit_trial('{"studentId":"8-3-001","attemptId":%s,"answers":{}}')$q$, v_attempt), 'already submitted');
  r := public.api_start_trial('{"studentId":"8-3-001","bankId":"ratio-runes"}');
  r := public.api_submit_trial(jsonb_build_object('studentId','8-3-001','attemptId',(r->>'attemptId')::bigint,'answers',v_answers));
  assert (r->>'passed')::boolean and not (r->>'rewarded')::boolean, 'rewarded once per day';

  -- Daily practice cap (30).
  assert public.ll_grant_practice('8-3-001', 'arcana', 100, 'test') = 25, 'cap leaves 25 after 5';
  assert public.ll_grant_practice('8-3-001', 'arcana', 1, 'test') = 0, 'cap reached';

  -- World gates: practice only the first time.
  r := public.api_use_skill_gate('{"studentId":"8-3-002","skillId":"investigation","rank":1,"gateId":"crypt-switch"}');
  assert not (r->>'passed')::boolean, 'Ben lacks Investigation';
  assert (select skill_id from public.player_skills where student_id = '8-3-002') = 'spontaneous', 'Blades signature';

  -- Guild change re-syncs the signature skill.
  update public.students set guild = 'Scouts' where student_id = '8-3-002';
  assert (select array_agg(skill_id) from public.player_skills where student_id = '8-3-002') = array['perception'], 'guild change';
end $$;

select public.ll_wipe_live_data();
do $$ begin
  assert not exists (select 1 from public.player_skills), 'wipe cascades to progression';
end $$;
