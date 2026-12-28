-- Server-side world save: what a student has gathered, earned and done in the world (items, coins,
-- XP, quest flags, standing, nodes, wounds, position). Until now this lived only in one browser's
-- localStorage, so it was lost on another device and no teacher could see or fix it.
--
-- The client sends its whole save as one JSON object. Teachers edit it by merging a patch.
-- A teacher's edit is never silently overwritten by a stale client: a student write against an
-- old version is rejected (and the client adopts the server copy) when the last writer was a teacher.

create table if not exists public.player_world_state (
  student_id text primary key references public.students(student_id) on update cascade on delete cascade,
  state jsonb not null default '{}'::jsonb check (jsonb_typeof(state) = 'object'),
  version integer not null default 0,
  updated_at timestamptz not null default now(),
  updated_by text not null default 'student'
);

create table if not exists public.world_state_audit (
  id bigint generated always as identity primary key,
  student_id text not null references public.students(student_id) on update cascade on delete cascade,
  actor text not null,
  at timestamptz not null default now(),
  note text not null default '',
  before jsonb not null,
  after jsonb not null,
  version integer not null
);
create index if not exists world_state_audit_student_idx on public.world_state_audit(student_id, at desc);

alter table public.player_world_state enable row level security;
alter table public.world_state_audit enable row level security;
revoke all on public.player_world_state, public.world_state_audit from anon, authenticated;
grant all on public.player_world_state, public.world_state_audit to service_role;

-- Returns an error message, or null when the state is acceptable.
create or replace function public.ll_world_state_error(p_state jsonb) returns text
language plpgsql immutable set search_path = ''
as $$
declare k text;
begin
  if p_state is null or jsonb_typeof(p_state) <> 'object' then return 'State must be an object.'; end if;
  if octet_length(p_state::text) > 65536 then return 'State is too large.'; end if;
  foreach k in array array['xp', 'coins', 'wounds'] loop
    if p_state ? k and (jsonb_typeof(p_state->k) <> 'number' or (p_state->>k)::numeric < 0 or (p_state->>k)::numeric > 1000000) then
      return k || ' must be a number between 0 and 1,000,000.';
    end if;
  end loop;
  foreach k in array array['inventory', 'flags'] loop
    if p_state ? k and jsonb_typeof(p_state->k) <> 'array' then return k || ' must be a list.'; end if;
  end loop;
  return null;
end $$;

