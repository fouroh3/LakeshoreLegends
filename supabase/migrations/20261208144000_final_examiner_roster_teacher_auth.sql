-- Final Examiner raid, roster export rows, and teacher-session helpers.

-- ---------------------------------------------------------------------------
-- Final Examiner
-- ---------------------------------------------------------------------------
create or replace function public.ll_final_examiner_state(p_raid text) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_raid text := coalesce(nullif(public.ll_norm_text(p_raid), ''), 'final_examiner_2026');
  v_classes jsonb; v_bosses jsonb; v_events jsonb; v_latest jsonb; v_phase text; v_final public.final_examiner_bosses%rowtype;
  v_minions integer; v_defeated integer;
begin
  select coalesce(jsonb_agg(jsonb_build_object('classKey', class_key, 'label', label, 'startingHP', starting_hp,
    'currentHP', current_hp, 'updatedAt', updated_at) order by class_key), '[]') into v_classes
    from public.final_examiner_classes where raid_id = v_raid;
  select coalesce(jsonb_agg(jsonb_build_object('bossKey', boss_key, 'bossName', boss_name, 'maxHP', max_hp, 'currentHP', current_hp,
    'locked', locked, 'defeated', defeated, 'updatedAt', updated_at) order by created_order), '[]') into v_bosses
    from (select b.*, case boss_key when 'KEEPER_SHADOWS' then 1 when 'CRYPT_WARDEN' then 2 when 'THE_ALCHEMIST' then 3
          when 'PLAGUEBEARER' then 4 when 'PRISM_SENTINEL' then 5 else 6 end as created_order
          from public.final_examiner_bosses b where raid_id = v_raid) b;
  select coalesce(jsonb_agg(e order by (e->>'seq')::bigint desc), '[]') into v_events from (
    select jsonb_build_object('seq', ev.id, 'timestamp', ev.created_at, 'classKey', ev.class_key,
      'classLabel', coalesce((select label from public.final_examiner_classes c where c.raid_id = ev.raid_id and c.class_key = ev.class_key), ''),
      'action', ev.action, 'targetBossKey', ev.target_boss_key,
      'targetBossName', coalesce((select boss_name from public.final_examiner_bosses b where b.raid_id = ev.raid_id and b.boss_key = ev.target_boss_key), ''),
      'requestedAmount', ev.requested_amount, 'appliedAmount', ev.applied_amount, 'overkillLost', ev.overkill_lost,
      'classHPAfter', ev.class_hp_after, 'bossHPAfter', coalesce(ev.boss_hp_after, 0)) as e
    from public.final_examiner_events ev where ev.raid_id = v_raid order by ev.id desc limit 80) x;
  v_latest := case when jsonb_array_length(v_events) > 0 then v_events->0 else null end;

  select count(*) filter (where boss_key <> 'FINAL_EXAMINER'), count(*) filter (where boss_key <> 'FINAL_EXAMINER' and (defeated or current_hp <= 0))
    into v_minions, v_defeated from public.final_examiner_bosses where raid_id = v_raid;
  select * into v_final from public.final_examiner_bosses where raid_id = v_raid and boss_key = 'FINAL_EXAMINER';
  v_phase := case when found and v_final.defeated then 'VICTORY' when v_minions > 0 and v_defeated = v_minions then 'FINAL_EXAMINER' else 'MINIONS' end;

  return jsonb_build_object('ok', true, 'raidId', v_raid, 'active', jsonb_array_length(v_classes) > 0 and jsonb_array_length(v_bosses) > 0,
    'phase', v_phase, 'classes', v_classes, 'bosses', v_bosses, 'events', v_events, 'latestEvent', v_latest, 'updatedAt', now());
end $$;

create or replace function public.api_final_examiner_state(p_raid text default '') returns jsonb
language sql stable security definer set search_path = ''
as $$ select public.ll_final_examiner_state(p_raid) $$;

-- Has this raid been started already? Used to require a teacher for restarts.
create or replace function public.api_final_examiner_exists(p_raid text default '') returns boolean
language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.final_examiner_classes
  where raid_id = coalesce(nullif(public.ll_norm_text(p_raid), ''), 'final_examiner_2026')) $$;

