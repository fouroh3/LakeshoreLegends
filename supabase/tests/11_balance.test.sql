-- Balance: rules, stats, teacher changes, and the monthly limit on adventure XP.
\set ON_ERROR_STOP on
set role service_role;

do $$
declare r jsonb; v_id text; v_bal integer; n integer;
begin
  perform public.api_admin_import_students('{"students":[{"first":"Gus","last":"Hale","homeroom":"8-7","guild":"Scouts"},{"first":"Ida","last":"Jory","homeroom":"8-7","guild":"Blades"}]}');
  select student_id into v_id from public.students where first_name = 'Gus' and homeroom = '8-7';

  update public.progression_settings set renown_multiplier = 1.0 where id; -- 04 changes it
  r := public.api_game_rules();
  assert (r->>'renownMultiplier')::numeric = 1.0 and r->'raidXp' = '{"win":5,"stand":5,"fallen":0}'::jsonb and (r->>'adventureXpMonthly')::int = 2, 'defaults: ' || r::text;
  assert r::text !~* 'pin', 'the store PIN is never in the public rules';

  -- Adventure points become XP, at most two a month, however many points a device claims.
  select xp_balance into v_bal from public.player_state where student_id = v_id;
  r := public.api_world_state_put(jsonb_build_object('studentId', v_id, 'baseVersion', 0, 'state', '{"coins":12,"xp":39}'::jsonb));
  assert (r->>'ok')::boolean and (select xp_balance from public.player_state where student_id = v_id) = v_bal, '39 points are not enough';
  perform public.api_world_state_put(jsonb_build_object('studentId', v_id, 'baseVersion', 1, 'state', '{"coins":12,"xp":41}'::jsonb));
  assert (select xp_balance from public.player_state where student_id = v_id) = v_bal + 1, '41 points give 1 XP';
  perform public.api_world_state_put(jsonb_build_object('studentId', v_id, 'baseVersion', 2, 'state', '{"coins":13,"xp":41}'::jsonb));
  assert (select xp_balance from public.player_state where student_id = v_id) = v_bal + 1, 'the same points are not paid twice';
  perform public.api_world_state_put(jsonb_build_object('studentId', v_id, 'baseVersion', 3, 'state', '{"coins":13,"xp":999999}'::jsonb));
  assert (select xp_balance from public.player_state where student_id = v_id) = v_bal + 2, 'the monthly limit holds';
  -- Next month the student may earn again.
  update public.xp_transactions set created_at = created_at - interval '40 days' where student_id = v_id and target = 'ADVENTURE';
  perform public.api_world_state_put(jsonb_build_object('studentId', v_id, 'baseVersion', 4, 'state', '{"xp":999998}'::jsonb));
  assert (select xp_balance from public.player_state where student_id = v_id) = v_bal + 4, 'a new month pays again';

  -- Stats
  update public.player_state set xp_balance = xp_balance + 6 where student_id = v_id;
  insert into public.xp_transactions(student_id, transaction_type, xp, balance_before, balance_after, note) values (v_id, 'EARN', 6, 0, 6, 'math checkins');
  r := public.api_admin_balance('{}'::jsonb);
  select count(*) into n from jsonb_array_elements(r->'students') s where s->>'name' in ('Gus Hale', 'Ida Jory');
  assert n = 2, 'both students listed';
  assert exists (select 1 from jsonb_array_elements(r->'students') s where s->>'studentId' = v_id and (s->>'play')::int = 4 and (s->>'classwork')::int = 6 and (s->>'earned')::int = 10), 'play XP counted';
  assert public.ll_xp_source('', 'quest reward') = 'battles' and public.ll_xp_source('', 'math checkins') = 'classwork' and public.ll_xp_source('RAID', '') = 'battles', 'sources';

  -- Changes
  r := public.api_admin_save_balance('{"actor":"t@cbe.ab.ca","note":"harder","changes":{"xpPerPoint":6,"bossEdge":{"FINAL_EXAMINER":1},"raidXp":{"fallen":1},"shopPrice":150}}');
  assert (r->'settings'->>'xpPerPoint')::int = 6 and (r->'settings'->'bossEdge'->>'FINAL_EXAMINER')::int = 1 and (r->'settings'->'raidXp'->>'win')::int = 5
    and (r->'settings'->'raidXp'->>'fallen')::int = 1, 'saved: ' || r::text;
  assert (select xp_per_point from public.store_settings where id) = 6, 'the dashboard store follows';
  assert (select count(*) from public.balance_audit where actor = 't@cbe.ab.ca') = 1, 'the change is on record';
  assert (select r2->'changes'->0->'changes'->'xpPerPoint'->>'from' from (select public.api_admin_balance('{}'::jsonb) r2) q) is not null, 'history shows from and to';
  begin perform public.api_admin_save_balance('{"changes":{"xpPerPoint":0}}'); assert false, 'zero price refused'; exception when raise_exception then null; end;
  begin perform public.api_admin_save_balance('{"changes":{"xpPerPoint":4,"nonsense":1}}'); assert false, 'unknown refused'; exception when raise_exception then null; end;
  begin perform public.api_admin_save_balance('{"changes":{"bossEdge":{"KEEPER_SHADOWS":9}}}'); assert false, 'edge refused'; exception when raise_exception then null; end;
  assert (select xp_per_point from public.store_settings where id) = 6, 'a refused change changes nothing';
  perform public.api_admin_save_balance('{"changes":{"xpPerPoint":5,"shopPrice":100,"bossEdge":{"FINAL_EXAMINER":0},"raidXp":{"fallen":0}}}');
end $$;
reset role;
set role anon;
do $$ begin
  begin perform public.api_admin_balance('{}'::jsonb); assert false, 'anon refused'; exception when insufficient_privilege then null; end;
end $$;
reset role;
