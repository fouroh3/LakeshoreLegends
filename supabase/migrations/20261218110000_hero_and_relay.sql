-- Real hero numbers for a signed-in student, and the checks the presence/raid relay makes.

-- Own hero: attributes (base + bonus) and HP, for the world's HUD and sheet. studentId comes from the session.
create or replace function public.api_student_hero(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); ps public.player_state%rowtype; s public.students%rowtype;
begin
  if v_id = '' then raise exception 'Missing studentId.'; end if;
  select * into ps from public.player_state where student_id = v_id;
  if not found then raise exception 'Student not found: %', v_id; end if;
  select * into s from public.students where student_id = v_id;
  return jsonb_build_object('ok', true, 'studentId', v_id, 'name', s.display_name, 'guild', s.guild, 'homeroom', s.homeroom,
    'hp', ps.current_hp, 'maxHp', ps.base_hp,
    'attributes', jsonb_build_object(
      'str', coalesce((ps.base_attributes->>'STR')::int, 0) + coalesce((ps.bonus_attributes->>'STR')::int, 0),
      'dex', coalesce((ps.base_attributes->>'DEX')::int, 0) + coalesce((ps.bonus_attributes->>'DEX')::int, 0),
      'con', coalesce((ps.base_attributes->>'CON')::int, 0) + coalesce((ps.bonus_attributes->>'CON')::int, 0),
      'int', coalesce((ps.base_attributes->>'INT')::int, 0) + coalesce((ps.bonus_attributes->>'INT')::int, 0),
      'wis', coalesce((ps.base_attributes->>'WIS')::int, 0) + coalesce((ps.bonus_attributes->>'WIS')::int, 0),
      'cha', coalesce((ps.base_attributes->>'CHA')::int, 0) + coalesce((ps.bonus_attributes->>'CHA')::int, 0)),
    'now', now());
end $$;

-- Relay admission: the token must be a live session of student `id`, and `room` must be that student's homeroom
-- (compared the way the raid channel names are made: anything but letters, digits, _ and - becomes _).
create or replace function public.api_relay_verify(p_hash text, p_id text, p_room text) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', exists (
    select 1 from public.student_sessions ss join public.students s on s.student_id = ss.student_id
    where ss.token_hash = p_hash and ss.revoked_at is null and ss.expires_at > now() and s.roster_status = 'ACTIVE'
      and s.student_id = public.ll_norm_id(coalesce(p_id, ''))
      and regexp_replace(coalesce(p_room, ''), '[^a-zA-Z0-9_-]', '_', 'g') = regexp_replace(s.homeroom, '[^a-zA-Z0-9_-]', '_', 'g')))
$$;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('api_student_hero', 'api_relay_verify') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
