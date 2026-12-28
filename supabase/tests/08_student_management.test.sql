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
declare r jsonb; v text; w text; h text := repeat('1', 64); s jsonb;
begin
  perform public.api_admin_import_students('{"students":[
    {"first":"Cleo","last":"Crane","homeroom":"8-3","guild":"Scholars"},
    {"first":"Dev","last":"Dunn","homeroom":"8-4","guild":"Blades"}]}');
  select student_id into v from public.students where first_name = 'Cleo';
  select student_id into w from public.students where first_name = 'Dev';

  r := public.api_admin_student_list('{}');
  assert jsonb_array_length(r->'students') >= 2, 'lists both';
  assert jsonb_array_length(public.api_admin_student_list('{"search":"crane"}')->'students') = 1, 'search by name';
  assert jsonb_array_length(public.api_admin_student_list('{"homeroom":"8-4","search":"dunn"}')->'students') = 1, 'filter homeroom';

  -- account tools
  perform pg_temp.expect_error(format($f$select public.api_admin_student_account('{"do":"setpassword","studentId":"%s","password":"longenough1"}')$f$, v), 'email');
  r := public.api_admin_student_account(jsonb_build_object('do','setpassword','studentId',v,'password','temp-pass-123','email','cleo@educbe.ca','actor','t@cbe.ab.ca'));
  assert (r->'account'->>'hasAccount')::boolean, 'account created';
  r := public.api_student_login(jsonb_build_object('email','cleo@educbe.ca','password','temp-pass-123','tokenHash',h));
  assert (r->>'ok')::boolean, 'student signs in with the temporary password';
  assert public.api_student_session_resolve(h) = v, 'session valid';
  perform public.api_admin_student_account(jsonb_build_object('do','setpassword','studentId',v,'password','another-pass-9'));
  assert public.api_student_session_resolve(h) is null, 'password reset signs out';
  r := public.api_admin_student_account(jsonb_build_object('do','setemail','studentId',v,'email','cleo2@educbe.ca'));
  assert r->'account'->>'email' = 'cleo2@educbe.ca', 'email changed';
  perform pg_temp.expect_error(format($f$select public.api_admin_student_account('{"do":"setemail","studentId":"%s","email":"x@gmail.com"}')$f$, v), 'educbe.ca');
  perform public.api_admin_student_account(jsonb_build_object('do','unlink','studentId',v));
  assert not (public.api_admin_student_detail(jsonb_build_object('studentId', v))->'snapshot'->'account'->>'hasAccount')::boolean, 'unlinked';

  -- editing
  r := public.api_admin_student_edit(jsonb_build_object('studentId', v, 'actor', 't@cbe.ab.ca', 'note', 'fix',
    'changes', jsonb_build_object(
      'student', jsonb_build_object('homeroom', '8-4', 'displayName', 'Ada A.'),
      'player', jsonb_build_object('xp', 40, 'tokens', 7, 'title', 'Archivist', 'currentHp', 12, 'bonusAttributes', jsonb_build_object('INT', 3)),
      'skills', jsonb_build_array(jsonb_build_object('skillId','investigation','rank',3,'practice',55)),
      'inventory', jsonb_build_object('phoenix_feather', 2),
      'materials', jsonb_build_object('iron-scrap', 4))));
  s := r->'snapshot';
  assert s->'student'->>'homeroom' = '8-4' and s->'student'->>'displayName' = 'Ada A.', 'profile edited: ' || s::text;
  assert (s->'player'->>'xp')::int = 40 and (s->'player'->>'tokens')::int = 7 and s->'player'->>'title' = 'Archivist', 'currency edited';
  assert (s->'player'->>'currentHp')::int = 12, 'hp';
  assert (s->'player'->'attributes'->>'INT')::int >= 3, 'attribute';
  assert exists (select 1 from jsonb_array_elements(s->'skills') x where x->>'skillId' = 'investigation' and (x->>'rank')::int = 3 and (x->>'practice')::int = 55), 'skill rank and practice';
  assert (s->'inventory'->>'phoenix_feather')::int = 2, 'inventory';
  assert (s->'materials'->>'iron-scrap')::int = 4, 'materials';
  assert (select count(*) from public.xp_transactions where student_id = v and target = 'ADMIN') = 1, 'xp change is on the ledger';
  assert (select count(*) from public.student_edit_audit where student_id = v and action = 'edit' and actor = 't@cbe.ab.ca') = 1, 'audited';
  assert (select before->'player'->>'xp' from public.student_edit_audit where student_id = v and action = 'edit') = '0', 'audit has before';

  -- equipment, removal, errors
  r := public.api_admin_student_edit(jsonb_build_object('studentId', v, 'changes', jsonb_build_object('inventory', jsonb_build_object('phoenix_feather', 2, 'blades_longsword', 1), 'equipment', jsonb_build_object('weapon','blades_longsword'))));
  perform pg_temp.expect_error(format($f$select public.api_admin_student_edit('{"studentId":"%s","changes":{"equipment":{"weapon":"nothing"}}}')$f$, v), 'does not own');
  perform pg_temp.expect_error(format($f$select public.api_admin_student_edit('{"studentId":"%s","changes":{"inventory":{"bogus_item":1}}}')$f$, v), 'Unknown item');
  perform pg_temp.expect_error(format($f$select public.api_admin_student_edit('{"studentId":"%s","changes":{"skills":[{"skillId":"nope","rank":1}]}}')$f$, v), 'Unknown skill');
  r := public.api_admin_student_edit(jsonb_build_object('studentId', v, 'changes', jsonb_build_object('skills', '[]'::jsonb)));
  assert not exists (select 1 from jsonb_array_elements(r->'snapshot'->'skills') x where x->>'skillId' = 'investigation'), 'skill removed';
  assert (r->'snapshot'->'player'->>'xp')::int = 40, 'untouched sections unchanged';
  assert jsonb_array_length(public.api_admin_student_audit(jsonb_build_object('studentId', v))->'entries') >= 5, 'audit list';
end $$;
select 'student management ok';
