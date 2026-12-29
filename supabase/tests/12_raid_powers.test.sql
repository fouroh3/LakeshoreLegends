-- The class battle roster carries skill ranks and guild techniques.
\set ON_ERROR_STOP on
set role service_role;

do $$
declare h jsonb; v_id text; v_other text;
begin
  perform public.api_admin_import_students('{"students":[{"first":"Kit","last":"Lowe","homeroom":"8-6","guild":"Scholars"},{"first":"Mae","last":"Nash","homeroom":"8-6","guild":"Blades"}]}');
  select student_id into v_id from public.students where first_name = 'Kit' and homeroom = '8-6';
  select student_id into v_other from public.students where first_name = 'Mae' and homeroom = '8-6';
  insert into public.player_skills (student_id, skill_id, rank) values (v_id, 'history', 3), (v_id, 'arcana', 2)
    on conflict (student_id, skill_id) do update set rank = excluded.rank;
  insert into public.player_techniques (student_id, tier, technique_id) values (v_id, 2, 'scholars.counterspell'), (v_id, 1, 'scholars.arcane-bolt');

  select x into h from jsonb_array_elements(public.api_raid_roster('{"classId":"8-6"}')->'heroes') x where x->>'studentId' = v_id;
  assert (h->'skillRanks'->>'history')::int = 3 and (h->'skillRanks'->>'arcana')::int = 2, 'ranks: ' || h::text;
  assert h->'techniques' = '["scholars.arcane-bolt", "scholars.counterspell"]'::jsonb, 'techniques in tier order: ' || h::text;
  assert h ? 'hp' and h ? 'attributes' and h ? 'skills' and h ? 'inventory', 'everything the roster had before is still there';

  select x into h from jsonb_array_elements(public.api_raid_roster('{"classId":"8-6"}')->'heroes') x where x->>'studentId' = v_other;
  assert h->'techniques' = '[]'::jsonb and jsonb_typeof(h->'skillRanks') = 'object', 'a new hero has none: ' || h::text;
end $$;

reset role;
do $$
begin
  assert not has_function_privilege('anon', 'public.api_raid_roster(jsonb)', 'execute'), 'the public cannot read the roster';
end $$;
