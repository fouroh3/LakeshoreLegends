-- Teacher Admin roster lifecycle: import, guild assignment, rename, archive/restore/delete,
-- homeroom moves, media references, system status and the annual rollover.
-- StudentIDs are never reused: every ID ever issued keeps a row in public.students.

create or replace function public.ll_media_key(p_url text) returns text
language sql immutable set search_path = ''
as $$
  select (regexp_match(coalesce(p_url, ''), '/((?:portraits|companions)/[^?#]+)(\?[^#]*)?$', 'i'))[1]
$$;

create or replace function public.ll_student_row(p_id text) returns public.students
language sql stable security definer set search_path = ''
as $$ select s.* from public.students s where s.student_id = p_id $$;

-- Next free roster slot (never an ID that was ever issued, even archived/moved/deleted).
create or replace function public.ll_next_student_id(p_homeroom text) returns text
language plpgsql security definer set search_path = ''
as $$
declare v_cap integer := public.ll_homeroom_capacity(p_homeroom); i integer;
begin
  if v_cap < 1 then raise exception 'Unsupported homeroom: %', p_homeroom; end if;
  for i in 1..v_cap loop
    if not exists (select 1 from public.students where student_id = public.ll_student_id_for_slot(p_homeroom, i)) then
      return public.ll_student_id_for_slot(p_homeroom, i);
    end if;
  end loop;
  raise exception '% has no unused roster slots left. Archived StudentIDs are intentionally never reused.', p_homeroom;
end $$;

