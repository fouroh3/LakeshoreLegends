-- World authoring: Shrine spending, Trial banks, bounties, content documents.
\set ON_ERROR_STOP on
set role service_role;

create or replace function pg_temp.expect_error(p_sql text, p_fragment text) returns void language plpgsql as $$
begin
  begin execute p_sql;
  exception when others then
    if position(lower(p_fragment) in lower(sqlerrm)) = 0 then raise exception 'expected "%" but got "%"', p_fragment, sqlerrm; end if;
    return;
  end;
  raise exception 'expected error "%" but succeeded', p_fragment;
end $$;

do $$
declare r jsonb; v_ada text; v_ben text; v_bank jsonb; v_att bigint; v_bounty bigint;
begin
  perform public.api_admin_import_students('{"students":[
    {"first":"Ada","last":"Archer","homeroom":"8-3","guild":"Scholars"},
    {"first":"Ben","last":"Blake","homeroom":"8-4","guild":"Blades"}]}');
  select student_id into v_ada from public.students where first_name = 'Ada';
  select student_id into v_ben from public.students where first_name = 'Ben';
  perform public.ll_active_player(v_ada); perform public.ll_active_player(v_ben);
  update public.player_state set xp_balance = 20 where student_id = v_ada;

  -- Shrine
  update public.store_settings set store_locked = true where id;
  perform pg_temp.expect_error(format($f$select public.api_world_spend_xp('{"studentId":"%s","target":"STR","points":1}')$f$, v_ada), 'closed');
  update public.store_settings set store_locked = false, xp_per_point = 5, max_points_per_open = 3 where id;
  r := public.api_world_spend_xp(jsonb_build_object('studentId', v_ada, 'target', 'int', 'points', 2, 'requestId', 'sp1'));
  assert (r->>'ok')::boolean and (r->>'balanceAfter')::int = 10, 'spent 10 xp: ' || r::text;
  assert ((r->'attributes'->>'INT')::int) >= 2, 'attribute rose';
  r := public.api_world_spend_xp(jsonb_build_object('studentId', v_ada, 'target', 'int', 'points', 2, 'requestId', 'sp1'));
  assert (select xp_balance from public.player_state where student_id = v_ada) = 10, 'retry does not double spend';
  perform pg_temp.expect_error(format($f$select public.api_world_spend_xp('{"studentId":"%s","target":"WIS","points":9}')$f$, v_ada), 'more points');
  perform pg_temp.expect_error(format($f$select public.api_world_spend_xp('{"studentId":"%s","target":"XXX","points":1}')$f$, v_ada), 'Invalid attribute');
  assert (select xp_balance from public.player_state where student_id = v_ada) = 10, 'no change after failures';
  assert (public.api_shrine_status(jsonb_build_object('studentId', v_ada))->>'open')::boolean, 'shrine open';

  -- Trial banks
  perform pg_temp.expect_error($f$select public.api_admin_save_trial_bank('{"name":"Bad","skillId":"nope","questions":[]}')$f$, 'Unknown skill');
  perform pg_temp.expect_error($f$select public.api_admin_save_trial_bank('{"name":"Bad","skillId":"investigation","questions":[{"type":"choice","prompt":"q","answer":"z","choices":["a","b"]}]}')$f$, 'one of the choices');
  r := public.api_admin_save_trial_bank('{"name":"Fractions 1","unit":"Fractions","skillId":"investigation","xpReward":0,"published":true,"questions":[
    {"type":"number","prompt":"1/2 + 1/4 as a decimal","answer":"0.75","tolerance":0.001,"explanation":"0.5+0.25"},
    {"type":"choice","prompt":"Bigger?","answer":"3/4","choices":["1/2","3/4"]},
    {"type":"text","prompt":"Name the top number","answer":"numerator"}]}');
  assert r->>'id' = 'fractions-1' and (r->>'questions')::int = 3, 'bank saved: ' || r::text;
  assert public.api_trial_catalog(jsonb_build_object('studentId', v_ada))::text like '%fractions-1%', 'catalog shows it';
  assert public.api_trial_catalog(jsonb_build_object('studentId', v_ada))::text not like '%numerator%', 'catalog has no answers';
  -- the bank must be usable by the existing Trial functions
  r := public.api_start_trial(jsonb_build_object('studentId', v_ada, 'bankId', 'fractions-1'));
  assert (r->>'ok')::boolean, 'trial starts';
  -- re-saving replaces questions
  r := public.api_admin_save_trial_bank('{"id":"fractions-1","name":"Fractions 1","skillId":"investigation","published":false,"questions":[{"type":"text","prompt":"q","answer":"a"}]}');
  assert (select count(*) from public.trial_questions where bank_id = 'fractions-1') = 1, 'questions replaced';
  assert public.api_trial_catalog(jsonb_build_object('studentId', v_ada))::text not like '%fractions-1%', 'unpublished hidden';
  r := public.api_admin_delete_trial_bank('{"id":"fractions-1"}');
  assert (r->>'unpublished')::boolean, 'a bank with attempts is unpublished, not deleted';

  -- Bounties
  perform pg_temp.expect_error($f$select public.api_admin_save_bounty('{"title":"x"}')$f$, 'reward');
  r := public.api_admin_save_bounty('{"title":"Tidy the library","homeroom":"8-3","xp":3,"description":"Shelve books"}');
  v_bounty := (r->>'id')::bigint;
  assert jsonb_array_length(public.api_bounty_board(jsonb_build_object('studentId', v_ada))->'bounties') = 1, 'Ada sees her homeroom bounty';
  assert jsonb_array_length(public.api_bounty_board(jsonb_build_object('studentId', v_ben))->'bounties') = 0, 'Ben (8-4) does not';
  perform pg_temp.expect_error(format($f$select public.api_accept_bounty('{"studentId":"%s","bountyId":%s}')$f$, v_ben, v_bounty), 'not open');
  r := public.api_accept_bounty(jsonb_build_object('studentId', v_ada, 'bountyId', v_bounty));
  assert (r->>'ok')::boolean, 'accepted';
  assert public.api_bounty_board(jsonb_build_object('studentId', v_ada))->'bounties'->0->>'status' = 'accepted', 'status accepted';
  perform public.api_teacher_award_deed(jsonb_build_object('studentIds', jsonb_build_array(v_ada), 'xp', 3, 'note', 'Tidy', 'bountyId', v_bounty, 'requestId', 'b1'));
  assert public.api_bounty_board(jsonb_build_object('studentId', v_ada))->'bounties'->0->>'status' = 'done', 'status done';
  assert jsonb_array_length(public.api_admin_bounties('{}')->'bounties'->0->'claims') = 1, 'teacher sees the claim';
  perform public.api_admin_close_bounty(jsonb_build_object('id', v_bounty));
  assert jsonb_array_length(public.api_bounty_board(jsonb_build_object('studentId', v_ada))->'bounties') = 0, 'closed bounty hidden';

  -- Content
  perform pg_temp.expect_error($f$select public.api_admin_content_save('{"kind":"quest","item":{"title":"No id"}}')$f$, 'id and a title');
  perform public.api_admin_content_save('{"kind":"arc","item":{"id":"term-1","title":"Term 1","published":true}}');
  perform public.api_admin_content_save('{"kind":"chapter","item":{"id":"fractions","arc_id":"term-1","title":"Fractions","published":true}}');
  perform public.api_admin_content_save('{"kind":"npc","item":{"id":"hester","name":"Hester","published":true,"dialogue":{"start":"a","nodes":{"a":{"text":"Hello"}}}}}');
  perform public.api_admin_content_save('{"kind":"quest","item":{"id":"find-hester","chapter_id":"fractions","title":"Find Hester","giver_npc_id":"hester","steps":[{"type":"talk_to","npc":"hester"}],"published":true}}');
  perform public.api_admin_content_save('{"kind":"quest","item":{"id":"draft","title":"Draft","published":false}}');
  r := public.api_content_published('{}');
  assert jsonb_array_length(r->'quests') = 1 and jsonb_array_length(r->'npcs') = 1, 'only published content ships';
  assert r->'quests'->0->>'published' is null, 'flag stripped';
  assert jsonb_array_length(public.api_admin_content_list('{}')->'quests') = 2, 'teacher sees drafts';
  perform public.api_admin_content_delete('{"kind":"quest","id":"draft"}');
  assert jsonb_array_length(public.api_admin_content_list('{}')->'quests') = 1, 'deleted';
end $$;
select 'world authoring ok';
