-- End-to-end checks of the API functions on a scratch database. Every block raises on failure.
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

-- ---- import & roster lifecycle --------------------------------------------
do $$
declare r jsonb; ids text[];
begin
  r := public.api_admin_import_students('{"students":[
    {"first":"Zed","last":"Zimmer","homeroom":"8-1","guild":"Blades"},
    {"first":"Amy","last":"Adams","homeroom":"8-1"},
    {"first":"Bo","last":"Brown","homeroom":"8-2","guild":"Scouts"},
    {"first":"Cy","last":"Cole","homeroom":"8-10"}]}');
  assert (r->>'imported')::int = 4, 'imported 4';
  select array_agg(x->>'studentId' order by x->>'studentId') into ids from jsonb_array_elements(r->'students') x;
  assert ids = array['8-1-001','8-1-002','8-10-001','8-2-001'], 'alphabetical ids: ' || ids::text;
  assert (select student_id from public.students where last_name = 'Adams') = '8-1-001', 'Adams first';
  perform pg_temp.expect_error($q$select public.api_admin_import_students('{"students":[{"first":"Amy","last":"Adams","homeroom":"8-1"}]}')$q$, 'already exists');
  perform pg_temp.expect_error($q$select public.api_admin_import_students('{"students":[{"first":"A","last":"B","homeroom":"9-9"}]}')$q$, 'Unsupported homeroom');
  perform pg_temp.expect_error($q$select public.api_admin_import_students('{"students":[{"first":"A","last":"B","homeroom":"8-1","guild":"Nope"}]}')$q$, 'invalid guild');
  -- failed imports roll back completely
  assert (select count(*) from public.students) = 4, 'no partial import';
end $$;

