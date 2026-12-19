-- Teacher accounts for the world: an allowlist of school emails, each with a password the teacher
-- chooses. The shared passcode stays as the way to set a first password (or reset a forgotten one),
-- so no email has to be sent. Signing in issues the same teacher session token the dashboard's
-- battle console already uses, so every existing teacher action works unchanged.

create table if not exists public.teacher_accounts (
  email text primary key check (email = lower(email)),
  name text not null default '',
  password_hash text,
  active boolean not null default true,
  password_set_at timestamptz,
  created_at timestamptz not null default now()
);
alter table public.teacher_accounts enable row level security;
revoke all on public.teacher_accounts from anon, authenticated;
grant all on public.teacher_accounts to service_role;

alter table public.teacher_sessions add column if not exists email text not null default '';

insert into public.teacher_accounts(email, name) values
  ('cmcooper@cbe.ab.ca', ''),
  ('npruzycki@cbe.ab.ca', ''),
  ('dbpolsky@cbe.ab.ca', 'Daniel Polsky')
on conflict (email) do nothing;

create or replace function public.ll_teacher_acct_blocked(p_client text, p_email text) returns boolean
language sql stable security definer set search_path = ''
as $$
  select (select count(*) from public.teacher_login_failures where client_key = 'acct:' || p_email and failed_at > now() - interval '15 minutes') >= 8
      or (select count(*) from public.teacher_login_failures where client_key = p_client and failed_at > now() - interval '15 minutes') >= 40
$$;

create or replace function public.ll_teacher_session_json(p_email text, p_hash text, p_ttl integer) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_ttl integer := least(greatest(coalesce(p_ttl, 43200), 300), 86400);
begin
  if length(coalesce(p_hash, '')) <> 64 then raise exception 'tokenHash is required.'; end if;
  delete from public.teacher_sessions where expires_at < now() or revoked_at is not null;
  insert into public.teacher_sessions(token_hash, expires_at, email) values (p_hash, now() + make_interval(secs => v_ttl), p_email);
  return jsonb_build_object('ok', true, 'email', p_email,
    'name', (select name from public.teacher_accounts where email = p_email), 'expiresInSeconds', v_ttl);
end $$;

-- Set or reset a password. The Edge Function calls this only after the shared teacher passcode checked out.
create or replace function public.api_teacher_account_set_password(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_email text := lower(trim(coalesce(p->>'email', '')));
  v_password text := coalesce(p->>'password', '');
  v_client text := coalesce(nullif(p->>'client', ''), 'unknown');
begin
  if public.ll_teacher_acct_blocked(v_client, v_email) then
    return jsonb_build_object('ok', false, 'error', 'Too many tries. Wait a few minutes, then try again.');
  end if;
  if not exists (select 1 from public.teacher_accounts where email = v_email and active) then
    insert into public.teacher_login_failures(client_key) values ('acct:' || v_email), (v_client);
    return jsonb_build_object('ok', false, 'error', 'That email is not set up for teacher access. Ask Daniel to add it.');
  end if;
  if length(v_password) < 10 then
    return jsonb_build_object('ok', false, 'error', 'Choose a password with at least 10 characters.');
  end if;
  update public.teacher_accounts set password_hash = extensions.crypt(v_password, extensions.gen_salt('bf', 10)), password_set_at = now()
    where email = v_email;
  update public.teacher_sessions set revoked_at = now() where email = v_email and revoked_at is null;
  return public.ll_teacher_session_json(v_email, p->>'tokenHash', (p->>'ttlSeconds')::integer);
end $$;

create or replace function public.api_teacher_account_login(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_email text := lower(trim(coalesce(p->>'email', '')));
  v_client text := coalesce(nullif(p->>'client', ''), 'unknown');
  a public.teacher_accounts%rowtype;
begin
  if public.ll_teacher_acct_blocked(v_client, v_email) then
    return jsonb_build_object('ok', false, 'error', 'Too many tries. Wait a few minutes, then try again.');
  end if;
  select * into a from public.teacher_accounts where email = v_email and active;
  if not found or a.password_hash is null or a.password_hash <> extensions.crypt(coalesce(p->>'password', ''), a.password_hash) then
    insert into public.teacher_login_failures(client_key) values ('acct:' || v_email), (v_client);
    delete from public.teacher_login_failures where failed_at < now() - interval '1 day';
    return jsonb_build_object('ok', false, 'error', 'That email and password didn''t match. First time? Use "Set up my account".');
  end if;
  return public.ll_teacher_session_json(v_email, p->>'tokenHash', (p->>'ttlSeconds')::integer);
end $$;

-- Sign in with the shared teacher password. The Edge Function calls this only after the password
-- matched the TEACHER_PASSCODE_SHA256 secret; here the email must be on the active allowlist.
create or replace function public.api_teacher_shared_login(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_email text := lower(trim(coalesce(p->>'email', '')));
  v_client text := coalesce(nullif(p->>'client', ''), 'unknown');
begin
  if public.ll_teacher_acct_blocked(v_client, v_email) then
    return jsonb_build_object('ok', false, 'error', 'Too many tries. Wait a few minutes, then try again.');
  end if;
  if not exists (select 1 from public.teacher_accounts where email = v_email and active) then
    insert into public.teacher_login_failures(client_key) values ('acct:' || v_email), (v_client);
    return jsonb_build_object('ok', false, 'error', 'That email is not set up for teacher access. Ask Daniel to add it.');
  end if;
  return public.ll_teacher_session_json(v_email, p->>'tokenHash', (p->>'ttlSeconds')::integer);
end $$;

-- Teacher: who can sign in (never returns hashes).
create or replace function public.api_admin_teacher_accounts(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'teachers', coalesce(jsonb_agg(jsonb_build_object(
    'email', email, 'name', name, 'active', active, 'hasPassword', password_hash is not null, 'passwordSetAt', password_set_at)
    order by email), '[]'::jsonb)) from public.teacher_accounts
$$;

-- Teacher: allow a new teacher email, or switch one off (which ends their sessions).
create or replace function public.api_admin_set_teacher(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_email text := lower(trim(coalesce(p->>'email', '')));
  v_name text := trim(coalesce(p->>'name', ''));
  v_active boolean := coalesce((p->>'active')::boolean, true);
begin
  if v_email !~ '^[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}$' then raise exception 'Enter a valid email address.'; end if;
  insert into public.teacher_accounts(email, name, active) values (v_email, v_name, v_active)
    on conflict (email) do update set active = excluded.active, name = coalesce(nullif(excluded.name, ''), public.teacher_accounts.name);
  if not v_active then update public.teacher_sessions set revoked_at = now() where email = v_email and revoked_at is null; end if;
  return jsonb_build_object('ok', true, 'email', v_email, 'active', v_active);
end $$;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('ll_teacher_acct_blocked', 'll_teacher_session_json',
             'api_teacher_account_set_password', 'api_teacher_account_login', 'api_teacher_shared_login', 'api_admin_teacher_accounts', 'api_admin_set_teacher') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
