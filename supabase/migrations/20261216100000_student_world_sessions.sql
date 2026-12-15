-- Student sign-in for the Lakeshore Legends world (realm client).
-- Students enter their homeroom and a short personal code the teacher prints. Codes are stored
-- only as salted hashes; the plain code is returned once, to the teacher, when issued.
-- The Edge Function mints the session token and passes its hash; studentId always comes from
-- the session, never from the request.

create table if not exists public.student_world_codes (
  student_id text primary key references public.students(student_id) on update cascade on delete cascade,
  code_hash text not null,
  issued_at timestamptz not null default now()
);

create table if not exists public.student_sessions (
  token_hash text primary key,
  student_id text not null references public.students(student_id) on update cascade on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  revoked_at timestamptz
);
create index if not exists student_sessions_student_idx on public.student_sessions(student_id);

create table if not exists public.student_login_failures (
  id bigint generated always as identity primary key,
  client_key text not null,
  homeroom text not null,
  failed_at timestamptz not null default now()
);
create index if not exists student_login_failures_key_idx on public.student_login_failures(client_key, failed_at desc);

alter table public.student_world_codes enable row level security;
alter table public.student_sessions enable row level security;
alter table public.student_login_failures enable row level security;
revoke all on public.student_world_codes, public.student_sessions, public.student_login_failures from anon, authenticated;
grant all on public.student_world_codes, public.student_sessions, public.student_login_failures to service_role;

-- Unambiguous alphabet: no 0/O, 1/I/L, 2/Z, 5/S, 8/B.
create or replace function public.ll_world_code() returns text
language plpgsql volatile set search_path = ''
as $$
declare
  alphabet constant text := 'ACDEFGHJKMNPQRTUVWXY34679';
  b bytea := extensions.gen_random_bytes(6);
  out text := '';
begin
  for i in 0..5 loop
    out := out || substr(alphabet, (get_byte(b, i) % length(alphabet)) + 1, 1);
  end loop;
  return out;
end $$;

