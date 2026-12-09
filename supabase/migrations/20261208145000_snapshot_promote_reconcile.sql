-- Reviewed snapshot import: promote staged legacy rows into the normalized tables and
-- reconcile the result against the staged snapshot.
--
-- Safety model:
--   * Staging (legacy_* tables) is loaded by scripts/stage-sheets-snapshot.mjs.
--   * Promotion is OFF by default. It needs (a) a batch a human marked 'reviewed' and
--     (b) app_settings.import_promotion_enabled = true, which is only ever set deliberately
--     on a STAGING project. It runs in one transaction: it fully succeeds or changes nothing.
--   * Nothing here reads or writes Google Sheets, Apps Script, Firebase or R2.

create or replace function public.ll_ts(v text) returns timestamptz
language plpgsql immutable set search_path = ''
as $$
begin
  if btrim(coalesce(v, '')) = '' then return null; end if;
  return v::timestamptz;
exception when others then return null;
end $$;

create or replace function public.ll_int(v text, d integer default 0) returns integer
language sql immutable set search_path = ''
as $$ select round(public.ll_num(v, d))::integer $$;

create or replace function public.ll_split_list(v text) returns text[]
language sql immutable set search_path = ''
as $$
  select coalesce(array_agg(btrim(x)) filter (where btrim(x) <> ''), '{}')
  from unnest(regexp_split_to_array(coalesce(v, ''), '[;,|\n\r]+')) x
$$;

create or replace function public.ll_try_json(v text) returns jsonb
language plpgsql immutable set search_path = ''
as $$
begin
  if btrim(coalesce(v, '')) = '' then return '{}'::jsonb; end if;
  return v::jsonb;
exception when others then return '{}'::jsonb;
end $$;

-- Rows of one staged sheet.
create or replace function public.ll_staged(p_snapshot uuid, p_sheet text)
returns table(source_row integer, row_data jsonb)
language sql stable security definer set search_path = ''
as $$ select r.source_row, r.row_data from public.legacy_sheet_rows r where r.snapshot_id = p_snapshot and r.sheet_name = p_sheet $$;

-- ---------------------------------------------------------------------------
-- Batch review (a human step: reads the reconcile preview, then marks reviewed)
-- ---------------------------------------------------------------------------
create or replace function public.api_import_mark_reviewed(p_snapshot uuid, p_reviewer text) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare b public.legacy_import_batches%rowtype;
begin
  if coalesce(btrim(p_reviewer), '') = '' then raise exception 'A reviewer name is required.'; end if;
  select * into b from public.legacy_import_batches where snapshot_id = p_snapshot for update;
  if not found then raise exception 'Snapshot not found.'; end if;
  if b.status not in ('validated','reviewed') then raise exception 'Only a validated snapshot can be marked reviewed (status is %).', b.status; end if;
  update public.legacy_import_batches set status = 'reviewed', reviewed_at = now(), reviewed_by = btrim(p_reviewer) where snapshot_id = p_snapshot;
  return jsonb_build_object('ok', true, 'snapshotId', p_snapshot, 'status', 'reviewed');
end $$;

-- ---------------------------------------------------------------------------
-- Promote
-- ---------------------------------------------------------------------------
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

-- Remove all live data (used only by promote with p_replace on a staging project).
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

