-- Teacher student management: list, full snapshot, edit anything, account tools, audit trail.
-- Any active teacher may edit any student. Every edit records who, when, before and after.

create table if not exists public.student_edit_audit (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  actor text not null default '',
  student_id text not null,
  action text not null,
  note text not null default '',
  before jsonb,
  after jsonb
);
create index if not exists student_edit_audit_student on public.student_edit_audit(student_id, at desc);
alter table public.student_edit_audit enable row level security;
revoke all on public.student_edit_audit from anon, authenticated;
grant all on public.student_edit_audit to service_role;

-- Everything a teacher can edit about one student, as one JSON document.
create or replace function public.ll_student_snapshot(p_student_id text) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare s public.students%rowtype; ps public.player_state%rowtype; a record;
begin
  select * into s from public.students where student_id = p_student_id;
  if not found then raise exception 'Student not found.'; end if;
  select * into ps from public.player_state where student_id = p_student_id;
  select email into a from public.student_accounts where student_id = p_student_id;
  return jsonb_build_object(
    'student', jsonb_build_object('id', s.student_id, 'firstName', s.first_name, 'lastName', s.last_name, 'displayName', s.display_name,
      'homeroom', s.homeroom, 'guild', s.guild, 'status', s.roster_status),
    'account', jsonb_build_object('hasAccount', a.email is not null, 'email', a.email,
      'hasCode', exists (select 1 from public.student_world_codes where student_id = p_student_id),
      'activeSessions', (select count(*) from public.student_sessions where student_id = p_student_id and revoked_at is null and expires_at > now())),
    'player', case when ps.student_id is null then null else jsonb_build_object('xp', ps.xp_balance, 'tokens', ps.skill_tokens,
      'renownBonus', ps.renown_bonus, 'title', ps.title, 'baseHp', ps.base_hp, 'currentHp', ps.current_hp,
      'baseAttributes', ps.base_attributes, 'bonusAttributes', ps.bonus_attributes, 'attributes', public.ll_attr_snapshot(p_student_id)->'final',
      'companionUrl', ps.companion_url, 'companionStatus', ps.companion_status,
      'renown', public.ll_renown(p_student_id), 'legendRank', public.ll_legend_rank(public.ll_renown(p_student_id))) end,
    'skills', coalesce((select jsonb_agg(jsonb_build_object('skillId', skill_id, 'rank', rank, 'practice', practice) order by skill_id)
                        from public.player_skills where student_id = p_student_id), '[]'::jsonb),
    'techniques', coalesce((select jsonb_object_agg(tier::text, technique_id) from public.player_techniques where student_id = p_student_id), '{}'::jsonb),
    'inventory', coalesce((select jsonb_object_agg(item_key, qty) from public.player_items where student_id = p_student_id), '{}'::jsonb),
    'equipment', coalesce((select jsonb_object_agg(slot, item_key) from public.player_items where student_id = p_student_id and slot is not null and slot <> 'fate'), '{}'::jsonb),
    'materials', coalesce((select jsonb_object_agg(material_id, qty) from public.player_materials where student_id = p_student_id and qty > 0), '{}'::jsonb));
end $$;

create or replace function public.api_admin_student_list(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'students', coalesce(jsonb_agg(jsonb_build_object(
    'studentId', s.student_id, 'name', coalesce(nullif(s.display_name, ''), trim(s.first_name || ' ' || s.last_name)),
    'firstName', s.first_name, 'lastName', s.last_name, 'homeroom', s.homeroom, 'guild', s.guild, 'status', s.roster_status,
    'hasAccount', a.student_id is not null, 'email', a.email, 'hasCode', c.student_id is not null,
    'xp', ps.xp_balance, 'tokens', ps.skill_tokens, 'legendRank', public.ll_legend_rank(public.ll_renown(s.student_id))
  ) order by s.homeroom, s.last_name, s.first_name), '[]'::jsonb))
  from public.students s
    left join public.student_accounts a on a.student_id = s.student_id
    left join public.student_world_codes c on c.student_id = s.student_id
    left join public.player_state ps on ps.student_id = s.student_id
  where (coalesce(p->>'status', '') = '' and s.roster_status in ('ACTIVE','RESERVED') or s.roster_status = upper(coalesce(p->>'status', '')))
    and (coalesce(p->>'homeroom', '') = '' or s.homeroom = p->>'homeroom')
    and (coalesce(p->>'search', '') = '' or lower(s.first_name || ' ' || s.last_name || ' ' || s.display_name || ' ' || s.student_id || ' ' || coalesce(a.email, ''))
         like '%' || lower(p->>'search') || '%')