create or replace function public.ll_world_code_hash(p_student text, p_code text) returns text
language sql immutable set search_path = ''
as $$ select public.ll_sha256_hex('world:' || p_student || ':' || upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'))) $$;

-- Teacher: issue codes for a homeroom (all students, or only those without one). Returns plain codes once.
create or replace function public.api_admin_issue_world_codes(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_homeroom text := trim(coalesce(p->>'homeroom', ''));
  v_only_missing boolean := coalesce((p->>'onlyMissing')::boolean, false);
  v_ids text[] := case when jsonb_typeof(p->'studentIds') = 'array' then array(select jsonb_array_elements_text(p->'studentIds')) else null end;
  r record;
  v_code text;
  out jsonb := '[]'::jsonb;
begin
  if v_homeroom = '' and v_ids is null then raise exception 'homeroom or studentIds is required.'; end if;
  for r in
    select s.student_id, s.display_name, s.first_name, s.last_name, s.homeroom
    from public.students s
    where s.roster_status = 'ACTIVE'
      and (v_homeroom = '' or s.homeroom = v_homeroom)
      and (v_ids is null or s.student_id = any(v_ids))
      and (not v_only_missing or not exists (select 1 from public.student_world_codes c where c.student_id = s.student_id))
    order by s.homeroom, s.last_name, s.first_name
  loop
    v_code := public.ll_world_code();
    insert into public.student_world_codes(student_id, code_hash, issued_at)
      values (r.student_id, public.ll_world_code_hash(r.student_id, v_code), now())
      on conflict (student_id) do update set code_hash = excluded.code_hash, issued_at = excluded.issued_at;
    -- A new code ends that student's existing sessions.
    update public.student_sessions set revoked_at = now() where student_id = r.student_id and revoked_at is null;
    out := out || jsonb_build_object('studentId', r.student_id, 'homeroom', r.homeroom,
      'name', coalesce(nullif(r.display_name, ''), trim(r.first_name || ' ' || r.last_name)), 'code', v_code);
  end loop;
  return jsonb_build_object('ok', true, 'codes', out);
end $$;

-- Teacher: who has a code (never returns codes).
create or replace function public.api_admin_world_code_status(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'students', coalesce(jsonb_agg(jsonb_build_object(
    'studentId', s.student_id, 'name', coalesce(nullif(s.display_name, ''), trim(s.first_name || ' ' || s.last_name)),
    'hasCode', c.student_id is not null, 'issuedAt', c.issued_at) order by s.last_name, s.first_name), '[]'::jsonb))
  from public.students s left join public.student_world_codes c on c.student_id = s.student_id
  where s.roster_status = 'ACTIVE' and s.homeroom = trim(coalesce(p->>'homeroom', ''))
$$;

-- Edge Function: sign in. Returns ok=false (not an exception) on failure so the failure is recorded.
-- A school shares one IP, so the client limit is generous; a per-homeroom limit stops guessing one class.
create or replace function public.api_student_sign_in(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_homeroom text := trim(coalesce(p->>'homeroom', ''));
  v_code text := coalesce(p->>'code', '');
  v_client text := coalesce(nullif(p->>'client', ''), 'unknown');
  v_hash text := coalesce(p->>'tokenHash', '');
  v_ttl integer := least(greatest(coalesce((p->>'ttlSeconds')::integer, 28800), 300), 43200);
  v_student record;
begin
  if length(v_hash) <> 64 then raise exception 'tokenHash is required.'; end if;
  if (select count(*) from public.student_login_failures where client_key = v_client and failed_at > now() - interval '10 minutes') >= 60
     or (select count(*) from public.student_login_failures where homeroom = v_homeroom and failed_at > now() - interval '10 minutes') >= 40 then
    return jsonb_build_object('ok', false, 'error', 'Too many tries. Wait a few minutes, then try again.');
  end if;

  select s.student_id, s.homeroom, s.guild, coalesce(nullif(s.display_name, ''), s.first_name) as name
    into v_student
    from public.students s join public.student_world_codes c on c.student_id = s.student_id
    where s.roster_status = 'ACTIVE' and s.homeroom = v_homeroom
      and c.code_hash = public.ll_world_code_hash(s.student_id, v_code)
    limit 1;

  if v_student.student_id is null then
    insert into public.student_login_failures(client_key, homeroom) values (v_client, v_homeroom);
    delete from public.student_login_failures where failed_at < now() - interval '1 day';
    return jsonb_build_object('ok', false, 'error', 'That homeroom and code didn''t match.');
  end if;

  delete from public.student_sessions where expires_at < now() - interval '1 day';
  insert into public.student_sessions(token_hash, student_id, expires_at) values (v_hash, v_student.student_id, now() + make_interval(secs => v_ttl));
  return jsonb_build_object('ok', true, 'studentId', v_student.student_id, 'homeroom', v_student.homeroom,
    'name', v_student.name, 'guild', v_student.guild, 'expiresAt', (extract(epoch from now() + make_interval(secs => v_ttl)) * 1000)::bigint);
end $$;

-- Edge Function: resolve a session token hash to its student (null when invalid, expired, revoked or archived).
create or replace function public.api_student_session_resolve(p_hash text) returns text
language sql stable security definer set search_path = ''
as $$
  select ss.student_id from public.student_sessions ss join public.students s on s.student_id = ss.student_id
  where ss.token_hash = p_hash and ss.revoked_at is null and ss.expires_at > now() and s.roster_status = 'ACTIVE'
$$;

create or replace function public.api_student_sign_out(p_hash text) returns void
language sql security definer set search_path = ''
as $$ update public.student_sessions set revoked_at = now() where token_hash = p_hash and revoked_at is null $$;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('ll_world_code', 'll_world_code_hash', 'api_admin_issue_world_codes',
             'api_admin_world_code_status', 'api_student_sign_in', 'api_student_session_resolve', 'api_student_sign_out') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