-- ---------------------------------------------------------------------------
-- Reconcile: staged snapshot (expected) vs live tables (actual). Read-only.
-- ---------------------------------------------------------------------------
create or replace function public.api_import_reconcile(p_snapshot uuid) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if not exists (select 1 from public.legacy_import_batches where snapshot_id = p_snapshot) then raise exception 'Snapshot not found.'; end if;
  return (
  with
  cls as (select public.ll_student_id_for_slot(r.sheet_name, r.source_row - 1) as sid, r.row_data from public.legacy_sheet_rows r
          where r.snapshot_id = p_snapshot and r.sheet_name ~ '^8-[0-9]+$' and public.ll_field(r.row_data, 'Name', 'StudentName', 'Student Name') <> ''),
  psr as (select public.ll_norm_id(public.ll_field(row_data, 'StudentID', 'ID')) as sid, upper(coalesce(nullif(public.ll_field(row_data, 'RosterStatus'), ''), 'ACTIVE')) as st, row_data
          from public.ll_staged(p_snapshot, 'Player_State') where public.ll_field(row_data, 'StudentID', 'ID') <> ''),
  exp_active as (select c.sid from cls c left join psr p on p.sid = c.sid where coalesce(p.st, 'ACTIVE') = 'ACTIVE'),
  hp as (select public.ll_norm_id(public.ll_field(row_data, 'StudentID', 'ID')) as sid, row_data from public.ll_staged(p_snapshot, 'HP_State')),
  xp as (select public.ll_norm_id(public.ll_field(row_data, 'StudentID', 'ID')) as sid, row_data from public.ll_staged(p_snapshot, 'XP_State')),
  tok as (select public.ll_norm_id(public.ll_field(row_data, 'StudentID', 'ID')) as sid, row_data from public.ll_staged(p_snapshot, 'Skill_State')),
  known as (select sid from exp_active union select sid from psr where st in ('ARCHIVED','ACTIVE')),
  checks(name, expected, actual) as (
    values
    ('active_students', (select count(*) from exp_active)::numeric, (select count(*) from public.students where roster_status = 'ACTIVE')::numeric),
    ('active_student_ids_missing_from_target', 0::numeric, (select count(*) from exp_active e where not exists (select 1 from public.students s where s.student_id = e.sid and s.roster_status = 'ACTIVE'))::numeric),
    ('reserved_student_ids', (select count(distinct sid) from (select sid from cls union select sid from psr) u)::numeric, (select count(*) from public.students)::numeric),
    ('archived_students', (select count(*) from psr where st = 'ARCHIVED')::numeric, (select count(*) from public.students where roster_status = 'ARCHIVED')::numeric),
    ('hp_total_base', (select coalesce(sum(greatest(1, least(20, public.ll_int(public.ll_field(row_data, 'BaseHP'), 20)))), 0) from hp where sid in (select sid from exp_active))::numeric,
       (select coalesce(sum(ps.base_hp), 0) from public.player_state ps join public.students s on s.student_id = ps.student_id where s.roster_status = 'ACTIVE' and ps.student_id in (select sid from hp))::numeric),
    ('hp_total_current', (select coalesce(sum(greatest(0, least(greatest(1, least(20, public.ll_int(public.ll_field(row_data, 'BaseHP'), 20))), public.ll_int(coalesce(nullif(public.ll_field(row_data, 'CurrentHP'), ''), public.ll_field(row_data, 'BaseHP')), 20)))), 0) from hp where sid in (select sid from exp_active))::numeric,
       (select coalesce(sum(ps.current_hp), 0) from public.player_state ps join public.students s on s.student_id = ps.student_id where s.roster_status = 'ACTIVE' and ps.student_id in (select sid from hp))::numeric),
    ('xp_total', (select coalesce(sum(greatest(0, public.ll_int(public.ll_field(row_data, 'Balance')))), 0) from xp where sid in (select sid from known))::numeric,
       (select coalesce(sum(xp_balance), 0) from public.player_state where student_id in (select sid from xp))::numeric),
    ('skill_tokens_total', (select coalesce(sum(greatest(0, public.ll_int(public.ll_field(row_data, 'SkillTokens')))), 0) from tok where sid in (select sid from known))::numeric,
       (select coalesce(sum(skill_tokens), 0) from public.player_state where student_id in (select sid from tok))::numeric),
    ('purchased_skills', (select count(distinct (public.ll_norm_id(public.ll_field(row_data, 'StudentID')), public.ll_skill_id(public.ll_field(row_data, 'SkillName', 'Skill Name'))))
         from public.ll_staged(p_snapshot, 'Purchased_Skills') where public.ll_norm_id(public.ll_field(row_data, 'StudentID')) in (select sid from known))::numeric,
       (select coalesce(sum(cardinality(purchased_skills)), 0) from public.player_state)::numeric),
    ('inventory_items', (select coalesce(sum(cardinality(public.ll_split_list(public.ll_field(row_data, 'Inventory')))), 0) from psr where sid in (select sid from known))::numeric,
       (select coalesce(sum(jsonb_array_length(inventory)), 0) from public.player_state)::numeric),
    ('bonus_attribute_total', (select coalesce(sum(public.ll_int(public.ll_field(row_data, 'STR_Bonus')) + public.ll_int(public.ll_field(row_data, 'DEX_Bonus')) + public.ll_int(public.ll_field(row_data, 'CON_Bonus'))
         + public.ll_int(public.ll_field(row_data, 'INT_Bonus')) + public.ll_int(public.ll_field(row_data, 'WIS_Bonus')) + public.ll_int(public.ll_field(row_data, 'CHA_Bonus'))), 0) from psr where sid in (select sid from known))::numeric,
       (select coalesce(sum((select sum(value::numeric) from jsonb_each_text(bonus_attributes))), 0) from public.player_state)::numeric),
    ('base_attribute_total', (select coalesce(sum(public.ll_int(public.ll_field(c.row_data, 'Strength', 'STR')) + public.ll_int(public.ll_field(c.row_data, 'Dexterity', 'DEX')) + public.ll_int(public.ll_field(c.row_data, 'Constitution', 'CON'))
         + public.ll_int(public.ll_field(c.row_data, 'Intelligence', 'INT')) + public.ll_int(public.ll_field(c.row_data, 'Wisdom', 'WIS')) + public.ll_int(public.ll_field(c.row_data, 'Charisma', 'CHA'))), 0) from cls c where c.sid in (select sid from exp_active))::numeric,
       (select coalesce(sum((select sum(value::numeric) from jsonb_each_text(ps.base_attributes))), 0) from public.player_state ps join public.students s on s.student_id = ps.student_id where s.roster_status = 'ACTIVE')::numeric),
    ('boss_state_rows', (select count(distinct public.ll_field(row_data, 'BossInstanceId', 'BossInstanceID')) from public.ll_staged(p_snapshot, 'Boss_State') where public.ll_field(row_data, 'BossInstanceId', 'BossInstanceID') <> '')::numeric,
       (select count(*) from public.boss_instances where boss_instance_id in (select public.ll_field(row_data, 'BossInstanceId', 'BossInstanceID') from public.ll_staged(p_snapshot, 'Boss_State')))::numeric),
    ('boss_hp_total', (select coalesce(sum(greatest(0, public.ll_int(public.ll_field(row_data, 'CurrentHP')))), 0) from public.ll_staged(p_snapshot, 'Boss_State') where public.ll_field(row_data, 'BossInstanceId', 'BossInstanceID') <> '')::numeric,
       (select coalesce(sum(current_hp), 0) from public.boss_instances where boss_instance_id in (select public.ll_field(row_data, 'BossInstanceId', 'BossInstanceID') from public.ll_staged(p_snapshot, 'Boss_State')))::numeric),
    ('battle_control_active_rows', (select count(*) from public.ll_staged(p_snapshot, 'Battle_Control') where upper(public.ll_field(row_data, 'Status')) in ('ACTIVE','PAUSED'))::numeric,
       (select count(*) from public.battle_controls where status <> 'INACTIVE')::numeric),
    ('hp_log_rows', (select count(*) from public.ll_staged(p_snapshot, 'HP_Log') where public.ll_norm_id(public.ll_field(row_data, 'StudentID')) in (select student_id from public.students))::numeric, (select count(*) from public.hp_transactions)::numeric),
    ('xp_transaction_rows', (select count(*) from public.ll_staged(p_snapshot, 'XP_Transactions') where public.ll_norm_id(public.ll_field(row_data, 'StudentID')) in (select student_id from public.students))::numeric, (select count(*) from public.xp_transactions)::numeric),
    ('skill_transaction_rows', (select count(*) from public.ll_staged(p_snapshot, 'Skill_Transactions') where public.ll_norm_id(public.ll_field(row_data, 'StudentID')) in (select student_id from public.students))::numeric, (select count(*) from public.skill_transactions)::numeric),
    ('inventory_transaction_rows', (select count(*) from public.ll_staged(p_snapshot, 'Inventory_Transactions') where public.ll_norm_id(public.ll_field(row_data, 'StudentID')) in (select student_id from public.students))::numeric, (select count(*) from public.inventory_transactions)::numeric),
    ('ability_transaction_rows', (select count(*) from public.ll_staged(p_snapshot, 'Ability_Transactions') where public.ll_norm_id(public.ll_field(row_data, 'StudentID')) in (select student_id from public.students))::numeric, (select count(*) from public.ability_transactions)::numeric),
    ('roster_transaction_rows', (select count(*) from public.ll_staged(p_snapshot, 'Roster_Transactions'))::numeric, (select count(*) from public.roster_transactions)::numeric),
    ('guild_actions', (select count(*) from public.legacy_firestore_rows d where d.snapshot_id = p_snapshot and d.collection_name = 'guildActions')::numeric, (select count(*) from public.guild_actions)::numeric),
    ('guild_action_events', (select coalesce(sum(jsonb_array_length(case when jsonb_typeof(d.row_data->'history') = 'array' then d.row_data->'history' else '[]'::jsonb end)), 0)
         from public.legacy_firestore_rows d where d.snapshot_id = p_snapshot and d.collection_name = 'guildActions')::numeric, (select count(*) from public.guild_action_events)::numeric),
    ('final_examiner_log_rows', (select count(*) from public.ll_staged(p_snapshot, 'FinalExaminer_Log'))::numeric, (select count(*) from public.final_examiner_events)::numeric)
  )
  select jsonb_build_object('ok', coalesce(bool_and(expected = actual), true), 'snapshotId', p_snapshot,
    'checks', jsonb_agg(jsonb_build_object('name', name, 'expected', expected, 'actual', actual, 'ok', expected = actual) order by name),
    'generatedAt', now()) from checks);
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
