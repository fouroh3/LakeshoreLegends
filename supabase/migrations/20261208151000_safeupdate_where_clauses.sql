-- Supabase runs pg_safeupdate: an UPDATE or DELETE without a WHERE clause is rejected. These functions
-- had whole-table statements; each now says `where true` explicitly. (Same behaviour, redefined.)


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

create or replace function public.api_import_promote(p_snapshot uuid, p_replace boolean default false) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  b public.legacy_import_batches%rowtype;
  v_counts jsonb := '{}'; v_warn jsonb := '[]'; n bigint;
begin
  perform pg_advisory_xact_lock(7001); perform pg_advisory_xact_lock(7002); perform pg_advisory_xact_lock(7003);
  select * into b from public.legacy_import_batches where snapshot_id = p_snapshot for update;
  if not found then raise exception 'Snapshot not found.'; end if;
  if coalesce((select setting_value from public.app_settings where setting_key = 'import_promotion_enabled'), 'false'::jsonb) <> 'true'::jsonb then
    raise exception 'Import promotion is disabled on this project (app_settings.import_promotion_enabled). Enable it only on a staging project.';
  end if;
  if b.status <> 'reviewed' then raise exception 'Snapshot must be marked reviewed before promotion (status is %).', b.status; end if;
  if exists (select 1 from public.battle_controls where status <> 'INACTIVE') then raise exception 'End all battles before promoting a snapshot.'; end if;
  if exists (select 1 from public.students) then
    if not p_replace then raise exception 'Live tables already contain students. Pass p_replace = true to replace them.'; end if;
    perform public.ll_wipe_live_data();
  end if;

  if not exists (select 1 from public.legacy_sheet_rows where snapshot_id = p_snapshot and sheet_name ~ '^8-[0-9]+$') then
    raise exception 'Snapshot has no class sheets (8-1 ... 8-10). The class sheets are the roster source of truth.';
  end if;

  -- ---- students -------------------------------------------------------------
  create temp table imp_class on commit drop as
    select public.ll_student_id_for_slot(r.sheet_name, r.source_row - 1) as sid, r.sheet_name as hr, r.source_row, r.row_data
    from public.legacy_sheet_rows r
    where r.snapshot_id = p_snapshot and r.sheet_name ~ '^8-[0-9]+$' and public.ll_field(r.row_data, 'Name', 'StudentName', 'Student Name') <> '';
  create temp table imp_ps on commit drop as
    select public.ll_norm_id(public.ll_field(row_data, 'StudentID', 'ID')) as sid,
           upper(coalesce(nullif(public.ll_field(row_data, 'RosterStatus'), ''), 'ACTIVE')) as st, row_data
    from public.ll_staged(p_snapshot, 'Player_State') where public.ll_field(row_data, 'StudentID', 'ID') <> '';
  create temp table imp_arch on commit drop as
    select public.ll_norm_id(public.ll_field(row_data, 'StudentID')) as sid, row_data, public.ll_try_json(public.ll_field(row_data, 'RosterJSON', 'Roster JSON')) as roster,
           public.ll_try_json(public.ll_field(row_data, 'HPJSON', 'HP JSON')) as hp
    from public.ll_staged(p_snapshot, 'Archived_Roster') where public.ll_field(row_data, 'StudentID') <> '';

  create temp table imp_students on commit drop as
  select u.sid,
    case when p.st in ('ARCHIVED','MOVED','DELETED') then p.st when c.sid is not null then 'ACTIVE' else 'RESERVED' end as status,
    case when c.sid is not null and coalesce(p.st, 'ACTIVE') = 'ACTIVE' then public.ll_field(c.row_data, 'Name', 'StudentName', 'Student Name')
         when p.st = 'ARCHIVED' then coalesce(nullif(a.row_data->>'StudentName', ''), a.roster->>'Name', '') else '' end as roster_name,
    case when c.sid is not null and coalesce(p.st, 'ACTIVE') = 'ACTIVE' then c.hr when p.st = 'ARCHIVED' then coalesce(nullif(public.ll_field(a.row_data, 'Homeroom'), ''), '') else substring(u.sid from '^(8-[0-9]+)-') end as homeroom,
    case when c.sid is not null and coalesce(p.st, 'ACTIVE') = 'ACTIVE' then public.ll_field(c.row_data, 'Guild')
         when p.st = 'ARCHIVED' then public.ll_field(a.row_data, 'Guild') else '' end as guild,
    case when c.sid is not null and coalesce(p.st, 'ACTIVE') = 'ACTIVE' then public.ll_field(c.row_data, 'PortraitURL', 'Portrait URL', 'Portrait')
         when p.st = 'ARCHIVED' then coalesce(a.roster->>'PortraitURL', '') else '' end as portrait,
    p.row_data as ps_row, c.row_data as class_row, a.roster as arch_roster, a.hp as arch_hp,
    public.ll_norm_id(public.ll_field(p.row_data, 'MovedToStudentID')) as moved_to,
    public.ll_ts(public.ll_field(p.row_data, 'ArchivedAt')) as archived_at
  from (select sid from imp_class union select sid from imp_ps) u
  left join imp_class c on c.sid = u.sid left join imp_ps p on p.sid = u.sid left join imp_arch a on a.sid = u.sid;

  if exists (select 1 from imp_students where sid !~ '^8-[0-9]+-[0-9]{3}$') then
    raise exception 'Snapshot contains malformed StudentIDs: %', (select string_agg(sid, ', ') from imp_students where sid !~ '^8-[0-9]+-[0-9]{3}$' limit 5);
  end if;

  insert into public.students(student_id, first_name, last_name, display_name, homeroom, guild, portrait_url, roster_status, archived_at)
  select sid, coalesce(nm.first_name, ''), coalesce(nm.last_name, ''), public.ll_display_name(nm.first_name, nm.last_name),
         coalesce(homeroom, ''), case when public.ll_valid_guild(guild) then guild else '' end, portrait, status, archived_at
  from imp_students left join lateral public.ll_split_name(roster_name) nm on true;
  update public.students s set moved_to_student_id = i.moved_to from imp_students i
    where i.sid = s.student_id and i.moved_to <> '' and exists (select 1 from public.students t where t.student_id = i.moved_to);
  select count(*) into n from public.students; v_counts := v_counts || jsonb_build_object('students', n);
  if exists (select 1 from imp_students where status = 'RESERVED') then
    v_warn := v_warn || jsonb_build_array('Player_State lists ACTIVE students with no named class-sheet row: '
      || (select string_agg(sid, ', ') from imp_students where status = 'RESERVED'));
  end if;

  -- ---- player state ---------------------------------------------------------
  create temp table imp_hp on commit drop as
    select public.ll_norm_id(public.ll_field(row_data, 'StudentID', 'ID')) as sid, row_data from public.ll_staged(p_snapshot, 'HP_State');
  create temp table imp_xp on commit drop as
    select public.ll_norm_id(public.ll_field(row_data, 'StudentID', 'ID')) as sid, row_data from public.ll_staged(p_snapshot, 'XP_State');
  create temp table imp_tok on commit drop as
    select public.ll_norm_id(public.ll_field(row_data, 'StudentID', 'ID')) as sid, row_data from public.ll_staged(p_snapshot, 'Skill_State');
  create temp table imp_purchased on commit drop as
    select public.ll_norm_id(public.ll_field(row_data, 'StudentID', 'ID')) as sid,
           coalesce(public.ll_canonical_skill(public.ll_field(row_data, 'SkillName', 'Skill Name', 'SkillId', 'Skill ID')), public.ll_field(row_data, 'SkillName', 'Skill Name')) as skill, source_row
    from public.ll_staged(p_snapshot, 'Purchased_Skills');

  insert into public.player_state(student_id, base_hp, current_hp, xp_balance, skill_tokens, base_attributes, bonus_attributes,
      roster_skills, purchased_skills, inventory, companion_url, companion_status)
  select i.sid,
    greatest(1, least(20, coalesce(public.ll_int(coalesce(nullif(public.ll_field(h.row_data, 'BaseHP'), ''), i.arch_hp->>'baseHP'), 20), 20))) as base_hp,
    0, greatest(0, coalesce(public.ll_int(public.ll_field(x.row_data, 'Balance'), 0), 0)),
    greatest(0, coalesce(public.ll_int(public.ll_field(t.row_data, 'SkillTokens', 'Skill Tokens'), 0), 0)),
    jsonb_build_object('STR', public.ll_int(coalesce(public.ll_field(i.class_row, 'Strength', 'STR'), i.arch_roster->>'Strength'), 0),
      'DEX', public.ll_int(coalesce(public.ll_field(i.class_row, 'Dexterity', 'DEX'), i.arch_roster->>'Dexterity'), 0),
      'CON', public.ll_int(coalesce(public.ll_field(i.class_row, 'Constitution', 'CON'), i.arch_roster->>'Constitution'), 0),
      'INT', public.ll_int(coalesce(public.ll_field(i.class_row, 'Intelligence', 'INT'), i.arch_roster->>'Intelligence'), 0),
      'WIS', public.ll_int(coalesce(public.ll_field(i.class_row, 'Wisdom', 'WIS'), i.arch_roster->>'Wisdom'), 0),
      'CHA', public.ll_int(coalesce(public.ll_field(i.class_row, 'Charisma', 'CHA'), i.arch_roster->>'Charisma'), 0)),
    jsonb_build_object('STR', public.ll_int(public.ll_field(i.ps_row, 'STR_Bonus'), 0), 'DEX', public.ll_int(public.ll_field(i.ps_row, 'DEX_Bonus'), 0),
      'CON', public.ll_int(public.ll_field(i.ps_row, 'CON_Bonus'), 0), 'INT', public.ll_int(public.ll_field(i.ps_row, 'INT_Bonus'), 0),
      'WIS', public.ll_int(public.ll_field(i.ps_row, 'WIS_Bonus'), 0), 'CHA', public.ll_int(public.ll_field(i.ps_row, 'CHA_Bonus'), 0)),
    coalesce((select array_agg(coalesce(public.ll_canonical_skill(s), s) order by coalesce(public.ll_canonical_skill(s), s))
              from unnest(public.ll_split_list(coalesce(public.ll_field(i.class_row, 'Skills', 'Skill'), i.arch_roster->>'Skills'))) s), '{}'),
    coalesce(array(select q.skill from (select pk.skill, min(pk.source_row) as r from imp_purchased pk where pk.sid = i.sid and pk.skill <> '' group by pk.skill) q order by q.r, q.skill), '{}'),
    to_jsonb(public.ll_split_list(public.ll_field(i.ps_row, 'Inventory'))),
    public.ll_field(i.ps_row, 'CompanionURL', 'Companion URL'),
    case when public.ll_field(i.ps_row, 'CompanionStatus') <> '' then public.ll_field(i.ps_row, 'CompanionStatus') else '' end
  from imp_students i
  left join imp_hp h on h.sid = i.sid left join imp_xp x on x.sid = i.sid left join imp_tok t on t.sid = i.sid
  where i.status in ('ACTIVE','ARCHIVED','RESERVED');
  -- Current HP is applied after base HP so the check constraint always holds.
  update public.player_state ps set current_hp = greatest(0, least(ps.base_hp, coalesce(
      (select public.ll_int(coalesce(nullif(public.ll_field(h.row_data, 'CurrentHP'), ''), public.ll_field(h.row_data, 'BaseHP')), ps.base_hp) from imp_hp h where h.sid = ps.student_id limit 1),
      (select public.ll_int(i.arch_hp->>'currentHP', ps.base_hp) from imp_students i where i.sid = ps.student_id), ps.base_hp))) where true;
  select count(*) into n from public.player_state; v_counts := v_counts || jsonb_build_object('player_state', n);

  -- ---- transactions (rows for unknown students are skipped and reported) -----
  create temp table imp_orphans(sheet text, cnt bigint) on commit drop;

  insert into public.hp_transactions(session_id, student_id, delta, before_hp, after_hp, note, created_at)
  select public.ll_field(row_data, 'SessionID', 'Session Id'), public.ll_norm_id(public.ll_field(row_data, 'StudentID')),
         public.ll_int(public.ll_field(row_data, 'Delta')), public.ll_int(public.ll_field(row_data, 'Before')),
         public.ll_int(public.ll_field(row_data, 'After')), public.ll_field(row_data, 'Note'),
         coalesce(public.ll_ts(public.ll_field(row_data, 'Timestamp')), now())
  from public.ll_staged(p_snapshot, 'HP_Log') where exists (select 1 from public.students s where s.student_id = public.ll_norm_id(public.ll_field(row_data, 'StudentID')));
  insert into imp_orphans select 'HP_Log', count(*) from public.ll_staged(p_snapshot, 'HP_Log')
    where not exists (select 1 from public.students s where s.student_id = public.ll_norm_id(public.ll_field(row_data, 'StudentID')));

  insert into public.xp_transactions(student_id, transaction_type, xp, target, points, balance_before, balance_after, note, window_label, open_nonce, created_at)
  select public.ll_norm_id(public.ll_field(row_data, 'StudentID')), upper(coalesce(nullif(public.ll_field(row_data, 'Type'), ''), 'EARN')),
         public.ll_int(public.ll_field(row_data, 'XP')), public.ll_field(row_data, 'Target'), public.ll_int(public.ll_field(row_data, 'Points')),
         public.ll_int(public.ll_field(row_data, 'BalanceBefore')), public.ll_int(public.ll_field(row_data, 'BalanceAfter')),
         public.ll_field(row_data, 'Note'), public.ll_field(row_data, 'WindowLabel'), public.ll_field(row_data, 'OpenNonce'),
         coalesce(public.ll_ts(public.ll_field(row_data, 'Timestamp')), now())
  from public.ll_staged(p_snapshot, 'XP_Transactions') where exists (select 1 from public.students s where s.student_id = public.ll_norm_id(public.ll_field(row_data, 'StudentID')));
  insert into imp_orphans select 'XP_Transactions', count(*) from public.ll_staged(p_snapshot, 'XP_Transactions')
    where not exists (select 1 from public.students s where s.student_id = public.ll_norm_id(public.ll_field(row_data, 'StudentID')));

  insert into public.skill_transactions(student_id, transaction_type, skill_id, skill_name, tokens, before_tokens, after_tokens, source, note, created_at)
  select public.ll_norm_id(public.ll_field(row_data, 'StudentID')), upper(coalesce(nullif(public.ll_field(row_data, 'Type'), ''), 'EARN')),
         public.ll_field(row_data, 'SkillId', 'Skill ID'), public.ll_field(row_data, 'SkillName', 'Skill Name'), public.ll_int(public.ll_field(row_data, 'Tokens')),
         public.ll_int(public.ll_field(row_data, 'BeforeTokens')), public.ll_int(public.ll_field(row_data, 'AfterTokens')),
         public.ll_field(row_data, 'Source'), public.ll_field(row_data, 'Note'), coalesce(public.ll_ts(public.ll_field(row_data, 'Timestamp')), now())
  from public.ll_staged(p_snapshot, 'Skill_Transactions') where exists (select 1 from public.students s where s.student_id = public.ll_norm_id(public.ll_field(row_data, 'StudentID')));
  insert into imp_orphans select 'Skill_Transactions', count(*) from public.ll_staged(p_snapshot, 'Skill_Transactions')
    where not exists (select 1 from public.students s where s.student_id = public.ll_norm_id(public.ll_field(row_data, 'StudentID')));

  insert into public.inventory_transactions(student_id, transaction_type, card_key, card_name, quantity, before_inventory, after_inventory, source, note, created_at)
  select public.ll_norm_id(public.ll_field(row_data, 'StudentID')), upper(public.ll_field(row_data, 'Type')), public.ll_field(row_data, 'CardKey'),
         public.ll_field(row_data, 'CardName'), public.ll_int(public.ll_field(row_data, 'Quantity')),
         to_jsonb(public.ll_split_list(public.ll_field(row_data, 'BeforeInventory'))), to_jsonb(public.ll_split_list(public.ll_field(row_data, 'AfterInventory'))),
         public.ll_field(row_data, 'Source'), public.ll_field(row_data, 'Note'), coalesce(public.ll_ts(public.ll_field(row_data, 'Timestamp')), now())
  from public.ll_staged(p_snapshot, 'Inventory_Transactions') where exists (select 1 from public.students s where s.student_id = public.ll_norm_id(public.ll_field(row_data, 'StudentID')));
  insert into imp_orphans select 'Inventory_Transactions', count(*) from public.ll_staged(p_snapshot, 'Inventory_Transactions')
    where not exists (select 1 from public.students s where s.student_id = public.ll_norm_id(public.ll_field(row_data, 'StudentID')));

  insert into public.ability_transactions(student_id, action, field, before_value, after_value, source, note, created_at)
  select public.ll_norm_id(public.ll_field(row_data, 'StudentID')), public.ll_field(row_data, 'Action'), public.ll_field(row_data, 'Field'),
         to_jsonb(public.ll_field(row_data, 'Before')), to_jsonb(public.ll_field(row_data, 'After')), public.ll_field(row_data, 'Source'),
         public.ll_field(row_data, 'Note'), coalesce(public.ll_ts(public.ll_field(row_data, 'Timestamp')), now())
  from public.ll_staged(p_snapshot, 'Ability_Transactions') where exists (select 1 from public.students s where s.student_id = public.ll_norm_id(public.ll_field(row_data, 'StudentID')));
  insert into imp_orphans select 'Ability_Transactions', count(*) from public.ll_staged(p_snapshot, 'Ability_Transactions')
    where not exists (select 1 from public.students s where s.student_id = public.ll_norm_id(public.ll_field(row_data, 'StudentID')));

  insert into public.roster_transactions(student_id, student_name, action, homeroom, guild, reason, detail, created_at)
  select public.ll_norm_id(public.ll_field(row_data, 'StudentID')), public.ll_field(row_data, 'StudentName'), public.ll_field(row_data, 'Action'),
         public.ll_field(row_data, 'Homeroom'), public.ll_field(row_data, 'Guild'), public.ll_field(row_data, 'Reason'), public.ll_field(row_data, 'Detail'),
         coalesce(public.ll_ts(public.ll_field(row_data, 'Timestamp')), now())
  from public.ll_staged(p_snapshot, 'Roster_Transactions');

  insert into public.media_transactions(student_id, student_name, kind, action, object_key, public_url, bucket, note, created_at)
  select public.ll_norm_id(public.ll_field(row_data, 'StudentID')), public.ll_field(row_data, 'StudentName'), public.ll_field(row_data, 'Kind'),
         public.ll_field(row_data, 'Action'), public.ll_field(row_data, 'RepoPath', 'ObjectKey'), public.ll_field(row_data, 'PublicURL', 'Public URL'),
         public.ll_field(row_data, 'Branch'), public.ll_field(row_data, 'Note'), coalesce(public.ll_ts(public.ll_field(row_data, 'Timestamp')), now())
  from public.ll_staged(p_snapshot, 'Media_Transactions');

  -- ---- bosses ---------------------------------------------------------------
  insert into public.boss_instances(boss_instance_id, boss_key, boss_name, max_hp, current_hp, updated_at)
  select public.ll_field(row_data, 'BossInstanceId', 'BossInstanceID'), public.ll_field(row_data, 'BossKey'), public.ll_field(row_data, 'BossName'),
         greatest(1, public.ll_int(public.ll_field(row_data, 'MaxHP'), 2000)),
         greatest(0, least(greatest(1, public.ll_int(public.ll_field(row_data, 'MaxHP'), 2000)), public.ll_int(public.ll_field(row_data, 'CurrentHP'), 0))),
         coalesce(public.ll_ts(public.ll_field(row_data, 'UpdatedAt')), now())
  from public.ll_staged(p_snapshot, 'Boss_State') where public.ll_field(row_data, 'BossInstanceId', 'BossInstanceID') <> ''
  on conflict (boss_instance_id) do nothing;
  -- Boss_State rows are deleted when a battle ends but Boss_Log keeps history: keep that history.
  insert into public.boss_instances(boss_instance_id, boss_key, boss_name, max_hp, current_hp)
  select distinct on (iid) iid, public.ll_field(row_data, 'BossKey'), public.ll_boss_name_from_key(public.ll_field(row_data, 'BossKey')), 2000,
         greatest(0, least(2000, public.ll_int(public.ll_field(row_data, 'NewHP'), 0)))
  from (select public.ll_field(row_data, 'BossInstanceId', 'BossInstanceID') as iid, row_data, source_row from public.ll_staged(p_snapshot, 'Boss_Log')) l
  where iid <> '' order by iid, source_row desc
  on conflict (boss_instance_id) do nothing;
  insert into public.boss_events(request_id, boss_instance_id, boss_key, action_type, round, homeroom, guild, delta, new_hp, source, created_at)
  select nullif(public.ll_field(row_data, 'RequestId'), ''), public.ll_field(row_data, 'BossInstanceId', 'BossInstanceID'), public.ll_field(row_data, 'BossKey'),
         upper(coalesce(nullif(public.ll_field(row_data, 'ActionType'), ''), 'ATTACK')), nullif(public.ll_int(public.ll_field(row_data, 'Round'), 0), 0),
         public.ll_field(row_data, 'Homeroom'), public.ll_field(row_data, 'Guild'), public.ll_int(public.ll_field(row_data, 'Delta')),
         greatest(0, public.ll_int(public.ll_field(row_data, 'NewHP'))), public.ll_field(row_data, 'Source'), coalesce(public.ll_ts(public.ll_field(row_data, 'At')), now())
  from public.ll_staged(p_snapshot, 'Boss_Log') where public.ll_field(row_data, 'BossInstanceId', 'BossInstanceID') <> ''
  on conflict (request_id) do nothing;

  -- ---- battle control ---------------------------------------------------------
  update public.battle_controls c set
    status = case when upper(public.ll_field(r.row_data, 'Status')) in ('ACTIVE','PAUSED') then upper(public.ll_field(r.row_data, 'Status')) else 'INACTIVE' end,
    quest = public.ll_field(r.row_data, 'Quest'), round = greatest(1, public.ll_int(public.ll_field(r.row_data, 'Round'), 1)),
    turn = case when upper(public.ll_field(r.row_data, 'Turn')) = 'GUILD' then 'GUILD' else 'BOSS' end,
    pair_to = public.ll_field(r.row_data, 'PairTo'), leader_homeroom = public.ll_field(r.row_data, 'LeaderHomeroom'),
    active_battle_session_id = public.ll_field(r.row_data, 'ActiveBattleSessionId')
  from public.ll_staged(p_snapshot, 'Battle_Control') r where c.homeroom = public.ll_norm_text(public.ll_field(r.row_data, 'Homeroom'));
  perform public.ll_battle_sync_derived();

  -- ---- store settings (the PIN arrives only as a hash) --------------------------
  create temp table imp_store on commit drop as
    select public.ll_field(row_data, 'Key') as k, public.ll_field(row_data, 'Value') as v
    from (select * from public.ll_staged(p_snapshot, 'Store_Control') union all select * from public.ll_staged(p_snapshot, 'XP_Control')) s;
  update public.store_settings set
    store_locked = true,   -- a promoted copy always starts closed
    pin_hash = coalesce((select regexp_replace(v, '^sha256:', '') from imp_store where k = 'StorePIN' and v ~ '^sha256:[0-9a-f]{64}$' limit 1), ''),
    store_pin = '',
    xp_per_point = greatest(1, coalesce((select public.ll_int(v, 5) from imp_store where k = 'XPPerPoint'), 5)),
    skill_token_cost = greatest(1, coalesce((select public.ll_int(v, 1) from imp_store where k = 'SkillTokenCost'), 1)),
    max_points_per_open = greatest(1, coalesce((select public.ll_int(v, 8) from imp_store where k = 'MaxPointsPerOpen'), 8)),
    window_label = coalesce((select v from imp_store where k = 'WindowLabel'), ''),
    open_nonce = replace(gen_random_uuid()::text, '-', ''), updated_at = now() where id;
  if exists (select 1 from imp_store where k = 'StorePIN' and v !~ '^sha256:[0-9a-f]{64}$') then
    raise exception 'Snapshot contains a plaintext StorePIN. Re-run the staging script, which redacts it.';
  end if;

  -- ---- guild actions (Firestore) ---------------------------------------------------
  insert into public.guild_actions(session_id, round, homeroom, guild, action, updated_at)
  select d.row_data->>'sessionId', (d.row_data->>'round')::int, d.row_data->>'homeroom', d.row_data->>'guild', upper(d.row_data->>'action'),
         coalesce(public.ll_ts(d.row_data->>'updatedAt'), now())
  from public.legacy_firestore_rows d
  where d.snapshot_id = p_snapshot and d.collection_name = 'guildActions' and coalesce(d.row_data->>'sessionId', '') <> ''
    and d.row_data->>'round' ~ '^[0-9]+$' and (d.row_data->>'round')::int >= 1 and upper(coalesce(d.row_data->>'action', '')) in ('WAITING','ATTACK','HEAL','STRIKE')
    and coalesce(d.row_data->>'homeroom', '') <> '' and coalesce(d.row_data->>'guild', '') <> ''
  on conflict (session_id, round, homeroom, guild) do update set action = excluded.action, updated_at = excluded.updated_at;
  insert into public.guild_action_events(request_id, session_id, round, homeroom, guild, action, amount, targets, created_at)
  select coalesce(nullif(h.e->>'requestId', ''), 'legacy:' || d.document_id || ':' || (h.ord - 1)), d.row_data->>'sessionId',
         coalesce(nullif(h.e->>'round', '')::int, (d.row_data->>'round')::int), d.row_data->>'homeroom', d.row_data->>'guild',
         upper(h.e->>'action'), greatest(0, public.ll_int(h.e->>'amount')),
         case when jsonb_typeof(h.e->'targets') = 'array' then h.e->'targets' else '[]'::jsonb end,
         coalesce(to_timestamp(nullif(h.e->>'at', '')::double precision / 1000.0), now())
  from public.legacy_firestore_rows d cross join lateral jsonb_array_elements(case when jsonb_typeof(d.row_data->'history') = 'array' then d.row_data->'history' else '[]'::jsonb end) with ordinality h(e, ord)
  where d.snapshot_id = p_snapshot and d.collection_name = 'guildActions' and upper(coalesce(h.e->>'action', '')) in ('ATTACK','HEAL','STRIKE')
    and coalesce(d.row_data->>'sessionId', '') <> '' and (d.row_data->>'round') ~ '^[0-9]+$'
  on conflict (session_id, request_id) do nothing;

  -- ---- Final Examiner ----------------------------------------------------------------
  insert into public.final_examiner_config(class_key, label, homerooms)
  select public.ll_field(row_data, 'ClassKey'), public.ll_field(row_data, 'Label'), public.ll_split_list(public.ll_field(row_data, 'Homerooms'))
  from public.ll_staged(p_snapshot, 'FinalExaminer_Config') where public.ll_field(row_data, 'ClassKey') <> ''
  on conflict (class_key) do nothing;
  insert into public.final_examiner_classes(raid_id, class_key, label, homerooms, starting_hp, current_hp)
  select public.ll_field(row_data, 'RaidId'), public.ll_field(row_data, 'ClassKey'), public.ll_field(row_data, 'Label'),
         public.ll_split_list(public.ll_field(row_data, 'Homerooms')), greatest(0, public.ll_int(public.ll_field(row_data, 'StartingHP'))),
         greatest(0, public.ll_int(public.ll_field(row_data, 'CurrentHP')))
  from public.ll_staged(p_snapshot, 'FinalExaminer_Class_State') where public.ll_field(row_data, 'RaidId') <> '' on conflict do nothing;
  insert into public.final_examiner_bosses(raid_id, boss_key, boss_name, max_hp, current_hp, locked, defeated)
  select public.ll_field(row_data, 'RaidId'), public.ll_field(row_data, 'BossKey'), public.ll_field(row_data, 'BossName'),
         greatest(1, public.ll_int(public.ll_field(row_data, 'MaxHP'), 1)),
         greatest(0, least(greatest(1, public.ll_int(public.ll_field(row_data, 'MaxHP'), 1)), public.ll_int(public.ll_field(row_data, 'CurrentHP')))),
         upper(public.ll_field(row_data, 'Locked')) in ('TRUE','1','YES'), upper(public.ll_field(row_data, 'Defeated')) in ('TRUE','1','YES')
  from public.ll_staged(p_snapshot, 'FinalExaminer_Boss_State') where public.ll_field(row_data, 'RaidId') <> '' on conflict do nothing;
  insert into public.final_examiner_events(request_id, raid_id, class_key, action, target_boss_key, requested_amount, applied_amount,
      overkill_lost, class_hp_after, boss_hp_after, note, created_at)
  select nullif(public.ll_field(row_data, 'RequestId'), ''), public.ll_field(row_data, 'RaidId'), public.ll_field(row_data, 'ClassKey'),
         upper(public.ll_field(row_data, 'Action')), upper(public.ll_field(row_data, 'TargetBossKey')), public.ll_int(public.ll_field(row_data, 'RequestedAmount')),
         public.ll_int(public.ll_field(row_data, 'AppliedAmount')), public.ll_int(public.ll_field(row_data, 'OverkillLost')),
         public.ll_int(public.ll_field(row_data, 'ClassHPAfter')), nullif(public.ll_field(row_data, 'BossHPAfter'), '')::int,
         public.ll_field(row_data, 'Note'), coalesce(public.ll_ts(public.ll_field(row_data, 'Timestamp')), now())
  from public.ll_staged(p_snapshot, 'FinalExaminer_Log') where public.ll_field(row_data, 'RaidId') <> ''
  on conflict (request_id) do nothing;

  v_counts := v_counts || (select coalesce(jsonb_object_agg(sheet, cnt), '{}') from imp_orphans where cnt > 0);
  update public.legacy_import_batches set status = 'promoted', promoted_at = now() where snapshot_id = p_snapshot;
  return jsonb_build_object('ok', true, 'snapshotId', p_snapshot, 'promoted', true, 'counts', v_counts, 'warnings', v_warn,
    'orphanRowsSkipped', (select coalesce(jsonb_object_agg(sheet, cnt), '{}') from imp_orphans where cnt > 0));