-- ---- currency, store, skills ----------------------------------------------
do $$
declare r jsonb; v_pin text;
begin
  r := public.api_admin_adjust_currency('{"studentIds":["8-1-001","8-1-002"],"currency":"XP","mode":"ADD","amount":100,"reason":"test"}');
  assert (r->>'updated')::int = 2;
  perform pg_temp.expect_error($q$select public.api_admin_adjust_currency('{"studentIds":["8-1-001","8-1-002"],"currency":"XP","mode":"REMOVE","amount":150,"reason":"x"}')$q$, 'only has');
  assert (select xp_balance from public.player_state where student_id = '8-1-001') = 100, 'remove is all-or-nothing';
  perform public.api_admin_adjust_currency('{"studentIds":["8-1-001"],"currency":"SKILL_TOKENS","mode":"ADD","amount":2,"reason":"t"}');

  perform pg_temp.expect_error($q$select public.api_spend_xp('{"studentId":"8-1-001","target":"STR","points":1,"pin":"1234"}')$q$, 'Store is closed');
  r := public.api_admin_update_store('{"settings":{"storeLocked":false,"storePin":"1234","xpPerPoint":5,"skillTokenCost":1,"maxPointsPerOpen":4,"windowLabel":"Test window"}}');
  assert r->'settings'->>'storePin' = '1234';
  select open_nonce into v_pin from public.store_settings;
  perform pg_temp.expect_error($q$select public.api_spend_xp('{"studentId":"8-1-001","target":"STR","points":1,"pin":"9999"}')$q$, 'Invalid Store PIN');
  perform pg_temp.expect_error(format($q$select public.api_spend_xp('{"studentId":"8-1-001","target":"STR","points":5,"pin":"1234","openNonce":"%s"}')$q$, v_pin), 'Too many points');
  perform pg_temp.expect_error(format($q$select public.api_spend_xp('{"studentId":"8-1-001","target":"ZZZ","points":1,"pin":"1234","openNonce":"%s"}')$q$, v_pin), 'Invalid target');
  perform pg_temp.expect_error($q$select public.api_spend_xp('{"studentId":"8-1-001","target":"STR","points":1,"pin":"1234"}')$q$, 'Missing store window token');

  r := public.api_xp_state();
  perform pg_temp.expect_error($q$select public.api_spend_xp('{"studentId":"8-1-001","target":"STR","points":1,"pin":"1234","openNonce":"stale"}')$q$, 'Invalid store window');

  r := public.api_spend_xp(jsonb_build_object('studentId','8-1-001','pin','1234','openNonce',v_pin,'requestId','spend-1',
      'purchases', jsonb_build_array(jsonb_build_object('target','STR','points',2), jsonb_build_object('target','str','points',1), jsonb_build_object('target','DEX','points',1))));
  assert (r->>'points')::int = 4 and (r->>'costXp')::int = 20 and (r->>'balanceAfter')::int = 80, 'spend math ' || r::text;
  assert (select (bonus_attributes->>'STR')::int from public.player_state where student_id = '8-1-001') = 3, 'str bonus aggregated';
  assert (select count(*) from public.xp_transactions where student_id = '8-1-001' and transaction_type = 'SPEND') = 2, 'one txn per target';
  -- idempotent replay
  r := public.api_spend_xp(jsonb_build_object('studentId','8-1-001','pin','1234','openNonce',v_pin,'requestId','spend-1',
      'purchases', jsonb_build_array(jsonb_build_object('target','STR','points',2), jsonb_build_object('target','str','points',1), jsonb_build_object('target','DEX','points',1))));
  assert (r->>'deduped')::boolean and (select xp_balance from public.player_state where student_id = '8-1-001') = 80, 'spend replay is a no-op';
  perform pg_temp.expect_error(format($q$select public.api_spend_xp('{"studentId":"8-1-001","pin":"1234","openNonce":"%s","requestId":"spend-1","target":"CON","points":1}')$q$, v_pin), 'different purchase');
  -- not enough XP
  perform pg_temp.expect_error(format($q$select public.api_spend_xp('{"studentId":"8-2-001","pin":"1234","openNonce":"%s","target":"CON","points":1}')$q$, v_pin), 'Not enough XP');

  -- skills
  r := public.api_purchase_skill('{"studentId":"8-1-001","skillId":"sleight-of-hand","pin":"1234","requestId":"sk-1"}');
  assert r->>'skillName' = 'Sleight of Hand' and (r->>'afterTokens')::int = 1, 'skill purchase ' || r::text;
  perform pg_temp.expect_error($q$select public.api_purchase_skill('{"studentId":"8-1-001","skillName":"Sleight of Hand","pin":"1234"}')$q$, 'already owned');
  perform pg_temp.expect_error($q$select public.api_purchase_skill('{"studentId":"8-1-002","skillName":"Spontaneous","pin":"1234"}')$q$, 'granted by the student');
  perform pg_temp.expect_error($q$select public.api_purchase_skill('{"studentId":"8-1-001","skillName":"Nonsense","pin":"1234"}')$q$, 'Invalid skill');
  r := public.api_purchase_skill('{"studentId":"8-1-001","skillId":"sleight-of-hand","pin":"1234","requestId":"sk-1"}');
  assert (r->>'deduped')::boolean and (select skill_tokens from public.player_state where student_id = '8-1-001') = 1, 'skill replay no-op';
  assert jsonb_array_length(public.api_skill_snapshot()->'purchasedSkills') = 1;
  assert (public.api_skill_summary('{"studentId":"8-1-001","includeHistory":"true"}')->'recent'->0->>'cost')::int = 1;

  -- abilities, admin skills, inventory
  r := public.api_admin_update_abilities('{"studentId":"8-1-002","reason":"set","baseAttributes":{"str":3,"dex":2},"bonusAttributes":{"wis":1},"rosterSkills":["Medicine","arcana"]}');
  assert (r->'baseAttributes'->>'str')::int = 3 and r->'rosterSkills' = '["Arcana","Medicine"]'::jsonb, 'abilities ' || r::text;
  perform pg_temp.expect_error($q$select public.api_admin_update_abilities('{"studentId":"8-1-002","reason":"x","rosterSkills":["Bogus"]}')$q$, 'Invalid skill');
  perform pg_temp.expect_error($q$select public.api_admin_update_abilities('{"studentId":"8-1-002","reason":"x","baseAttributes":{"str":100}}')$q$, 'between -99 and 99');
  assert (select count(*) from public.ability_transactions where student_id = '8-1-002') = 4, 'ability audit rows';
  perform public.api_admin_adjust_skill('{"studentId":"8-1-002","mode":"GRANT","skillName":"Nature","reason":"gift"}');
  perform pg_temp.expect_error($q$select public.api_admin_adjust_skill('{"studentId":"8-1-002","mode":"GRANT","skillName":"Medicine","reason":"x"}')$q$, 'already owned');
  perform pg_temp.expect_error($q$select public.api_admin_adjust_skill('{"studentId":"8-1-002","mode":"REVOKE","skillName":"Medicine","reason":"x"}')$q$, 'roster skill');
  r := public.api_admin_adjust_skill('{"studentId":"8-1-002","mode":"REVOKE","skillName":"Nature","reason":"undo"}');
  assert r->'purchasedSkills' = '[]'::jsonb;

  r := public.api_admin_adjust_inventory('{"studentIds":["8-1-001","8-1-002"],"mode":"GIVE","cardKey":"IF_POTION","cardName":"IF Potion","quantity":2,"reason":"r"}');
  assert (r->>'updated')::int = 2;
  r := public.api_admin_adjust_inventory('{"studentIds":["8-1-001"],"mode":"REMOVE","cardKey":"if_potion","quantity":1,"reason":"r"}');
  assert jsonb_array_length(r->'results'->0->'inventory') = 1, 'remove one';
  perform pg_temp.expect_error($q$select public.api_admin_adjust_inventory('{"studentIds":["8-1-001","8-1-002"],"mode":"REMOVE","cardKey":"IF_POTION","quantity":2,"reason":"r"}')$q$, 'only has');
  assert (select jsonb_array_length(inventory) from public.player_state where student_id = '8-1-002') = 2, 'failed remove rolled back';
