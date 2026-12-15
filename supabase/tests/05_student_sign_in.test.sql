-- Student world sign-in: codes, sessions, throttling, revocation.
\set ON_ERROR_STOP on
set role service_role;

do $$
declare r jsonb; v_code text; v_other text; h text := repeat('a', 64); h2 text := repeat('b', 64); i int;
begin
  perform public.api_admin_import_students('{"students":[
    {"first":"Cal","last":"Cove","homeroom":"8-7","guild":"Scouts"},
    {"first":"Dee","last":"Dune","homeroom":"8-7","guild":"Guardians"}]}');

  r := public.api_admin_issue_world_codes('{"homeroom":"8-7"}');
  assert jsonb_array_length(r->'codes') = 2, 'issues one code per active student';
  v_code := r->'codes'->0->>'code';
  assert v_code ~ '^[ACDEFGHJKMNPQRTUVWXY34679]{6}$', 'code uses the unambiguous alphabet';
  assert not exists (select 1 from public.student_world_codes where code_hash = v_code), 'plain code is not stored';

  r := public.api_student_sign_in(jsonb_build_object('homeroom','8-7','code', lower(v_code),'tokenHash',h,'client','ip1'));
  assert (r->>'ok')::boolean, 'signs in with the right code (case-insensitive): ' || r::text;
  assert public.api_student_session_resolve(h) = r->>'studentId', 'session resolves to the student';

  r := public.api_student_sign_in(jsonb_build_object('homeroom','8-4','code',v_code,'tokenHash',h2,'client','ip1'));
  assert not (r->>'ok')::boolean, 'wrong homeroom fails';
  assert (select count(*) from public.student_login_failures) = 1, 'failure is recorded';

  -- onlyMissing leaves existing codes alone.
  r := public.api_admin_issue_world_codes('{"homeroom":"8-7","onlyMissing":true}');
  assert jsonb_array_length(r->'codes') = 0, 'onlyMissing skips students who have codes';

  -- Reissuing revokes sessions.
  v_other := public.api_student_session_resolve(h);
  perform public.api_admin_issue_world_codes(jsonb_build_object('studentIds', jsonb_build_array(v_other)));
  assert public.api_student_session_resolve(h) is null, 'new code revokes old sessions';

  -- Homeroom throttle.
  for i in 1..40 loop
    perform public.api_student_sign_in(jsonb_build_object('homeroom','8-7','code','XXXXXX','tokenHash',h2,'client','ip' || i));
  end loop;
  r := public.api_student_sign_in(jsonb_build_object('homeroom','8-7','code',v_code,'tokenHash',h2,'client','fresh'));
  assert not (r->>'ok')::boolean and r->>'error' like 'Too many%', 'homeroom is throttled after 40 failures';

  -- Status never leaks codes.
  r := public.api_admin_world_code_status('{"homeroom":"8-7"}');
  assert r::text not like '%"code"%', 'status has no codes';
  assert (r->'students'->0->>'hasCode')::boolean, 'status shows who has a code';

  -- Archived students can't use sessions.
  delete from public.student_login_failures;
  r := public.api_admin_issue_world_codes(jsonb_build_object('studentIds', jsonb_build_array(v_other)));
  r := public.api_student_sign_in(jsonb_build_object('homeroom','8-7','code', r->'codes'->0->>'code','tokenHash',h2,'client','ip1'));
  assert (r->>'ok')::boolean, 'reissued code works';
  update public.students set roster_status = 'ARCHIVED' where student_id = v_other;
  assert public.api_student_session_resolve(h2) is null, 'archived student session is invalid';
end $$;
select 'student sign-in ok';