create or replace function public.api_admin_import_students(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  r record; v_out jsonb := '[]'; v_id text; v_roster text; v_seen text[] := '{}'; v_key text; v_first text; v_last text; v_hr text; v_guild text;
  v_count integer;
begin
  if jsonb_typeof(p->'students') <> 'array' or jsonb_array_length(p->'students') = 0 then raise exception 'No students were provided.'; end if;
  perform pg_advisory_xact_lock(7002);
  v_count := 0;
  -- Allocate alphabetically within each homeroom (matches the sheet importer).
  for r in
    select e, ord::int - 1 as src,
      public.ll_norm_text(e->>'homeroom') as hr, lower(public.ll_norm_text(e->>'last')) as ln, lower(public.ll_norm_text(e->>'first')) as fn
    from jsonb_array_elements(p->'students') with ordinality as x(e, ord)
    order by coalesce((regexp_match(public.ll_norm_text(e->>'homeroom'), '^8-(\d+)$'))[1]::int, 999), 4, 5, 2
  loop
    v_first := public.ll_norm_text(r.e->>'first'); v_last := public.ll_norm_text(r.e->>'last');
    v_hr := r.hr; v_guild := public.ll_norm_text(coalesce(r.e->>'guild', ''));
    if v_first = '' or v_last = '' or v_hr = '' then
      raise exception 'Import row % is missing first name, last name, or homeroom.', r.src + 1;
    end if;
    if v_guild <> '' and not public.ll_valid_guild(v_guild) then
      raise exception 'Import row % has an invalid guild: %', r.src + 1, v_guild;
    end if;
    if public.ll_homeroom_capacity(v_hr) < 1 then raise exception 'Unsupported homeroom: %', v_hr; end if;
    v_roster := public.ll_roster_name(v_first, v_last);
    v_key := v_hr || '|' || lower(v_roster);
    if v_key = any (v_seen) then raise exception 'Duplicate pasted student in %: %', v_hr, v_roster; end if;
    v_seen := v_seen || v_key;
    if exists (select 1 from public.students s where s.homeroom = v_hr and s.roster_status = 'ACTIVE'
               and lower(public.ll_roster_name(s.first_name, s.last_name)) = lower(v_roster)) then
      raise exception '% already exists in %.', v_roster, v_hr;
    end if;
    v_id := public.ll_next_student_id(v_hr);
    insert into public.students(student_id, first_name, last_name, display_name, homeroom, guild, roster_status)
      values (v_id, v_first, v_last, public.ll_display_name(v_first, v_last), v_hr, v_guild, 'ACTIVE');
    insert into public.player_state(student_id) values (v_id);
    v_out := v_out || jsonb_build_array(jsonb_build_object('studentId', v_id, 'first', v_first, 'last', v_last,
      'name', public.ll_display_name(v_first, v_last), 'rosterName', v_roster, 'homeroom', v_hr, 'guild', v_guild));
    v_count := v_count + 1;
  end loop;
  return jsonb_build_object('ok', true, 'imported', v_count, 'students', v_out, 'now', now());
end $$;

create or replace function public.api_admin_assign_guild_batch(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_ids text[]; v_guild text := public.ll_norm_text(coalesce(p->>'guild', '')); v_n integer;
begin
  select array(select distinct public.ll_norm_id(x) from jsonb_array_elements_text(coalesce(p->'studentIds', '[]'::jsonb)) x
               where public.ll_norm_id(x) <> '') into v_ids;
  if cardinality(v_ids) = 0 then raise exception 'No students selected.'; end if;
  if v_guild <> '' and not public.ll_valid_guild(v_guild) then raise exception 'Invalid guild: %', v_guild; end if;
  if (select count(*) from public.students where student_id = any (v_ids) and roster_status = 'ACTIVE') <> cardinality(v_ids) then
    raise exception 'No student currently exists at %', (select string_agg(i, ', ') from unnest(v_ids) i
      where not exists (select 1 from public.students s where s.student_id = i and s.roster_status = 'ACTIVE'));
  end if;
  update public.students set guild = v_guild, updated_at = now() where student_id = any (v_ids);
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'updated', v_n, 'guild', v_guild, 'studentIds', to_jsonb(v_ids), 'now', now());
end $$;

create or replace function public.api_admin_update_student(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_first text := public.ll_norm_text(coalesce(p->>'first', ''));
  v_last text := public.ll_norm_text(coalesce(p->>'last', '')); s public.students%rowtype; v_old text; v_new text;
begin
  if v_id = '' then raise exception 'Missing studentId.'; end if;
  if v_first = '' or v_last = '' then raise exception 'First and last name are required.'; end if;
  select * into s from public.students where student_id = v_id and roster_status = 'ACTIVE' for update;
  if not found then raise exception 'No student currently exists at %.', v_id; end if;
  v_old := public.ll_roster_name(s.first_name, s.last_name); v_new := public.ll_roster_name(v_first, v_last);
  if exists (select 1 from public.students o where o.homeroom = s.homeroom and o.roster_status = 'ACTIVE'
             and o.student_id <> v_id and lower(public.ll_roster_name(o.first_name, o.last_name)) = lower(v_new)) then
    raise exception '% already exists in %.', v_new, s.homeroom;
  end if;
  update public.students set first_name = v_first, last_name = v_last, display_name = public.ll_display_name(v_first, v_last), updated_at = now()
    where student_id = v_id;
  insert into public.roster_transactions(student_id, student_name, action, homeroom, guild, reason, detail)
    values (v_id, v_new, 'RENAME', s.homeroom, s.guild, 'Teacher Admin', v_old || ' -> ' || v_new);
  return jsonb_build_object('ok', true, 'studentId', v_id, 'first', v_first, 'last', v_last, 'name', v_first || ' ' || v_last,
    'rosterName', v_new, 'now', now());
end $$;

create or replace function public.api_admin_archive_student(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_reason text := public.ll_norm_text(coalesce(p->>'reason', ''));
  s public.students%rowtype; ps public.player_state%rowtype; v_name text;
begin
  if v_id = '' then raise exception 'Missing studentId.'; end if;
  if v_reason = '' then raise exception 'A reason is required to archive a student.'; end if;
  select * into s from public.students where student_id = v_id and roster_status = 'ACTIVE' for update;
  if not found then raise exception 'No student currently exists at %.', v_id; end if;
  perform public.ll_ensure_player_state(v_id);
  select * into ps from public.player_state where student_id = v_id for update;
  v_name := public.ll_roster_name(s.first_name, s.last_name);
  insert into public.archived_roster(student_id, student_name, homeroom, guild, roster_snapshot, hp_snapshot, archived_at, reason)
  values (v_id, v_name, s.homeroom, s.guild,
    jsonb_build_object('Name', v_name, 'Guild', s.guild, 'Homeroom', s.homeroom, 'PortraitURL', s.portrait_url,
      'CompanionURL', ps.companion_url, 'Skills', array_to_string(ps.roster_skills, ', '), 'Attributes', ps.base_attributes),
    jsonb_build_object('baseHP', ps.base_hp, 'currentHP', ps.current_hp), now(), v_reason)
  on conflict (student_id) do update set student_name = excluded.student_name, homeroom = excluded.homeroom, guild = excluded.guild,
    roster_snapshot = excluded.roster_snapshot, hp_snapshot = excluded.hp_snapshot, archived_at = excluded.archived_at, reason = excluded.reason;
  update public.students set roster_status = 'ARCHIVED', archived_at = now(), updated_at = now() where student_id = v_id;
  insert into public.roster_transactions(student_id, student_name, action, homeroom, guild, reason, detail)
    values (v_id, v_name, 'ARCHIVE', s.homeroom, s.guild, v_reason, 'StudentID reserved; XP, skills, inventory, and transaction history retained.');
  return jsonb_build_object('ok', true, 'studentId', v_id, 'archived', true, 'reason', v_reason, 'now', now());
end $$;

create or replace function public.api_admin_archived_students() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'now', now(), 'rows', coalesce(jsonb_agg(jsonb_build_object(
    'studentId', a.student_id, 'studentName', a.student_name, 'homeroom', a.homeroom, 'guild', a.guild,
    'archivedAt', a.archived_at, 'reason', a.reason) order by a.archived_at desc), '[]'::jsonb))
  from public.archived_roster a join public.students s on s.student_id = a.student_id and s.roster_status = 'ARCHIVED'
$$;

create or replace function public.api_admin_restore_student(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); s public.students%rowtype; a public.archived_roster%rowtype;
  v_base integer; v_cur integer; v_name text;
begin
  if v_id = '' then raise exception 'Missing studentId.'; end if;
  select * into s from public.students where student_id = v_id and roster_status = 'ARCHIVED' for update;
  if not found then raise exception 'Only archived students can be restored.'; end if;
  select * into a from public.archived_roster where student_id = v_id;
  if not found then raise exception 'Archived roster snapshot is missing.'; end if;
  v_name := public.ll_roster_name(s.first_name, s.last_name);
  update public.students set roster_status = 'ACTIVE', archived_at = null, updated_at = now() where student_id = v_id;
  v_base := greatest(1, least(20, round(public.ll_num(a.hp_snapshot->>'baseHP', 20))::int));
  v_cur := greatest(0, least(v_base, round(public.ll_num(a.hp_snapshot->>'currentHP', v_base))::int));
  update public.player_state set base_hp = v_base, current_hp = v_cur, updated_at = now() where student_id = v_id;
  insert into public.roster_transactions(student_id, student_name, action, homeroom, guild, reason, detail)
    values (v_id, v_name, 'RESTORE', a.homeroom, a.guild, 'Teacher Admin', 'Restored from Archived_Roster snapshot.');
  delete from public.archived_roster where student_id = v_id;
  return jsonb_build_object('ok', true, 'studentId', v_id, 'restored', true, 'now', now());
end $$;

-- Returns the media URLs so the Edge Function can delete the R2 objects afterwards.
create or replace function public.api_admin_delete_archived_student(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_reason text := public.ll_norm_text(coalesce(p->>'reason', ''));
  s public.students%rowtype; ps public.player_state%rowtype; v_portrait text; v_companion text;
begin
  if v_id = '' then raise exception 'Missing studentId.'; end if;
  if v_reason = '' then raise exception 'A reason is required for permanent deletion.'; end if;
  select * into s from public.students where student_id = v_id and roster_status = 'ARCHIVED' for update;
  if not found then raise exception 'Only archived students can be permanently deleted.'; end if;
  select * into ps from public.player_state where student_id = v_id;
  v_portrait := coalesce(nullif(s.portrait_url, ''), (select a.roster_snapshot->>'PortraitURL' from public.archived_roster a where a.student_id = v_id), '');
  v_companion := coalesce(ps.companion_url, '');

  delete from public.hp_transactions where student_id = v_id;
  delete from public.xp_transactions where student_id = v_id;
  delete from public.skill_transactions where student_id = v_id;
  delete from public.inventory_transactions where student_id = v_id;
  delete from public.ability_transactions where student_id = v_id;
  delete from public.media_transactions where student_id = v_id;
  delete from public.roster_transactions where student_id = v_id;
  delete from public.archived_roster where student_id = v_id;
  delete from public.player_state where student_id = v_id;
  update public.students set first_name = '', last_name = '', display_name = '', homeroom = '', guild = '', portrait_url = '',
    roster_status = 'DELETED', updated_at = now() where student_id = v_id;
  insert into public.roster_transactions(student_id, student_name, action, homeroom, guild, reason, detail)
    values (v_id, '', 'PERMANENT_DELETE', '', '', v_reason, 'Player data erased; StudentID remains permanently reserved.');
  return jsonb_build_object('ok', true, 'studentId', v_id, 'deleted', true, 'reason', v_reason,
    'portraitUrl', v_portrait, 'companionUrl', v_companion, 'now', now());
end $$;

create or replace function public.api_admin_flag_media_cleanup(p_student_id text) returns void
language sql security definer set search_path = ''
as $$
  update public.roster_transactions set detail = 'Player data erased; one or more managed media files require manual cleanup.'
  where id = (select max(id) from public.roster_transactions where student_id = p_student_id and action = 'PERMANENT_DELETE')
$$;

create or replace function public.api_admin_move_student(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_old text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_hr text := public.ll_norm_text(coalesce(p->>'homeroom', ''));
  v_reason text := public.ll_norm_text(coalesce(p->>'reason', '')); s public.students%rowtype; v_new text; ps public.player_state%rowtype;
  v_name text;
begin
  if v_old = '' then raise exception 'Missing studentId.'; end if;
  if v_hr = '' or public.ll_homeroom_capacity(v_hr) < 1 then raise exception 'Choose a valid destination homeroom.'; end if;
  if v_reason = '' then raise exception 'A reason is required for a homeroom move.'; end if;
  perform pg_advisory_xact_lock(7002);
  select * into s from public.students where student_id = v_old and roster_status = 'ACTIVE' for update;
  if not found then raise exception 'No student currently exists at %.', v_old; end if;
  if s.homeroom = v_hr then raise exception 'Student is already in that homeroom.'; end if;
  perform public.ll_ensure_player_state(v_old);
  select * into ps from public.player_state where student_id = v_old for update;
  v_name := public.ll_roster_name(s.first_name, s.last_name);
  if exists (select 1 from public.students o where o.homeroom = v_hr and o.roster_status = 'ACTIVE'
             and lower(public.ll_roster_name(o.first_name, o.last_name)) = lower(v_name)) then
    raise exception '% already exists in %.', v_name, v_hr;
  end if;
  v_new := public.ll_next_student_id(v_hr);

  insert into public.students(student_id, first_name, last_name, display_name, homeroom, guild, portrait_url, roster_status)
    values (v_new, s.first_name, s.last_name, s.display_name, v_hr, s.guild, s.portrait_url, 'ACTIVE');
  insert into public.player_state(student_id, base_hp, current_hp, xp_balance, skill_tokens, base_attributes, bonus_attributes,
      roster_skills, purchased_skills, inventory, companion_url, companion_status)
    values (v_new, ps.base_hp, ps.current_hp, ps.xp_balance, ps.skill_tokens, ps.base_attributes, ps.bonus_attributes,
      ps.roster_skills, ps.purchased_skills, ps.inventory, ps.companion_url, ps.companion_status);
  update public.hp_transactions set student_id = v_new where student_id = v_old;
  update public.xp_transactions set student_id = v_new where student_id = v_old;
  update public.skill_transactions set student_id = v_new where student_id = v_old;
  update public.inventory_transactions set student_id = v_new where student_id = v_old;
  update public.ability_transactions set student_id = v_new where student_id = v_old;
  update public.media_transactions set student_id = v_new where student_id = v_old;
  update public.roster_transactions set student_id = v_new where student_id = v_old;
  delete from public.player_state where student_id = v_old;
  update public.students set roster_status = 'MOVED', moved_to_student_id = v_new, archived_at = now(), updated_at = now(),
    first_name = '', last_name = '', display_name = '', guild = '', portrait_url = '' where student_id = v_old;
  insert into public.roster_transactions(student_id, student_name, action, homeroom, guild, reason, detail)
    values (v_new, v_name, 'MOVE_HOMEROOM', v_hr, s.guild, v_reason, v_old || ' (' || s.homeroom || ') -> ' || v_new || ' (' || v_hr || ')');
  return jsonb_build_object('ok', true, 'oldStudentId', v_old, 'studentId', v_new, 'homeroom', v_hr, 'reason', v_reason,
    'portraitUrl', s.portrait_url, 'companionUrl', ps.companion_url, 'now', now());
end $$;

-- ---------------------------------------------------------------------------
-- Media references (files stay in R2; only URLs/config live in Postgres)
-- ---------------------------------------------------------------------------
create or replace function public.api_admin_media_context(p_student_id text) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare s public.students%rowtype; ps public.player_state%rowtype; v_id text := public.ll_norm_id(p_student_id);
begin
  select * into s from public.students where student_id = v_id and roster_status = 'ACTIVE';
  if not found then raise exception 'Active student not found: %', v_id; end if;
  select * into ps from public.player_state where student_id = v_id;
  return jsonb_build_object('ok', true, 'studentId', v_id, 'studentName', public.ll_roster_name(s.first_name, s.last_name),
    'portraitUrl', s.portrait_url, 'companionUrl', coalesce(ps.companion_url, ''), 'companionStatus', coalesce(ps.companion_status, ''));
end $$;

create or replace function public.api_admin_set_media(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_kind text := upper(coalesce(p->>'kind', ''));
  v_url text := public.ll_norm_text(coalesce(p->>'publicUrl', '')); v_status text; s public.students%rowtype; v_name text;
begin
  select * into s from public.students where student_id = v_id and roster_status = 'ACTIVE';
  if not found then raise exception 'Active student not found: %', v_id; end if;
  v_name := public.ll_roster_name(s.first_name, s.last_name);
  v_status := case when upper(public.ll_norm_text(coalesce(p->>'companionStatus', ''))) in ('FALLEN','DEAD') then 'Fallen' else 'Active' end;
  if v_kind = 'PORTRAIT' then
    update public.students set portrait_url = v_url, updated_at = now() where student_id = v_id;
  elsif v_kind = 'COMPANION' then
    perform public.ll_ensure_player_state(v_id);
    update public.player_state set companion_url = v_url, companion_status = v_status, updated_at = now() where student_id = v_id;
  else raise exception 'Media kind must be PORTRAIT or COMPANION.'; end if;
  insert into public.media_transactions(student_id, student_name, kind, action, object_key, public_url, bucket, note)
    values (v_id, v_name, v_kind, coalesce(nullif(p->>'action', ''), 'UPLOAD'), coalesce(p->>'objectKey', ''), v_url,
            case when coalesce(p->>'bucket', '') <> '' then 'R2:' || (p->>'bucket') else '' end, coalesce(p->>'fileName', ''));
  return jsonb_build_object('ok', true, 'studentId', v_id, 'kind', v_kind, 'publicUrl', v_url, 'now', now());
end $$;

create or replace function public.api_admin_update_companion(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_url text := public.ll_norm_text(coalesce(p->>'companionUrl', ''));
  v_status text := case when upper(public.ll_norm_text(coalesce(p->>'companionStatus', ''))) in ('FALLEN','DEAD') then 'Fallen' else 'Active' end;
  v_prior text; s public.students%rowtype;
begin
  if v_id = '' then raise exception 'Missing studentId.'; end if;
  select * into s from public.students where student_id = v_id and roster_status = 'ACTIVE';
  if not found then raise exception 'Active student not found: %', v_id; end if;
  perform public.ll_ensure_player_state(v_id);
  select companion_url into v_prior from public.player_state where student_id = v_id for update;
  update public.player_state set companion_url = v_url, companion_status = v_status, updated_at = now() where student_id = v_id;
  insert into public.media_transactions(student_id, student_name, kind, action, public_url, bucket, note)
    values (v_id, public.ll_roster_name(s.first_name, s.last_name), 'COMPANION',
      case when v_url = '' and coalesce(v_prior, '') <> '' then 'REMOVE' else 'UPDATE_STATE' end, v_url,
      case when coalesce(p->>'bucket', '') <> '' then 'R2:' || (p->>'bucket') else '' end, 'Status=' || v_status);
  return jsonb_build_object('ok', true, 'studentId', v_id, 'companionUrl', v_url, 'companionStatus', v_status,
    'priorCompanionUrl', coalesce(v_prior, ''), 'now', now());
end $$;

-- After an R2 object is moved/renamed, point the stored references at the new URLs.
create or replace function public.api_admin_rewrite_media_urls(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_id text := public.ll_norm_id(coalesce(p->>'studentId', ''));
begin
  if coalesce(p->>'portraitUrl', '') <> '' then update public.students set portrait_url = p->>'portraitUrl', updated_at = now() where student_id = v_id; end if;
  if coalesce(p->>'companionUrl', '') <> '' then update public.player_state set companion_url = p->>'companionUrl', updated_at = now() where student_id = v_id; end if;
  return jsonb_build_object('ok', true);
end $$;

-- Re-base stored R2 public URLs when the public base URL changes.
create or replace function public.api_admin_rebase_media_urls(p_old_base text, p_new_base text) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_old text := regexp_replace(coalesce(p_old_base, ''), '/+$', ''); v_new text := regexp_replace(coalesce(p_new_base, ''), '/+$', '');
  v_comp integer; v_roster integer;
begin
  update public.player_state set companion_url = v_new || '/' || (regexp_match(companion_url, '/((?:portraits|companions)/[^?#]+)(\?[^#]*)?$', 'i'))[1]
        || coalesce((regexp_match(companion_url, '(\?[^#]*)$'))[1], '')
    where public.ll_media_key(companion_url) is not null
      and (companion_url ~* '\.r2\.cloudflarestorage\.com(/|$)' or (v_old <> '' and left(companion_url, length(v_old) + 1) = v_old || '/'));
  get diagnostics v_comp = row_count;
  update public.students set portrait_url = v_new || '/' || (regexp_match(portrait_url, '/((?:portraits|companions)/[^?#]+)(\?[^#]*)?$', 'i'))[1]
        || coalesce((regexp_match(portrait_url, '(\?[^#]*)$'))[1], '')
    where public.ll_media_key(portrait_url) is not null
      and (portrait_url ~* '\.r2\.cloudflarestorage\.com(/|$)' or (v_old <> '' and left(portrait_url, length(v_old) + 1) = v_old || '/'));
  get diagnostics v_roster = row_count;
  return jsonb_build_object('companionUrls', v_comp, 'rosterUrls', v_roster, 'total', v_comp + v_roster);
end $$;

create or replace function public.api_media_config_get() returns jsonb
language sql stable security definer set search_path = ''
as $$ select coalesce((select setting_value from public.app_settings where setting_key = 'media_r2'), '{}'::jsonb) $$;

create or replace function public.api_media_config_set(p jsonb) returns void
language sql security definer set search_path = ''
as $$
  insert into public.app_settings(setting_key, setting_value) values ('media_r2', p)
  on conflict (setting_key) do update set setting_value = excluded.setting_value, updated_at = now()
$$;

-- ---------------------------------------------------------------------------
-- System status / player-state integrity
-- ---------------------------------------------------------------------------
create or replace function public.api_admin_system_status() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'playerStateReady', true, 'masterLookupWired', true, 'idIntegrityOk', true,
    'invalidPlayerStateIds', '[]'::jsonb, 'duplicatePlayerStateIds', '[]'::jsonb,
    'missingPlayerStateIds', coalesce((select jsonb_agg(s.student_id order by s.student_id) from public.students s
        where s.roster_status = 'ACTIVE' and not exists (select 1 from public.player_state ps where ps.student_id = s.student_id)), '[]'::jsonb),
    'migrationRequired', false, 'playerStateRows', (select count(*) from public.students),
    'reservedStudentIds', coalesce((select jsonb_agg(student_id order by student_id) from public.students), '[]'::jsonb),
    'adminApiVersion', '2026-09-18.2',
    'mediaConfigured', coalesce((select (v->>'accountId', v->>'accessKeyId', v->>'secretEnc', v->>'bucket', v->>'publicBaseUrl') is not null
        and coalesce(v->>'accountId','') <> '' and coalesce(v->>'accessKeyId','') <> '' and coalesce(v->>'secretEnc','') <> ''
        and coalesce(v->>'bucket','') <> '' and coalesce(v->>'publicBaseUrl','') <> ''
        from (select setting_value as v from public.app_settings where setting_key = 'media_r2') q), false),
    'mediaProvider', 'R2',
    'mediaBucket', coalesce((select setting_value->>'bucket' from public.app_settings where setting_key = 'media_r2'), ''),
    'mediaPublicBaseUrl', coalesce((select setting_value->>'publicBaseUrl' from public.app_settings where setting_key = 'media_r2'), ''),
    'now', now())
$$;

create or replace function public.api_admin_migrate_player_state() returns jsonb
language plpgsql security definer set search_path = ''
as $$
begin
  insert into public.player_state(student_id) select student_id from public.students s
    where s.roster_status = 'ACTIVE' on conflict (student_id) do nothing;
  return public.api_admin_system_status();
end $$;

-- ---------------------------------------------------------------------------
-- Annual rollover
-- ---------------------------------------------------------------------------
create or replace function public.ll_rollover_media_keys() returns text[]
language sql stable security definer set search_path = ''
as $$
  select coalesce(array_agg(distinct k order by k), '{}') from (
    select public.ll_media_key(portrait_url) as k from public.students
    union all select public.ll_media_key(companion_url) from public.player_state
    union all select public.ll_media_key(object_key) from public.media_transactions
    union all select public.ll_media_key(public_url) from public.media_transactions
    union all select case when object_key ~* '^(portraits|companions)/[^/]+\.[A-Za-z0-9]+$' then object_key end from public.media_transactions
    union all select public.ll_media_key(roster_snapshot->>'PortraitURL') from public.archived_roster
    union all select public.ll_media_key(roster_snapshot->>'CompanionURL') from public.archived_roster
  ) q where k is not null
$$;

create or replace function public.ll_first_ids() returns jsonb
language sql immutable set search_path = ''
as $$ select jsonb_object_agg(hr, hr || '-001') from unnest(array['8-1','8-2','8-3','8-4','8-5','8-6','8-7','8-8','8-9','8-10']) hr $$;

create or replace function public.api_admin_rollover_preview() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'activeStudents', (select count(*) from public.students where roster_status = 'ACTIVE'),
    'reservedStudentIds', (select count(*) from public.students),
    'archivedStudents', (select count(*) from public.students where roster_status = 'ARCHIVED'),
    'movedDeletedReservations', (select count(*) from public.students where roster_status in ('MOVED','DELETED')),
    'mediaObjects', cardinality(public.ll_rollover_media_keys()),
    'activeBattles', coalesce((select jsonb_agg(homeroom order by homeroom) from public.battle_controls where status = 'ACTIVE'), '[]'::jsonb),
    'archiveSheetCount', 21, 'firstIds', public.ll_first_ids(),
    'lastArchiveLabel', coalesce((select label from public.school_year_archives order by created_at desc limit 1), ''),
    'lastArchiveUrl', '',
    'lastRolloverAt', coalesce((select created_at::text from public.school_year_archives order by created_at desc limit 1), ''),
    'now', now())
$$;

create or replace function public.api_admin_start_new_school_year(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_label text := regexp_replace(public.ll_norm_text(coalesce(p->>'archiveLabel', '')), '[\\/:*?"<>|]+', '-', 'g');
  v_ack boolean := lower(coalesce(p->>'acknowledged', 'false')) in ('true','1','yes','y');
  v_active text; v_payload jsonb := '{}'; v_counts jsonb := '{}'; v_id uuid := gen_random_uuid(); v_keys text[]; v_cleared integer;
  t text; v_n bigint; v_tables text[] := array['students','player_state','hp_transactions','xp_transactions','skill_transactions',
    'inventory_transactions','ability_transactions','roster_transactions','archived_roster','media_transactions','boss_instances',
    'boss_events','battle_sessions','guild_actions','guild_action_events','final_examiner_classes','final_examiner_bosses','final_examiner_events'];
begin
  if v_label = '' then raise exception 'Enter the school year being archived, such as 2026-27.'; end if;
  if length(v_label) > 60 then raise exception 'School-year archive label is too long.'; end if;
  if not v_ack then raise exception 'Confirm that you understand the live student roster will be reset.'; end if;
  if public.ll_norm_text(coalesce(p->>'confirmation', '')) <> 'START NEW SCHOOL YEAR' then
    raise exception 'Type START NEW SCHOOL YEAR exactly to continue.';
  end if;
  perform pg_advisory_xact_lock(7001);
  perform pg_advisory_xact_lock(7002);
  select string_agg(homeroom, ', ' order by homeroom) into v_active from public.battle_controls where status = 'ACTIVE';
  if v_active is not null then raise exception 'End active battles before starting a new school year: %', v_active; end if;

  select count(*) into v_cleared from public.students where roster_status = 'ACTIVE';
  v_keys := public.ll_rollover_media_keys();

  -- Archive and reset in ONE transaction: there is no state where the archive exists
  -- but the reset half-finished, or the reset happened without an archive.
  foreach t in array v_tables loop
    execute format('select coalesce(jsonb_agg(to_jsonb(x)), ''[]''::jsonb), count(*) from public.%I x', t) into v_payload, v_n;
    v_counts := v_counts || jsonb_build_object(t, v_n);
    v_payload := jsonb_build_object(t, v_payload);
    insert into public.school_year_archives(archive_id, label, table_counts, payload)
      values (v_id, v_label, '{}', v_payload)
      on conflict (archive_id) do update set payload = public.school_year_archives.payload || excluded.payload;
  end loop;
  update public.school_year_archives set table_counts = v_counts where archive_id = v_id;

  delete from public.guild_action_events where true; delete from public.guild_actions where true; delete from public.battle_sessions where true;
  delete from public.boss_events where true; delete from public.boss_instances where true;
  delete from public.final_examiner_events where true; delete from public.final_examiner_bosses where true; delete from public.final_examiner_classes where true;
  delete from public.hp_transactions where true; delete from public.xp_transactions where true; delete from public.skill_transactions where true;
  delete from public.inventory_transactions where true; delete from public.ability_transactions where true; delete from public.roster_transactions where true;
  delete from public.media_transactions where true; delete from public.archived_roster where true; delete from public.player_state where true;
  update public.students set moved_to_student_id = null where true; delete from public.students where true;
  update public.store_settings set store_locked = true, open_nonce = replace(gen_random_uuid()::text, '-', ''), updated_at = now() where id;
  update public.battle_controls set status = 'INACTIVE', quest = '', round = 1, turn = 'GUILD', pair_to = '', leader_homeroom = '',
    active_battle_session_id = '', boss_key = '', boss_instance_id = '', current_state_summary = 'Inactive', last_updated = now() where true;

  return jsonb_build_object('ok', true, 'archiveLabel', v_label, 'archiveName', 'Lakeshore Legends Archive - ' || v_label,
    'archiveUrl', '', 'archiveId', v_id, 'archiveSheets', jsonb_array_length(to_jsonb(v_tables)), 'clearedStudents', v_cleared,
    'clearedSheets', v_counts, 'mediaKeys', to_jsonb(v_keys), 'storeClosed', true, 'firstIds', public.ll_first_ids(), 'now', now());
end $$;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