$$;

create or replace function public.api_admin_student_detail(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_id text := public.ll_norm_id(coalesce(p->>'studentId', ''));
begin
  perform public.ll_active_player(v_id);
  return jsonb_build_object('ok', true, 'snapshot', public.ll_student_snapshot(v_id),
    'audit', coalesce((select jsonb_agg(jsonb_build_object('at', at, 'actor', actor, 'action', action, 'note', note) order by at desc)
                       from (select * from public.student_edit_audit where student_id = v_id order by at desc limit 50) x), '[]'::jsonb));
end $$;

-- Partial edit. Send only the sections to change; the same shape the snapshot returns.
create or replace function public.api_admin_student_edit(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); c jsonb := coalesce(p->'changes', '{}'::jsonb);
  v_actor text := public.ll_norm_text(coalesce(p->>'actor', '')); v_note text := public.ll_norm_text(coalesce(p->>'note', ''));
  v_before jsonb; v_after jsonb; ps public.player_state%rowtype; v_new integer; r record; k text; e jsonb; v_names text[]; v_inv jsonb;
begin
  ps := public.ll_active_player(v_id);
  v_before := public.ll_student_snapshot(v_id);
  select * into ps from public.player_state where student_id = v_id for update;

  if c ? 'student' then
    update public.students set
      first_name = coalesce(nullif(public.ll_norm_text(c->'student'->>'firstName'), ''), first_name),
      last_name = coalesce(nullif(public.ll_norm_text(c->'student'->>'lastName'), ''), last_name),
      display_name = coalesce(nullif(public.ll_norm_text(c->'student'->>'displayName'), ''), display_name),
      homeroom = coalesce(nullif(public.ll_norm_text(c->'student'->>'homeroom'), ''), homeroom),
      guild = coalesce(nullif(public.ll_norm_text(c->'student'->>'guild'), ''), guild), updated_at = now()
      where student_id = v_id;
  end if;

  if c ? 'player' then
    e := c->'player';
    if e ? 'xp' then
      v_new := greatest(0, (e->>'xp')::int);
      if v_new <> ps.xp_balance then
        insert into public.xp_transactions(student_id, transaction_type, xp, target, points, balance_before, balance_after, note, window_label)
          values (v_id, case when v_new > ps.xp_balance then 'EARN' else 'SPEND' end, abs(v_new - ps.xp_balance), 'ADMIN', 0, ps.xp_balance, v_new,
                  coalesce(nullif(v_note, ''), 'Teacher edit'), 'Teacher Admin');
        update public.player_state set xp_balance = v_new where student_id = v_id;
      end if;
    end if;
    if e ? 'tokens' then
      v_new := greatest(0, (e->>'tokens')::int);
      if v_new <> ps.skill_tokens then
        insert into public.skill_transactions(student_id, transaction_type, tokens, before_tokens, after_tokens, source, note)
          values (v_id, case when v_new > ps.skill_tokens then 'EARN' else 'SPEND' end, abs(v_new - ps.skill_tokens), ps.skill_tokens, v_new, 'ADMIN', coalesce(nullif(v_note, ''), 'Teacher edit'));
        update public.player_state set skill_tokens = v_new where student_id = v_id;
      end if;
    end if;
    if e ? 'renownBonus' then update public.player_state set renown_bonus = greatest(0, (e->>'renownBonus')::int) where student_id = v_id; end if;
    if e ? 'title' then update public.player_state set title = left(coalesce(e->>'title', ''), 60) where student_id = v_id; end if;
    if e ? 'baseHp' then update public.player_state set base_hp = least(20, greatest(1, (e->>'baseHp')::int)) where student_id = v_id; end if;
    if e ? 'currentHp' then
      update public.player_state set current_hp = least(base_hp, greatest(0, (e->>'currentHp')::int)) where student_id = v_id;
    end if;
    if e ? 'companionUrl' then update public.player_state set companion_url = coalesce(e->>'companionUrl', '') where student_id = v_id; end if;
    if e ? 'companionStatus' then update public.player_state set companion_status = coalesce(e->>'companionStatus', '') where student_id = v_id; end if;
    foreach k in array array['baseAttributes','bonusAttributes'] loop
      if e ? k then
        for r in select key, value from jsonb_each_text(e->k) loop
          if r.key not in ('STR','DEX','CON','INT','WIS','CHA') then raise exception 'Unknown attribute %', r.key; end if;
          if k = 'baseAttributes' then
            update public.player_state set base_attributes = jsonb_set(base_attributes, array[r.key], to_jsonb(greatest(0, r.value::int))) where student_id = v_id;
          else
            update public.player_state set bonus_attributes = jsonb_set(bonus_attributes, array[r.key], to_jsonb(greatest(0, r.value::int))) where student_id = v_id;
          end if;
        end loop;
      end if;
    end loop;
  end if;

  if c ? 'skills' then
    -- The list is the complete set of skills the student should have (rank 0 or absent = not learned).
    select coalesce(array_agg(d.name), '{}') into v_names from jsonb_array_elements(c->'skills') x
      join public.skill_defs d on d.id = x->>'skillId' where coalesce((x->>'rank')::int, 1) >= 1;
    if jsonb_array_length(c->'skills') <> (select count(*) from jsonb_array_elements(c->'skills') x join public.skill_defs d on d.id = x->>'skillId') then
      raise exception 'Unknown skill in the list.'; end if;
    update public.player_state set purchased_skills = v_names, roster_skills = '{}' where student_id = v_id;
    perform public.ll_sync_player_skills(v_id);
    for r in select x->>'skillId' as sid, least(4, greatest(1, coalesce((x->>'rank')::int, 1))) as rk, greatest(0, coalesce((x->>'practice')::int, 0)) as pr
             from jsonb_array_elements(c->'skills') x where coalesce((x->>'rank')::int, 1) >= 1 loop
      update public.player_skills set rank = r.rk, practice = r.pr, source = case when source = '' then 'teacher' else source end, updated_at = now()
        where student_id = v_id and skill_id = r.sid;
    end loop;
  end if;

  if c ? 'techniques' then
    delete from public.player_techniques where student_id = v_id;
    for r in select key, value from jsonb_each_text(c->'techniques') loop
      insert into public.player_techniques(student_id, tier, technique_id) values (v_id, r.key::smallint, r.value);
    end loop;
  end if;

  if c ? 'inventory' then
    v_inv := '[]'::jsonb;
    for r in select key, value from jsonb_each_text(c->'inventory') loop
      if public.ll_item_id(r.key) is null then raise exception 'Unknown item: %', r.key; end if;
      for k in select generate_series(1, greatest(0, r.value::int))::text loop v_inv := v_inv || to_jsonb(r.key); end loop;
    end loop;
    insert into public.inventory_transactions(student_id, transaction_type, card_key, card_name, quantity, before_inventory, after_inventory, source, note)
      values (v_id, 'SET', '', 'Teacher edit', jsonb_array_length(v_inv), ps.inventory, v_inv, 'ADMIN', coalesce(nullif(v_note, ''), 'Teacher edit'));
    update public.player_state set inventory = v_inv, updated_at = now() where student_id = v_id;
    -- Legacy mirror refreshes quantities; clear then re-apply equipment so slots never point at removed items.
    perform public.ll_sync_player_items(v_id);
  end if;

  if c ? 'equipment' or c ? 'inventory' then
    if c ? 'equipment' then
      update public.player_items set slot = null where student_id = v_id and slot is not null and slot <> 'fate';
      for r in select key as slot, value as item from jsonb_each_text(c->'equipment') loop
        update public.player_items set slot = r.slot where student_id = v_id and item_key = r.item;
        if not found then raise exception 'Cannot equip % because the student does not own it.', r.item; end if;
      end loop;
    end if;
  end if;

  if c ? 'materials' then
    delete from public.player_materials where student_id = v_id;
    for r in select key, value from jsonb_each_text(c->'materials') loop
      if greatest(0, r.value::int) > 0 then insert into public.player_materials(student_id, material_id, qty) values (v_id, r.key, r.value::int); end if;
    end loop;
  end if;

  update public.player_state set updated_at = now() where student_id = v_id;
  v_after := public.ll_student_snapshot(v_id);
  insert into public.student_edit_audit(actor, student_id, action, note, before, after) values (v_actor, v_id, 'edit', v_note, v_before, v_after);
  return jsonb_build_object('ok', true, 'snapshot', v_after);
end $$;

-- Account tools: setpassword, signout, setemail, unlink, newcode (issue a join code via the existing function).
create or replace function public.api_admin_student_account(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_do text := coalesce(p->>'do', '');
  v_actor text := public.ll_norm_text(coalesce(p->>'actor', '')); cfg public.world_auth_settings%rowtype; v_email text; v_pw text; v_n integer;
begin
  perform public.ll_active_player(v_id);
  select * into cfg from public.world_auth_settings where id;
  if v_do = 'setpassword' then
    v_pw := coalesce(p->>'password', '');
    if length(v_pw) < cfg.min_password_length then raise exception 'Use at least % characters.', cfg.min_password_length; end if;
    if not exists (select 1 from public.student_accounts where student_id = v_id) then
      v_email := lower(trim(coalesce(p->>'email', '')));
      if v_email !~ ('^[a-z0-9._%+-]+@' || replace(cfg.email_domain, '.', '\.') || '$') then raise exception 'Give the student''s @% email to create the account.', cfg.email_domain; end if;
      if exists (select 1 from public.student_accounts where email = v_email) then raise exception 'That email belongs to another student.'; end if;
      insert into public.student_accounts(student_id, email, password_hash) values (v_id, v_email, extensions.crypt(v_pw, extensions.gen_salt('bf', 10)));
    else
      update public.student_accounts set password_hash = extensions.crypt(v_pw, extensions.gen_salt('bf', 10)), updated_at = now() where student_id = v_id;
    end if;
    update public.student_sessions set revoked_at = now() where student_id = v_id and revoked_at is null;
    delete from public.student_world_codes where student_id = v_id;
  elsif v_do = 'signout' then
    update public.student_sessions set revoked_at = now() where student_id = v_id and revoked_at is null;
    get diagnostics v_n = row_count;
  elsif v_do = 'setemail' then
    v_email := lower(trim(coalesce(p->>'email', '')));
    if v_email !~ ('^[a-z0-9._%+-]+@' || replace(cfg.email_domain, '.', '\.') || '$') then raise exception 'Use an @% email.', cfg.email_domain; end if;
    if exists (select 1 from public.student_accounts where email = v_email and student_id <> v_id) then raise exception 'That email belongs to another student.'; end if;
    update public.student_accounts set email = v_email, updated_at = now() where student_id = v_id;
    if not found then raise exception 'This student has no account yet.'; end if;
    update public.student_sessions set revoked_at = now() where student_id = v_id and revoked_at is null;
  elsif v_do = 'unlink' then
    delete from public.student_accounts where student_id = v_id;
    delete from public.student_world_codes where student_id = v_id;
    update public.student_sessions set revoked_at = now() where student_id = v_id and revoked_at is null;
  else raise exception 'Unknown account action.';
  end if;
  insert into public.student_edit_audit(actor, student_id, action, note, before, after)
    values (v_actor, v_id, 'account:' || v_do, public.ll_norm_text(coalesce(p->>'note', '')), null, jsonb_build_object('email', (select email from public.student_accounts where student_id = v_id)));
  return jsonb_build_object('ok', true, 'do', v_do, 'account', public.ll_student_snapshot(v_id)->'account');
end $$;

-- Resolve the signed-in teacher's email from a session hash (the router passes it as `actor`).
create or replace function public.ll_teacher_actor(p_hash text) returns text
language sql stable security definer set search_path = ''
as $$ select coalesce((select nullif(email, '') from public.teacher_sessions where token_hash = p_hash and revoked_at is null and expires_at > now()), 'teacher') $$;

create or replace function public.api_admin_student_audit(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'entries', coalesce(jsonb_agg(jsonb_build_object('at', at, 'actor', actor, 'studentId', student_id,
    'action', action, 'note', note, 'before', case when coalesce(p->>'full', '') = 'true' then before end,
    'after', case when coalesce(p->>'full', '') = 'true' then after end) order by at desc), '[]'::jsonb))
  from (select * from public.student_edit_audit where coalesce(p->>'studentId', '') = '' or student_id = p->>'studentId' order by at desc limit 200) x
$$;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('ll_student_snapshot','api_admin_student_list','api_admin_student_detail',
             'api_admin_student_edit','api_admin_student_account','ll_teacher_actor','api_admin_student_audit') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