-- Student: read my world state (or just learn whether it changed, with sinceVersion).
create or replace function public.api_world_state_get(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare r public.player_world_state%rowtype; v_id text := coalesce(p->>'studentId', '');
begin
  select * into r from public.player_world_state where student_id = v_id;
  if not found then return jsonb_build_object('ok', true, 'version', 0, 'state', '{}'::jsonb, 'updatedBy', 'none', 'now', now()); end if;
  -- Cheap poll: a client that already has this version gets no state back.
  if p ? 'sinceVersion' and (p->>'sinceVersion')::integer = r.version then
    return jsonb_build_object('ok', true, 'unchanged', true, 'version', r.version, 'now', now());
  end if;
  return jsonb_build_object('ok', true, 'version', r.version, 'state', r.state, 'updatedBy', r.updated_by, 'updatedAt', r.updated_at, 'now', now());
end $$;

-- Student: save my world state against the version I last saw.
create or replace function public.api_world_state_put(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := coalesce(p->>'studentId', '');
  v_base integer := coalesce((p->>'baseVersion')::integer, 0);
  v_state jsonb := p->'state';
  v_err text := public.ll_world_state_error(p->'state');
  r public.player_world_state%rowtype;
begin
  if v_err is not null then return jsonb_build_object('ok', false, 'error', v_err); end if;
  if not exists (select 1 from public.students where student_id = v_id and roster_status = 'ACTIVE') then
    return jsonb_build_object('ok', false, 'error', 'Student not found.');
  end if;
  select * into r from public.player_world_state where student_id = v_id for update;
  if not found then
    insert into public.player_world_state(student_id, state, version, updated_by) values (v_id, v_state, 1, 'student');
    return jsonb_build_object('ok', true, 'version', 1);
  end if;
  if r.version <> v_base and r.updated_by <> 'student' then
    -- A teacher changed this since the client last synced: keep the teacher's edit, tell the client.
    return jsonb_build_object('ok', false, 'conflict', true, 'version', r.version, 'state', r.state, 'updatedBy', r.updated_by);
  end if;
  update public.player_world_state set state = v_state, version = r.version + 1, updated_at = now(), updated_by = 'student' where student_id = v_id;
  return jsonb_build_object('ok', true, 'version', r.version + 1);
end $$;

-- Teacher: read a student's world state with recent edits.
create or replace function public.api_admin_world_state_get(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare r public.player_world_state%rowtype; v_id text := coalesce(p->>'studentId', '');
begin
  if not exists (select 1 from public.students where student_id = v_id) then raise exception 'Student not found: %', v_id; end if;
  select * into r from public.player_world_state where student_id = v_id;
  return jsonb_build_object('ok', true, 'studentId', v_id,
    'version', coalesce(r.version, 0), 'state', coalesce(r.state, '{}'::jsonb), 'updatedBy', coalesce(r.updated_by, 'none'), 'updatedAt', r.updated_at,
    'audit', coalesce((select jsonb_agg(jsonb_build_object('actor', a.actor, 'at', a.at, 'note', a.note, 'version', a.version) order by a.at desc)
                       from (select * from public.world_state_audit where student_id = v_id order by at desc limit 25) a), '[]'::jsonb));
end $$;

-- Teacher: merge a patch (or replace) into any student's world state. Any active teacher may edit any student.
-- A null value in the patch removes that key. Optional baseVersion guards against editing a stale copy.
create or replace function public.api_admin_world_state_set(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := coalesce(p->>'studentId', '');
  v_patch jsonb := coalesce(p->'patch', '{}'::jsonb);
  v_replace boolean := coalesce((p->>'replace')::boolean, false);
  v_actor text := coalesce(nullif(p->>'actor', ''), 'teacher');
  v_note text := left(coalesce(p->>'note', ''), 300);
  v_next jsonb; v_err text; r public.player_world_state%rowtype; v_before jsonb; v_version integer;
begin
  if jsonb_typeof(v_patch) <> 'object' then raise exception 'patch must be an object.'; end if;
  if not exists (select 1 from public.students where student_id = v_id) then raise exception 'Student not found: %', v_id; end if;
  select * into r from public.player_world_state where student_id = v_id for update;
  v_before := coalesce(r.state, '{}'::jsonb);
  if p ? 'baseVersion' and (p->>'baseVersion')::integer <> coalesce(r.version, 0) then
    return jsonb_build_object('ok', false, 'conflict', true, 'version', coalesce(r.version, 0), 'state', v_before);
  end if;
  v_next := jsonb_strip_nulls(case when v_replace then v_patch else v_before || v_patch end);
  v_err := public.ll_world_state_error(v_next);
  if v_err is not null then return jsonb_build_object('ok', false, 'error', v_err); end if;
  v_version := coalesce(r.version, 0) + 1;
  insert into public.player_world_state(student_id, state, version, updated_by) values (v_id, v_next, v_version, 'teacher:' || v_actor)
    on conflict (student_id) do update set state = excluded.state, version = excluded.version, updated_at = now(), updated_by = excluded.updated_by;
  insert into public.world_state_audit(student_id, actor, note, before, after, version) values (v_id, v_actor, v_note, v_before, v_next, v_version);
  return jsonb_build_object('ok', true, 'version', v_version, 'state', v_next);
end $$;

-- Note: the audit actor is p->>'actor', which the game-api router sets from the signed-in teacher's session on every teacher action.

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('ll_world_state_error', 'api_world_state_get', 'api_world_state_put',
             'api_admin_world_state_get', 'api_admin_world_state_set', 'api_teacher_session_actor') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
