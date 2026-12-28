-- Teacher accounts: allowlist, shared and personal passwords, throttling, deactivation.
\set ON_ERROR_STOP on
set role service_role;

do $$
declare r jsonb; h text := repeat('a', 64); h2 text := repeat('b', 64); h3 text := repeat('c', 64); i int;
begin
  assert (select count(*) from public.teacher_accounts) = 3, 'three teachers are allowed';

  r := public.api_teacher_shared_login(jsonb_build_object('email', ' CMCooper@cbe.ab.ca ', 'tokenHash', h, 'client', 'ip1'));
  assert (r->>'ok')::boolean, 'allowlisted email signs in (case-insensitive): ' || r::text;
  assert public.api_teacher_session_valid(h), 'session works with the existing teacher session check';

  r := public.api_teacher_shared_login(jsonb_build_object('email', 'student@educbe.ca', 'tokenHash', h2, 'client', 'ip1'));
  assert not (r->>'ok')::boolean, 'unlisted email is refused';
  assert not public.api_teacher_session_valid(h2), 'no session for a refused email';

  r := public.api_teacher_account_login(jsonb_build_object('email', 'npruzycki@cbe.ab.ca', 'password', 'whatever1234', 'tokenHash', h2, 'client', 'ip1'));
  assert not (r->>'ok')::boolean, 'no personal password yet';
  r := public.api_teacher_account_set_password(jsonb_build_object('email', 'npruzycki@cbe.ab.ca', 'password', 'short', 'tokenHash', h2, 'client', 'ip1'));
  assert not (r->>'ok')::boolean, 'short password refused';
  r := public.api_teacher_account_set_password(jsonb_build_object('email', 'npruzycki@cbe.ab.ca', 'password', 'a long password 42', 'tokenHash', h2, 'client', 'ip1'));
  assert (r->>'ok')::boolean, 'password set: ' || r::text;
  assert (select password_hash from public.teacher_accounts where email = 'npruzycki@cbe.ab.ca') <> 'a long password 42', 'stored hashed';
  r := public.api_teacher_account_login(jsonb_build_object('email', 'npruzycki@cbe.ab.ca', 'password', 'a long password 42', 'tokenHash', h3, 'client', 'ip1'));
  assert (r->>'ok')::boolean, 'personal password signs in';
  assert not (public.api_teacher_account_login(jsonb_build_object('email', 'npruzycki@cbe.ab.ca', 'password', 'wrong password!!', 'tokenHash', repeat('d', 64), 'client', 'ip1'))->>'ok')::boolean, 'wrong password';

  -- Resetting a password ends that teacher's older sessions.
  perform public.api_teacher_account_set_password(jsonb_build_object('email', 'npruzycki@cbe.ab.ca', 'password', 'another long one 77', 'tokenHash', repeat('e', 64), 'client', 'ip1'));
  assert not public.api_teacher_session_valid(h3), 'reset revokes old sessions';

  -- Deactivating ends sessions and blocks sign-in; adding works.
  perform public.api_admin_set_teacher('{"email":"New.Teacher@cbe.ab.ca","name":"New Teacher"}');
  assert exists (select 1 from public.teacher_accounts where email = 'new.teacher@cbe.ab.ca'), 'teacher added';
  perform public.api_admin_set_teacher('{"email":"cmcooper@cbe.ab.ca","active":false}');
  assert not public.api_teacher_session_valid(h), 'deactivated teacher session ended';
  assert not (public.api_teacher_shared_login(jsonb_build_object('email', 'cmcooper@cbe.ab.ca', 'tokenHash', repeat('f', 64), 'client', 'ip1'))->>'ok')::boolean, 'deactivated teacher refused';
  assert (public.api_admin_teacher_accounts('{}')::text) not like '%password_hash%' and public.api_admin_teacher_accounts('{}')::text not like '%$2%', 'listing leaks no hashes';

  -- Per-email throttle after repeated failures.
  for i in 1..8 loop
    insert into public.teacher_login_failures(client_key) values ('acct:dbpolsky@cbe.ab.ca');
  end loop;
  r := public.api_teacher_shared_login(jsonb_build_object('email', 'dbpolsky@cbe.ab.ca', 'tokenHash', repeat('9', 64), 'client', 'y'));
  assert not (r->>'ok')::boolean and r->>'error' like 'Too many%', 'throttled after repeated failures';
end $$;
select 'teacher accounts ok';