end $$;

create or replace function public.ll_wipe_live_data() returns void
language plpgsql security definer set search_path = ''
as $$
begin
  delete from public.guild_action_events where true; delete from public.guild_actions where true; delete from public.battle_sessions where true;
  delete from public.boss_events where true; delete from public.boss_instances where true;
  delete from public.final_examiner_events where true; delete from public.final_examiner_bosses where true; delete from public.final_examiner_classes where true;
  delete from public.final_examiner_config where true;
  delete from public.hp_transactions where true; delete from public.xp_transactions where true; delete from public.skill_transactions where true;
  delete from public.inventory_transactions where true; delete from public.ability_transactions where true; delete from public.roster_transactions where true;
  delete from public.media_transactions where true; delete from public.archived_roster where true; delete from public.player_state where true;
  update public.students set moved_to_student_id = null where true; delete from public.students where true;
  delete from public.mutation_receipts where true;
end $$;

revoke all on function public.api_admin_start_new_school_year(jsonb) from public, anon, authenticated;
grant execute on function public.api_admin_start_new_school_year(jsonb) to service_role;
revoke all on function public.api_import_promote(uuid, boolean) from public, anon, authenticated;
grant execute on function public.api_import_promote(uuid, boolean) to service_role;
revoke all on function public.ll_wipe_live_data() from public, anon, authenticated;
grant execute on function public.ll_wipe_live_data() to service_role;
