-- Student accounts for the world: school email + a password the student chooses (no OAuth, no
-- emails sent). The first time, a student also enters their homeroom and the one-time join code
-- their teacher printed, which links the account to their character. A forgotten password is
-- fixed the same way: the teacher issues a new join code and the student registers again.

create table if not exists public.world_auth_settings (
  id boolean primary key default true check (id),
  email_domain text not null default 'educbe.ca',
  min_password_length integer not null default 8 check (min_password_length >= 6)
);
insert into public.world_auth_settings(id) values (true) on conflict (id) do nothing;

create table if not exists public.student_accounts (
  student_id text primary key references public.students(student_id) on update cascade on delete cascade,
  email text not null unique check (email = lower(email)),
  password_hash text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.world_auth_settings enable row level security;
alter table public.student_accounts enable row level security;
revoke all on public.world_auth_settings, public.student_accounts from anon, authenticated;
grant all on public.world_auth_settings, public.student_accounts to service_role;

create or replace function public.ll_student_auth_blocked(p_client text, p_key text) returns boolean
language sql stable security definer set search_path = ''
as $$
  select (select count(*) from public.student_login_failures where client_key = p_client and failed_at > now() - interval '10 minutes') >= 60
      or (select count(*) from public.student_login_failures where homeroom = p_key and failed_at > now() - interval '10 minutes') >= 10
$$;

create or replace function public.ll_student_session_json(p_student text, p_hash text, p_ttl integer) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare s record; v_ttl integer := least(greatest(coalesce(p_ttl, 28800), 300), 43200);
begin
  if length(coalesce(p_hash, '')) <> 64 then raise exception 'tokenHash is required.'; end if;
  select st.student_id, st.homeroom, st.guild, coalesce(nullif(st.display_name, ''), st.first_name) as name into s
    from public.students st where st.student_id = p_student;
  delete from public.student_sessions where expires_at < now() - interval '1 day';
  insert into public.student_sessions(token_hash, student_id, expires_at) values (p_hash, p_student, now() + make_interval(secs => v_ttl));
  return jsonb_build_object('ok', true, 'studentId', s.student_id, 'homeroom', s.homeroom, 'name', s.name, 'guild', s.guild,
    'expiresAt', (extract(epoch from now() + make_interval(secs => v_ttl)) * 1000)::bigint);
end $$;

-- First sign-in (or password reset): email + new password + homeroom + one-time join code.
create or replace function public.api_student_register(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  cfg public.world_auth_settings%rowtype;
  v_email text := lower(trim(coalesce(p->>'email', '')));
  v_password text := coalesce(p->>'password', '');
  v_homeroom text := trim(coalesce(p->>'homeroom', ''));
  v_client text := coalesce(nullif(p->>'client', ''), 'unknown');
  v_student text;
begin
  select * into cfg from public.world_auth_settings where id;
  if v_email !~ ('^[a-z0-9._%+-]+@' || replace(cfg.email_domain, '.', '\.') || '$') then
    return jsonb_build_object('ok', false, 'error', 'Use your @' || cfg.email_domain || ' school email.');
  end if;
  if length(v_password) < cfg.min_password_length then
    return jsonb_build_object('ok', false, 'error', 'Choose a password with at least ' || cfg.min_password_length || ' characters.');
  end if;
  if public.ll_student_auth_blocked(v_client, v_homeroom) then
    return jsonb_build_object('ok', false, 'error', 'Too many tries. Wait a few minutes, then try again.');
  end if;

  select s.student_id into v_student
    from public.students s join public.student_world_codes c on c.student_id = s.student_id
    where s.roster_status = 'ACTIVE' and s.homeroom = v_homeroom
      and c.code_hash = public.ll_world_code_hash(s.student_id, coalesce(p->>'code', ''))
    limit 1;
  if v_student is null then
    insert into public.student_login_failures(client_key, homeroom) values (v_client, v_homeroom);
    return jsonb_build_object('ok', false, 'error', 'That homeroom and join code didn''t match. Ask your teacher for a new code.');
  end if;
  if exists (select 1 from public.student_accounts where email = v_email and student_id <> v_student) then
    return jsonb_build_object('ok', false, 'error', 'That email already belongs to another legend.');
  end if;

  insert into public.student_accounts(student_id, email, password_hash)
    values (v_student, v_email, extensions.crypt(v_password, extensions.gen_salt('bf', 10)))
    on conflict (student_id) do update set email = excluded.email, password_hash = excluded.password_hash, updated_at = now();
  -- Join codes are one-time; old sessions end when the password changes.
  delete from public.student_world_codes where student_id = v_student;
  update public.student_sessions set revoked_at = now() where student_id = v_student and revoked_at is null;
  return public.ll_student_session_json(v_student, p->>'tokenHash', (p->>'ttlSeconds')::integer);
end $$;

-- Every later sign-in: email + password.
create or replace function public.api_student_login(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_email text := lower(trim(coalesce(p->>'email', '')));
  v_client text := coalesce(nullif(p->>'client', ''), 'unknown');
  a record;
begin
  if public.ll_student_auth_blocked(v_client, v_email) then
    return jsonb_build_object('ok', false, 'error', 'Too many tries. Wait a few minutes, then try again.');
  end if;
  select ac.student_id, ac.password_hash into a
    from public.student_accounts ac join public.students s on s.student_id = ac.student_id
    where ac.email = v_email and s.roster_status = 'ACTIVE';
  if a.student_id is null or a.password_hash <> extensions.crypt(coalesce(p->>'password', ''), a.password_hash) then
    insert into public.student_login_failures(client_key, homeroom) values (v_client, v_email);
    delete from public.student_login_failures where failed_at < now() - interval '1 day';
    return jsonb_build_object('ok', false, 'error', 'That email and password didn''t match.');
  end if;
  return public.ll_student_session_json(a.student_id, p->>'tokenHash', (p->>'ttlSeconds')::integer);
end $$;

-- Teacher: account status alongside code status (never returns passwords or hashes).
create or replace function public.api_admin_world_code_status(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'students', coalesce(jsonb_agg(jsonb_build_object(
    'studentId', s.student_id, 'name', coalesce(nullif(s.display_name, ''), trim(s.first_name || ' ' || s.last_name)),
    'hasCode', c.student_id is not null, 'issuedAt', c.issued_at,
    'hasAccount', a.student_id is not null, 'email', a.email) order by s.last_name, s.first_name), '[]'::jsonb))
  from public.students s
    left join public.student_world_codes c on c.student_id = s.student_id
    left join public.student_accounts a on a.student_id = s.student_id
  where s.roster_status = 'ACTIVE' and s.homeroom = trim(coalesce(p->>'homeroom', ''))
$$;

-- The code-only sign-in is replaced by register + login.
drop function if exists public.api_student_sign_in(jsonb);

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('ll_student_auth_blocked', 'll_student_session_json',
             'api_student_register', 'api_student_login', 'api_admin_world_code_status') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