end $$;

-- ---- battle flow -----------------------------------------------------------
do $$
declare r jsonb; v_sid text; v_boss text; c record;
begin
  r := public.api_battle_start('{"homeroom":"8-1","pairTo":"8-2","quest":"The Lake of Shadows","turn":"GUILD","bossHP":500}');
  v_sid := r->>'sessionId';
  select * into c from public.battle_controls where homeroom = '8-2';
  assert c.leader_homeroom = '8-1' and c.active_battle_session_id = v_sid and c.status = 'ACTIVE' and c.current_state_summary like 'Paired to 8-1%', 'follower derived';
  select * into c from public.battle_controls where homeroom = '8-1';
  v_boss := c.boss_instance_id;
  assert v_boss = 'boss_' || v_sid and c.boss_key = 'KEEPER_SHADOWS', 'boss ids';
  assert (select max_hp from public.boss_instances where boss_instance_id = v_boss) = 500, 'custom boss hp';
  assert (select status from public.battle_sessions where session_id = v_sid) = 'ACTIVE', 'session row';
  perform pg_temp.expect_error($q$select public.api_battle_start('{"homeroom":"8-2","quest":"The Prism Tower"}')$q$, 'already belong');

  -- boss attack: round/turn/instance checks and idempotency
  r := public.api_boss_delta(jsonb_build_object('requestId','atk-1','bossInstanceId',v_boss,'bossKey','KEEPER_SHADOWS','delta',-100,'round',1,'homeroom','8-1','guild','Blades'));
  assert (r->>'currentHP')::int = 400, 'boss hp ' || r::text;
  r := public.api_boss_delta(jsonb_build_object('requestId','atk-1','bossInstanceId',v_boss,'bossKey','KEEPER_SHADOWS','delta',-100,'round',1,'homeroom','8-1','guild','Blades'));
  assert (r->>'deduped')::boolean and (select current_hp from public.boss_instances where boss_instance_id = v_boss) = 400, 'boss replay';
  perform pg_temp.expect_error(format($q$select public.api_boss_delta('{"requestId":"atk-2","bossInstanceId":"%s","delta":-5,"round":2,"homeroom":"8-1"}')$q$, v_boss), 'different round');
  perform pg_temp.expect_error($q$select public.api_boss_delta('{"requestId":"atk-3","bossInstanceId":"boss_other","delta":-5,"round":1,"homeroom":"8-1"}')$q$, 'does not match');
  perform pg_temp.expect_error($q$select public.api_boss_state('boss_made_up', 'X')$q$, 'not found');
  assert public.api_boss_state(v_boss)->'boss'->>'currentHP' = '400';

  -- hp batch: only students in the battle, deduped, clamped
  r := public.api_hp_log(jsonb_build_object('sessionId',v_sid,'requestId','hp-1','entries',jsonb_build_array(
        jsonb_build_object('studentId','8-1-001','delta',-5), jsonb_build_object('studentId','8-2-001','delta',-30))));
  assert (r->'results'->0->>'after')::int = 15 and (r->'results'->1->>'after')::int = 0, 'hp clamp ' || r::text;
  r := public.api_hp_log(jsonb_build_object('sessionId',v_sid,'requestId','hp-1','entries',jsonb_build_array(
        jsonb_build_object('studentId','8-1-001','delta',-5), jsonb_build_object('studentId','8-2-001','delta',-30))));
  assert (r->>'deduped')::boolean and (select current_hp from public.player_state where student_id = '8-1-001') = 15, 'hp replay';
  perform pg_temp.expect_error(format($q$select public.api_hp_log('{"sessionId":"%s","requestId":"hp-2","studentId":"8-10-001","delta":-1}')$q$, v_sid), 'do not match');
  perform pg_temp.expect_error($q$select public.api_hp_log('{"sessionId":"battle_nope","requestId":"hp-3","studentId":"8-1-001","delta":-1}')$q$, 'No active battle');
  r := public.api_hp_log(jsonb_build_object('sessionId',v_sid,'requestId','hp-4','studentId','8-1-001','delta',2));
  assert (r->>'after')::int = 17 and r->>'studentId' = '8-1-001', 'single log ' || r::text;

  -- guild actions
  r := public.api_guild_action_submit(jsonb_build_object('sessionId',v_sid,'homeroom','8-1','guild','Blades','action','ATTACK','round',1,
        'event',jsonb_build_object('amount',100,'requestId','ga-1')));
  assert not (r->>'deduped')::boolean;
  r := public.api_guild_action_submit(jsonb_build_object('sessionId',v_sid,'homeroom','8-1','guild','Blades','action','ATTACK','round',1,
        'event',jsonb_build_object('amount',100,'requestId','ga-1')));
  assert (r->>'deduped')::boolean and (select count(*) from public.guild_action_events) = 1, 'guild event dedupe';
  perform public.api_guild_action_submit(jsonb_build_object('sessionId',v_sid,'homeroom','8-2','guild','Scouts','action','STRIKE','round',1));
  assert jsonb_array_length(public.api_guild_actions_get(v_sid)->'actions') = 2;
  assert (public.api_guild_actions_get(v_sid)->'actions'->0->'history'->0->>'requestId') = 'ga-1';
  perform pg_temp.expect_error(format($q$select public.api_guild_action_submit('{"sessionId":"%s","homeroom":"8-1","guild":"Blades","action":"ATTACK","round":2}')$q$, v_sid), 'different round');
  perform pg_temp.expect_error($q$select public.api_guild_action_submit('{"sessionId":"battle_nope","homeroom":"8-1","guild":"Blades","action":"ATTACK","round":1}')$q$, 'No active battle');
  perform pg_temp.expect_error(format($q$select public.api_guild_action_submit('{"sessionId":"%s","homeroom":"8-1","guild":"Elves","action":"ATTACK","round":1}')$q$, v_sid), 'Invalid guild');

  -- turn control
  r := public.api_battle_set_turn(jsonb_build_object('sessionId', v_sid, 'turn', 'BOSS'));
  perform pg_temp.expect_error(format($q$select public.api_boss_delta('{"requestId":"atk-9","bossInstanceId":"%s","delta":-5,"round":1,"homeroom":"8-1"}')$q$, v_boss), 'closed during Boss Turn');
  r := public.api_battle_advance(jsonb_build_object('sessionId', v_sid, 'turn', 'GUILD'));
  assert (r->>'round')::int = 2 and (select round from public.battle_controls where homeroom = '8-2') = 2, 'advance applies to follower';
  r := public.api_battle_pause(jsonb_build_object('sessionId', v_sid));
  assert (select status from public.battle_sessions where session_id = v_sid) = 'PAUSED' and (select boss_instance_id from public.battle_controls where homeroom = '8-1') = '', 'paused';
  r := public.api_battle_resume(jsonb_build_object('sessionId', v_sid));
  assert (select current_hp from public.boss_instances where boss_instance_id = v_boss) = 400, 'boss hp survives pause/resume';
  r := public.api_battle_end(jsonb_build_object('sessionId', v_sid));
  assert (select count(*) from public.battle_controls where status <> 'INACTIVE') = 0 and (select status from public.battle_sessions where session_id = v_sid) = 'ENDED', 'ended';
  assert (select count(*) from public.guild_actions) = 2, 'guild history kept after end';