create or replace function public.api_final_examiner_start(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_raid text := coalesce(nullif(public.ll_norm_text(p->>'raidId'), ''), 'final_examiner_2026');
  v_request text := public.ll_norm_text(coalesce(p->>'requestId', ''));
  u record; v_total integer; b record;
begin
  perform pg_advisory_xact_lock(7003);
  if v_request <> '' then
    insert into public.mutation_receipts(operation, request_id, request_fingerprint) values ('fe_start', v_request, v_raid)
      on conflict (operation, request_id) do nothing;
    if not found then return jsonb_build_object('ok', true, 'started', true, 'deduped', true, 'raid', public.ll_final_examiner_state(v_raid)); end if;
  end if;
  if not exists (select 1 from public.final_examiner_config) then
    raise exception 'FinalExaminer_Config has no class rows. Add the three Final Examiner units first.';
  end if;
  delete from public.final_examiner_classes where raid_id = v_raid;
  delete from public.final_examiner_bosses where raid_id = v_raid;
  for u in select * from public.final_examiner_config order by class_key loop
    select coalesce(sum(ps.current_hp), 0) into v_total from public.students s join public.player_state ps on ps.student_id = s.student_id
      where s.roster_status = 'ACTIVE' and s.homeroom = any (u.homerooms);
    insert into public.final_examiner_classes(raid_id, class_key, label, homerooms, starting_hp, current_hp)
      values (v_raid, u.class_key, u.label, u.homerooms, v_total, v_total);
  end loop;
  for b in select * from (values ('KEEPER_SHADOWS','The Keeper of Shadows',1572,false), ('CRYPT_WARDEN','The Crypt Warden',2478,false),
      ('THE_ALCHEMIST','The Alchemist of Doom',3567,false), ('PLAGUEBEARER','The Plaguebearer',4002,false),
      ('PRISM_SENTINEL','The Prism Sentinel',5230,false), ('FINAL_EXAMINER','The Final Examiner',35422,true)) as t(k, n, hp, locked) loop
    insert into public.final_examiner_bosses(raid_id, boss_key, boss_name, max_hp, current_hp, locked, defeated)
      values (v_raid, b.k, b.n, b.hp, b.hp, b.locked, false);
  end loop;
  return jsonb_build_object('ok', true, 'started', true, 'raid', public.ll_final_examiner_state(v_raid));
end $$;

create or replace function public.api_final_examiner_action(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_raid text := coalesce(nullif(public.ll_norm_text(p->>'raidId'), ''), 'final_examiner_2026');
  v_class text := public.ll_norm_text(coalesce(p->>'classKey', ''));
  v_action text := upper(public.ll_norm_text(coalesce(p->>'actionType', '')));
  v_target text := upper(public.ll_norm_text(coalesce(p->>'targetBossKey', '')));
  v_amount integer := greatest(0, round(public.ll_num(p->>'amount', 0))::integer);
  v_note text := public.ll_norm_text(coalesce(p->>'note', ''));
  v_request text := public.ll_norm_text(coalesce(p->>'requestId', ''));
  c public.final_examiner_classes%rowtype; bs public.final_examiner_bosses%rowtype;
  v_before integer; v_class_after integer; v_boss_after integer; v_applied integer; v_overkill integer := 0;
  v_fp text; v_receipt public.mutation_receipts%rowtype; v_result jsonb;
begin
  if v_class = '' then raise exception 'Missing classKey.'; end if;
  if v_action not in ('HEAL','STRIKE','DAMAGE') then raise exception 'Action must be HEAL, STRIKE, or DAMAGE.'; end if;
  if v_amount = 0 then raise exception 'Amount must be greater than zero.'; end if;
  if v_action = 'STRIKE' and v_target = '' then raise exception 'Choose one target boss.'; end if;

  if v_request <> '' then
    v_fp := md5(concat_ws('|', v_raid, v_class, v_action, v_target, v_amount));
    insert into public.mutation_receipts(operation, request_id, request_fingerprint) values ('fe_action', v_request, v_fp)
      on conflict (operation, request_id) do nothing;
    if not found then
      select * into v_receipt from public.mutation_receipts where operation = 'fe_action' and request_id = v_request;
      if v_receipt.request_fingerprint <> v_fp then raise exception 'Request ID was already used for a different action.'; end if;
      return jsonb_build_object('ok', true, 'deduped', true, 'raid', public.ll_final_examiner_state(v_raid));
    end if;
  end if;

  -- Serialize all raid writers so minion-defeat/unlock checks are race free.
  perform pg_advisory_xact_lock(7003);
  select * into c from public.final_examiner_classes where raid_id = v_raid and class_key = v_class for update;
  if not found then raise exception 'Raid class not found. Start the raid first.'; end if;
  v_before := c.current_hp; v_class_after := v_before; v_boss_after := null;

  if v_action = 'HEAL' then
    v_class_after := v_before + v_amount; v_applied := v_amount;
    update public.final_examiner_classes set current_hp = v_class_after, updated_at = now() where raid_id = v_raid and class_key = v_class;
  elsif v_action = 'DAMAGE' then
    v_applied := least(v_amount, v_before); v_overkill := greatest(0, v_amount - v_applied); v_class_after := greatest(0, v_before - v_applied);
    update public.final_examiner_classes set current_hp = v_class_after, updated_at = now() where raid_id = v_raid and class_key = v_class;
  else
    select * into bs from public.final_examiner_bosses where raid_id = v_raid and boss_key = v_target for update;
    if not found then raise exception 'Target boss not found.'; end if;
    if bs.locked then raise exception 'That boss is still locked.'; end if;
    if bs.defeated or bs.current_hp <= 0 then raise exception 'That boss has already been defeated.'; end if;
    v_applied := least(v_amount, bs.current_hp); v_overkill := greatest(0, v_amount - v_applied);
    v_boss_after := greatest(0, bs.current_hp - v_applied);
    update public.final_examiner_bosses set current_hp = v_boss_after, locked = false, defeated = (v_boss_after <= 0), updated_at = now()
      where raid_id = v_raid and boss_key = v_target;
    if not exists (select 1 from public.final_examiner_bosses where raid_id = v_raid and boss_key <> 'FINAL_EXAMINER' and not (defeated or current_hp <= 0))
       and exists (select 1 from public.final_examiner_bosses where raid_id = v_raid and boss_key <> 'FINAL_EXAMINER') then
      update public.final_examiner_bosses set locked = false, updated_at = now() where raid_id = v_raid and boss_key = 'FINAL_EXAMINER';
    end if;
  end if;

  insert into public.final_examiner_events(request_id, raid_id, class_key, action, target_boss_key, requested_amount, applied_amount,
      overkill_lost, class_hp_after, boss_hp_after, note)
    values (nullif(v_request, ''), v_raid, v_class, v_action, v_target, v_amount, v_applied, v_overkill, v_class_after, v_boss_after, v_note);
  v_result := jsonb_build_object('ok', true, 'appliedAmount', v_applied, 'overkillLost', v_overkill, 'classHPAfter', v_class_after,
    'bossHPAfter', coalesce(to_jsonb(v_boss_after), '""'::jsonb), 'raid', public.ll_final_examiner_state(v_raid));
  return v_result;
end $$;

-- ---------------------------------------------------------------------------
-- Roster export (the roster CSV the app reads in place of the Master sheet)
-- ---------------------------------------------------------------------------
create or replace function public.api_roster_rows() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'StudentID', s.student_id, 'Name', public.ll_roster_name(s.first_name, s.last_name), 'Homeroom', s.homeroom, 'Guild', s.guild,
    'Strength', public.ll_num(ps.base_attributes->>'STR'), 'Dexterity', public.ll_num(ps.base_attributes->>'DEX'),
    'Constitution', public.ll_num(ps.base_attributes->>'CON'), 'Intelligence', public.ll_num(ps.base_attributes->>'INT'),
    'Wisdom', public.ll_num(ps.base_attributes->>'WIS'), 'Charisma', public.ll_num(ps.base_attributes->>'CHA'),
    'STR_Bonus', public.ll_num(ps.bonus_attributes->>'STR'), 'DEX_Bonus', public.ll_num(ps.bonus_attributes->>'DEX'),
    'CON_Bonus', public.ll_num(ps.bonus_attributes->>'CON'), 'INT_Bonus', public.ll_num(ps.bonus_attributes->>'INT'),
    'WIS_Bonus', public.ll_num(ps.bonus_attributes->>'WIS'), 'CHA_Bonus', public.ll_num(ps.bonus_attributes->>'CHA'),
    'Skills', array_to_string(coalesce(ps.roster_skills, '{}'), ', '),
    'Inventory', coalesce((select string_agg(x, ', ') from jsonb_array_elements_text(ps.inventory) x), ''),
    'PortraitURL', s.portrait_url, 'CompanionURL', coalesce(ps.companion_url, ''), 'CompanionStatus', coalesce(nullif(ps.companion_status, ''), 'Active')
  ) order by coalesce((regexp_match(s.student_id, '^8-(\d+)-'))[1]::int, 999), s.student_id), '[]'::jsonb)
  from public.students s left join public.player_state ps on ps.student_id = s.student_id where s.roster_status = 'ACTIVE'
$$;

-- ---------------------------------------------------------------------------
-- Teacher sessions (passcode itself is checked in the Edge Function against a secret)
-- ---------------------------------------------------------------------------
create or replace function public.api_teacher_login_blocked(p_client text) returns boolean
language sql security definer set search_path = ''
as $$
  select (select count(*) from public.teacher_login_failures where client_key = p_client and failed_at > now() - interval '15 minutes') >= 8
$$;

create or replace function public.api_teacher_login_failed(p_client text) returns void
language plpgsql security definer set search_path = ''
as $$
begin
  insert into public.teacher_login_failures(client_key) values (p_client);
  delete from public.teacher_login_failures where failed_at < now() - interval '1 day';
end $$;

create or replace function public.api_teacher_session_create(p_hash text, p_ttl_seconds integer) returns void
language plpgsql security definer set search_path = ''
as $$
begin
  delete from public.teacher_sessions where expires_at < now() or revoked_at is not null;
  insert into public.teacher_sessions(token_hash, expires_at) values (p_hash, now() + make_interval(secs => p_ttl_seconds));
end $$;

create or replace function public.api_teacher_session_valid(p_hash text) returns boolean
language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.teacher_sessions where token_hash = p_hash and revoked_at is null and expires_at > now()) $$;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
