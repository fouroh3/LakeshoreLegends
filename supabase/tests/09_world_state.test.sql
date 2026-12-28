-- Server-side world save and teacher edits.
\set ON_ERROR_STOP on
set role service_role;

do $$
declare r jsonb; v_id text; v_other text;
begin
  perform public.api_admin_import_students('{"students":[
    {"first":"Eli","last":"Ford","homeroom":"8-2","guild":"Scholars"},
    {"first":"Fay","last":"Glen","homeroom":"8-2","guild":"Blades"}]}');
  select student_id into v_id from public.students where first_name = 'Eli';
  select student_id into v_other from public.students where first_name = 'Fay';

  r := public.api_world_state_get(jsonb_build_object('studentId', v_id));
  assert (r->>'version')::int = 0 and r->'state' = '{}'::jsonb, 'no save yet';

  r := public.api_world_state_put(jsonb_build_object('studentId', v_id, 'baseVersion', 0,
    'state', '{"coins":12,"xp":3,"inventory":[{"itemId":"seashell","qty":2}],"flags":["quest:a"],"zone":"courtyard"}'::jsonb::jsonb));
  assert (r->>'ok')::boolean and (r->>'version')::int = 1, 'first save creates version 1: ' || r::text;
  r := public.api_world_state_put(jsonb_build_object('studentId', v_id, 'baseVersion', 1, 'state', '{"coins":14,"xp":3,"flags":[]}'::jsonb));
  assert (r->>'ok')::boolean and (r->>'version')::int = 2, 'next save bumps version';

  r := public.api_world_state_get(jsonb_build_object('studentId', v_id, 'sinceVersion', 2));
  assert (r->>'unchanged')::boolean and not (r ? 'state'), 'poll with the current version returns no state';
  r := public.api_world_state_get(jsonb_build_object('studentId', v_id, 'sinceVersion', 1));
  assert not (r ? 'unchanged') and (r->'state'->>'coins')::int = 14, 'poll with an old version returns the state';

  -- Bad data is refused.
  r := public.api_world_state_put(jsonb_build_object('studentId', v_id, 'baseVersion', 2, 'state', '{"coins":-5}'::jsonb));
  assert not (r->>'ok')::boolean, 'negative coins refused';
  r := public.api_world_state_put(jsonb_build_object('studentId', v_id, 'baseVersion', 2, 'state', '{"inventory":"lots"}'::jsonb));
  assert not (r->>'ok')::boolean, 'inventory must be a list';
  r := public.api_world_state_put(jsonb_build_object('studentId', 'nobody', 'baseVersion', 0, 'state', '{}'::jsonb));
  assert not (r->>'ok')::boolean, 'unknown student refused';

  -- Teacher edits any student: merge keeps other keys, null removes a key, audit records before/after.
  r := public.api_admin_world_state_set(jsonb_build_object('studentId', v_id, 'actor', 'cmcooper@cbe.ab.ca', 'note', 'gave 50 coins',
    'patch', '{"coins":50,"zone":null}'::jsonb));
  assert (r->>'ok')::boolean and (r->>'version')::int = 3, 'teacher edit bumps version: ' || r::text;
  assert (r->'state'->>'coins')::int = 50 and (r->'state'->>'xp')::int = 3 and not (r->'state' ? 'zone'), 'merge, keep others, null removes';
  r := public.api_admin_world_state_get(jsonb_build_object('studentId', v_id));
  assert r->>'updatedBy' = 'teacher:cmcooper@cbe.ab.ca', 'records who edited';
  assert (r->'audit'->0->>'note') = 'gave 50 coins', 'audit trail kept';
  assert (select (before->>'coins')::int from public.world_state_audit where student_id = v_id) = 14, 'audit keeps the before state';

  -- A stale student client cannot overwrite the teacher's edit...
  r := public.api_world_state_put(jsonb_build_object('studentId', v_id, 'baseVersion', 2, 'state', '{"coins":14}'::jsonb));
  assert not (r->>'ok')::boolean and (r->>'conflict')::boolean and (r->'state'->>'coins')::int = 50, 'stale write rejected, server copy returned';
  -- ...but once it has adopted version 3, saving works again.
  r := public.api_world_state_put(jsonb_build_object('studentId', v_id, 'baseVersion', 3, 'state', '{"coins":51}'::jsonb));
  assert (r->>'ok')::boolean and (r->>'version')::int = 4, 'saves again after adopting';
  -- Two student devices: last writer wins (no teacher involved).
  r := public.api_world_state_put(jsonb_build_object('studentId', v_id, 'baseVersion', 3, 'state', '{"coins":52}'::jsonb));
  assert (r->>'ok')::boolean, 'student-vs-student conflicts do not block play';

  -- Edit a student who has no save yet; replace wipes; baseVersion guard.
  r := public.api_admin_world_state_set(jsonb_build_object('studentId', v_other, 'actor', 't', 'patch', '{"inventory":[{"itemId":"moonpetal","qty":3}]}'::jsonb));
  assert (r->>'ok')::boolean and (r->>'version')::int = 1, 'teacher can create a save';
  r := public.api_admin_world_state_set(jsonb_build_object('studentId', v_other, 'actor', 't', 'baseVersion', 0, 'patch', '{"coins":1}'::jsonb));
  assert not (r->>'ok')::boolean and (r->>'conflict')::boolean, 'stale teacher edit refused';
  r := public.api_admin_world_state_set(jsonb_build_object('studentId', v_other, 'actor', 't', 'replace', true, 'note', 'reset', 'patch', '{}'::jsonb));
  assert r->'state' = '{}'::jsonb, 'replace resets progress';
  r := public.api_admin_world_state_set(jsonb_build_object('studentId', v_other, 'actor', 't', 'patch', '{"xp":"many"}'::jsonb));
  assert not (r->>'ok')::boolean, 'teacher edits are validated too';
  begin
    perform public.api_admin_world_state_set(jsonb_build_object('studentId', 'nobody', 'patch', '{}'::jsonb));
    assert false, 'unknown student should raise';
  exception when others then
    assert sqlerrm like '%Student not found%', 'unknown student raises: ' || sqlerrm;
  end;
end $$;
select 'world state ok';