end $$;

-- ---- archive / restore / move / delete -------------------------------------
do $$
declare r jsonb;
begin
  perform pg_temp.expect_error($q$select public.api_admin_archive_student('{"studentId":"8-1-001"}')$q$, 'reason is required');
  perform public.api_admin_archive_student('{"studentId":"8-1-001","reason":"left school"}');
  assert (select roster_status from public.students where student_id = '8-1-001') = 'ARCHIVED';
  assert jsonb_array_length(public.api_admin_archived_students()->'rows') = 1;
  assert not exists (select 1 from jsonb_array_elements(public.api_hp_all()->'hp') h where h->>'studentId' = '8-1-001'), 'archived excluded from hp';
  perform public.api_admin_restore_student('{"studentId":"8-1-001"}');
  assert (select roster_status from public.students where student_id = '8-1-001') = 'ACTIVE';
  assert (select xp_balance from public.player_state where student_id = '8-1-001') = 80, 'xp kept through archive';

  -- move 8-2-001 (Brown) to 8-3: new id, history re-pointed, old id stays reserved
  r := public.api_admin_move_student('{"studentId":"8-2-001","homeroom":"8-3","reason":"schedule"}');
  assert r->>'studentId' = '8-3-001' and r->>'oldStudentId' = '8-2-001', 'move ids';
  assert (select roster_status from public.students where student_id = '8-2-001') = 'MOVED';
  assert (select count(*) from public.hp_transactions where student_id = '8-3-001') = 1, 'history re-pointed';
  assert (select current_hp from public.player_state where student_id = '8-3-001') = 0, 'state moved';
  perform public.api_admin_import_students('{"students":[{"first":"New","last":"Kid","homeroom":"8-2"}]}');
  assert exists (select 1 from public.students where student_id = '8-2-002'), 'moved id never reused';

  -- permanent delete keeps only a tombstone
  perform public.api_admin_archive_student('{"studentId":"8-1-002","reason":"gone"}');
  r := public.api_admin_delete_archived_student('{"studentId":"8-1-002","reason":"privacy request"}');
  assert (r->>'deleted')::boolean;
  assert (select roster_status || first_name from public.students where student_id = '8-1-002') = 'DELETED';
  assert not exists (select 1 from public.player_state where student_id = '8-1-002');
  assert (select count(*) from public.roster_transactions where student_id = '8-1-002') = 1, 'only tombstone remains';
  perform pg_temp.expect_error($q$select public.api_admin_delete_archived_student('{"studentId":"8-1-001","reason":"x"}')$q$, 'Only archived');

  -- rename and guild assignment
  r := public.api_admin_update_student('{"studentId":"8-1-001","first":"Amelia","last":"Adams"}');
  assert r->>'rosterName' = 'Adams, Amelia';
  r := public.api_admin_assign_guild_batch('{"studentIds":["8-1-001"],"guild":"Shadows"}');
  assert (r->>'updated')::int = 1;
  perform pg_temp.expect_error($q$select public.api_admin_assign_guild_batch('{"studentIds":["8-1-002"],"guild":"Shadows"}')$q$, 'No student currently exists');
  assert public.api_admin_system_status()->>'idIntegrityOk' = 'true';
