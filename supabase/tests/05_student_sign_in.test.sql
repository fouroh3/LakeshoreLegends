-- Student world accounts: join codes, email + password, sessions, throttling, resets.
\set ON_ERROR_STOP on
set role service_role;

do $$
declare r jsonb; codes jsonb; v_code text; v_code2 text; v_id text; h text := repeat('a', 64); h2 text := repeat('b', 64); h3 text := repeat('c', 64); i int;
begin
  perform public.api_admin_import_students('{"students":[
    {"first":"Cal","last":"Cove","homeroom":"8-7","guild":"Scouts"},
    {"first":"Dee","last":"Dune","homeroom":"8-7","guild":"Guardians"}]}');

  codes := public.api_admin_issue_world_codes('{"homeroom":"8-7"}')->'codes';
  assert jsonb_array_length(codes) = 2, 'issues one code per active student';
  v_code := codes->0->>'code'; v_id := codes->0->>'studentId'; v_code2 := codes->1->>'code';
  assert v_code ~ '^[ACDEFGHJKMNPQRTUVWXY34679]{6}$', 'code uses the unambiguous alphabet';

  r := public.api_student_register(jsonb_build_object('email','cal@gmail.com','password','longenough1','homeroom','8-7','code',v_code,'tokenHash',h,'client','ip1'));
  assert not (r->>'ok')::boolean and r->>'error' like '%educbe.ca%', 'only school emails';
  r := public.api_student_register(jsonb_build_object('email','cal@educbe.ca','password','short','homeroom','8-7','code',v_code,'tokenHash',h,'client','ip1'));
  assert not (r->>'ok')::boolean, 'short password refused';
  r := public.api_student_register(jsonb_build_object('email','cal@educbe.ca','password','longenough1','homeroom','8-7','code','XXXXXX','tokenHash',h,'client','ip1'));
  assert not (r->>'ok')::boolean, 'wrong join code refused';

  r := public.api_student_register(jsonb_build_object('email',' Cal@EduCBE.ca ','password','longenough1','homeroom','8-7','code',lower(v_code),'tokenHash',h,'client','ip1'));
  assert (r->>'ok')::boolean and r->>'studentId' = v_id, 'registers and links to the character: ' || r::text;
  assert public.api_student_session_resolve(h) = v_id, 'session resolves';
  assert (select password_hash from public.student_accounts where student_id = v_id) not like '%longenough1%', 'password is hashed';
  assert not exists (select 1 from public.student_world_codes where student_id = v_id), 'join code is one-time';

  r := public.api_student_register(jsonb_build_object('email','cal@educbe.ca','password','another12','homeroom','8-7','code',v_code2,'tokenHash',h2,'client','ip1'));
  assert not (r->>'ok')::boolean and r->>'error' like '%another legend%', 'an email links to one student only';

  r := public.api_student_login(jsonb_build_object('email','cal@educbe.ca','password','wrongwrong','tokenHash',h2,'client','ip1'));
  assert not (r->>'ok')::boolean, 'wrong password refused';
  r := public.api_student_login(jsonb_build_object('email','CAL@educbe.ca','password','longenough1','tokenHash',h2,'client','ip1'));
  assert (r->>'ok')::boolean and public.api_student_session_resolve(h2) = v_id, 'email + password signs in';

  -- Forgotten password: teacher reissues a code, student registers again.
  v_code := public.api_admin_issue_world_codes(jsonb_build_object('studentIds', jsonb_build_array(v_id)))->'codes'->0->>'code';
  assert public.api_student_session_resolve(h2) is null, 'a new code ends old sessions';
  r := public.api_student_register(jsonb_build_object('email','cal@educbe.ca','password','brandnew99','homeroom','8-7','code',v_code,'tokenHash',h3,'client','ip1'));
  assert (r->>'ok')::boolean, 'reset with a new code';
  r := public.api_student_login(jsonb_build_object('email','cal@educbe.ca','password','longenough1','tokenHash',repeat('d',64),'client','ip1'));
  assert not (r->>'ok')::boolean, 'old password no longer works';

  -- Status shows accounts, never secrets.
  r := public.api_admin_world_code_status('{"homeroom":"8-7"}');
  assert r::text not like '%password%' and r::text not like '%"code"%', 'status has no secrets';
  assert (r->'students'->0->>'hasAccount')::boolean, 'status shows who has an account';

  -- Per-email throttle.
  delete from public.student_login_failures;
  for i in 1..10 loop
    perform public.api_student_login(jsonb_build_object('email','cal@educbe.ca','password','nope' || i,'tokenHash',repeat('e',64),'client','ip' || i));
  end loop;
  r := public.api_student_login(jsonb_build_object('email','cal@educbe.ca','password','brandnew99','tokenHash',repeat('e',64),'client','fresh'));
  assert not (r->>'ok')::boolean and r->>'error' like 'Too many%', 'email is throttled after 10 failures';

  -- Archived students can't sign in or keep sessions.
  delete from public.student_login_failures;
  update public.students set roster_status = 'ARCHIVED' where student_id = v_id;
  assert public.api_student_session_resolve(h3) is null, 'archived student session is invalid';
  r := public.api_student_login(jsonb_build_object('email','cal@educbe.ca','password','brandnew99','tokenHash',repeat('f',64),'client','ip1'));
  assert not (r->>'ok')::boolean, 'archived student cannot sign in';
end $$;
select 'student accounts ok';