end $$;

-- ---- final examiner ---------------------------------------------------------
do $$
declare r jsonb;
begin
  perform pg_temp.expect_error($q$select public.api_final_examiner_start('{"requestId":"fe-start"}')$q$, 'no class rows');
  insert into public.final_examiner_config(class_key, label, homerooms) values ('A', 'Alpha', array['8-1','8-3']), ('B', 'Beta', array['8-10']);
  r := public.api_final_examiner_start('{"requestId":"fe-start"}');
  assert (r->'raid'->>'active')::boolean and r->'raid'->>'phase' = 'MINIONS', 'raid started';
  perform pg_temp.expect_error($q$select public.api_final_examiner_action('{"classKey":"A","actionType":"STRIKE","targetBossKey":"FINAL_EXAMINER","amount":5,"requestId":"s0"}')$q$, 'still locked');
  r := public.api_final_examiner_action('{"classKey":"A","actionType":"STRIKE","targetBossKey":"KEEPER_SHADOWS","amount":2000,"requestId":"s1"}');
  assert (r->>'appliedAmount')::int = 1572 and (r->>'overkillLost')::int = 428, 'overkill ' || r::text;
  r := public.api_final_examiner_action('{"classKey":"A","actionType":"STRIKE","targetBossKey":"KEEPER_SHADOWS","amount":2000,"requestId":"s1"}');
  assert (r->>'deduped')::boolean and (select count(*) from public.final_examiner_events) = 1, 'fe replay';
  perform pg_temp.expect_error($q$select public.api_final_examiner_action('{"classKey":"A","actionType":"STRIKE","targetBossKey":"KEEPER_SHADOWS","amount":5}')$q$, 'already been defeated');
  r := public.api_final_examiner_action('{"classKey":"B","actionType":"HEAL","amount":10,"requestId":"h1"}');
  assert (r->>'classHPAfter')::int = 10 + (select starting_hp from public.final_examiner_classes where class_key = 'B');
  r := public.api_final_examiner_action('{"classKey":"B","actionType":"DAMAGE","amount":100000,"requestId":"d1"}');
  assert (r->>'classHPAfter')::int = 0 and (r->>'overkillLost')::int > 0;
  -- defeat remaining minions -> final examiner unlocks
  perform public.api_final_examiner_action('{"classKey":"A","actionType":"STRIKE","targetBossKey":"CRYPT_WARDEN","amount":99999}');
  perform public.api_final_examiner_action('{"classKey":"A","actionType":"STRIKE","targetBossKey":"THE_ALCHEMIST","amount":99999}');
  perform public.api_final_examiner_action('{"classKey":"A","actionType":"STRIKE","targetBossKey":"PLAGUEBEARER","amount":99999}');
  r := public.api_final_examiner_action('{"classKey":"A","actionType":"STRIKE","targetBossKey":"PRISM_SENTINEL","amount":99999}');
  assert r->'raid'->>'phase' = 'FINAL_EXAMINER' and not (select locked from public.final_examiner_bosses where boss_key = 'FINAL_EXAMINER'), 'unlock';
end $$;

-- ---- roster csv, versions, rollover ------------------------------------------
do $$
declare r jsonb;
begin
  assert jsonb_array_length(public.api_roster_rows()) = (select count(*) from public.students where roster_status = 'ACTIVE');
  assert public.api_versions()->>'xpLastWriteIso' <> '';
  r := public.api_admin_rollover_preview();
  assert (r->>'activeStudents')::int > 0 and r->'firstIds'->>'8-1' = '8-1-001';
  perform pg_temp.expect_error($q$select public.api_admin_start_new_school_year('{"archiveLabel":"2026-27","confirmation":"nope","acknowledged":true}')$q$, 'exactly');
  perform pg_temp.expect_error($q$select public.api_admin_start_new_school_year('{"archiveLabel":"2026-27","confirmation":"START NEW SCHOOL YEAR"}')$q$, 'Confirm that you understand');
  perform public.api_battle_start('{"homeroom":"8-4","quest":"The Prism Tower"}');
  perform pg_temp.expect_error($q$select public.api_admin_start_new_school_year('{"archiveLabel":"2026-27","confirmation":"START NEW SCHOOL YEAR","acknowledged":true}')$q$, 'End active battles');
  perform public.api_battle_end(jsonb_build_object('sessionId', (select active_battle_session_id from public.battle_controls where homeroom = '8-4')));
  r := public.api_admin_start_new_school_year('{"archiveLabel":"2026-27","confirmation":"START NEW SCHOOL YEAR","acknowledged":true}');
  assert (r->>'storeClosed')::boolean and (r->>'clearedStudents')::int > 0;
  assert (select count(*) from public.students) = 0 and (select count(*) from public.player_state) = 0, 'live data cleared';
  assert (select store_locked from public.store_settings), 'store closed';
  assert (select (table_counts->>'students')::int from public.school_year_archives where label = '2026-27') > 0, 'archive kept';
  assert (select jsonb_array_length(payload->'students') from public.school_year_archives where label = '2026-27') > 0, 'archive payload';
  perform public.api_admin_import_students('{"students":[{"first":"Fresh","last":"Start","homeroom":"8-1"}]}');
  assert exists (select 1 from public.students where student_id = '8-1-001'), 'ids restart at 001';
end $$;

-- ---- grants: browser roles can do nothing --------------------------------------
reset role;
do $$
begin
  assert not has_table_privilege('anon', 'public.students', 'select');
  assert not has_table_privilege('authenticated', 'public.player_state', 'select');
  assert not has_function_privilege('anon', 'public.api_spend_xp(jsonb)', 'execute');
  assert not has_function_privilege('authenticated', 'public.api_admin_import_students(jsonb)', 'execute');
  assert has_function_privilege('service_role', 'public.api_admin_import_students(jsonb)', 'execute');
  assert (select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace
          where n.nspname = 'public' and c.relkind = 'r' and not c.relrowsecurity) = 0, 'RLS on every table';
end $$;
