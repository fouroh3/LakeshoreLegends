-- Snapshot promote / reconcile behaviour on a small SYNTHETIC snapshot (no real student data).
\set ON_ERROR_STOP on
create or replace function pg_temp.expect_error(q text, frag text) returns void language plpgsql as $$
begin
  begin execute q; exception when others then
    if position(lower(frag) in lower(sqlerrm)) = 0 then raise exception 'wrong error for %: got "%" expected "%"', q, sqlerrm, frag; end if;
    return;
  end;
  raise exception 'expected error containing "%" but statement succeeded: %', frag, q;
end $$;

-- start from an empty live state
select public.ll_wipe_live_data();

insert into public.legacy_import_batches(snapshot_id, source_label, status) values ('00000000-0000-0000-0000-0000000000a1', 'synthetic', 'validated');
insert into public.legacy_sheet_rows(snapshot_id, sheet_name, source_row, row_data)
select '00000000-0000-0000-0000-0000000000a1', v.s, v.r, v.d::jsonb from (values
 ('8-1', 2, '{"Name":"Ada Lovelace","Guild":"Blades","Strength":"10","Dexterity":"11","Constitution":"12","Intelligence":"13","Wisdom":"9","Charisma":"8","Skills":""}'),
 ('8-1', 3, '{"Name":"Bo Chen","Guild":"Blades","Strength":"8","Dexterity":"8","Constitution":"8","Intelligence":"8","Wisdom":"8","Charisma":"8"}'),
 ('Player_State', 2, '{"StudentID":"8-1-001","RosterStatus":"ACTIVE","STR_Bonus":"1","Inventory":"card-a;card-b"}'),
 ('Player_State', 3, '{"StudentID":"8-1-002","RosterStatus":"ACTIVE"}'),
 ('HP_State', 2, '{"StudentID":"8-1-001","BaseHP":"20","CurrentHP":"15"}'),
 ('HP_State', 3, '{"StudentID":"8-1-002","BaseHP":"20","CurrentHP":"20"}'),
 ('XP_State', 2, '{"StudentID":"8-1-001","Balance":"40"}'),
 ('Skill_State', 2, '{"StudentID":"8-1-001","SkillTokens":"2"}'),
 ('HP_Log', 2, '{"StudentID":"8-1-001","Delta":"-5","Before":"20","After":"15","SessionID":"s1"}'),
 ('HP_Log', 3, '{"StudentID":"8-9-999","Delta":"-1","Before":"20","After":"19","SessionID":"s1"}'),
 ('Store_Control', 2, '{"Key":"StorePIN","Value":"sha256:0000000000000000000000000000000000000000000000000000000000000000"}'),
 ('Store_Control', 3, '{"Key":"XPPerPoint","Value":"6"}')
) v(s, r, d);
insert into public.legacy_firestore_rows(snapshot_id, collection_name, document_id, row_data) values
 ('00000000-0000-0000-0000-0000000000a1', 'guildActions', 'sess_1_r1_8-1_Blades',
  '{"sessionId":"sess_1","round":1,"homeroom":"8-1","guild":"Blades","action":"STRIKE","history":[{"requestId":"r-1","action":"STRIKE","amount":3,"targets":[]}]}');

-- gates
select pg_temp.expect_error($$select public.api_import_promote('00000000-0000-0000-0000-0000000000a1')$$, 'disabled');
select pg_temp.expect_error($$select public.api_import_mark_reviewed('00000000-0000-0000-0000-0000000000a1', '')$$, 'reviewer');
insert into public.app_settings(setting_key, setting_value) values ('import_promotion_enabled', 'true'::jsonb)
  on conflict (setting_key) do update set setting_value = excluded.setting_value;
select pg_temp.expect_error($$select public.api_import_promote('00000000-0000-0000-0000-0000000000a1')$$, 'reviewed');
select public.api_import_mark_reviewed('00000000-0000-0000-0000-0000000000a1', 'tester');

do $$
declare r jsonb;
begin
  r := public.api_import_promote('00000000-0000-0000-0000-0000000000a1');
  if not (r->>'ok')::boolean then raise exception 'promote failed: %', r; end if;
  if (select count(*) from public.students) <> 2 then raise exception 'expected 2 students'; end if;
  if (select current_hp from public.player_state where student_id = '8-1-001') <> 15 then raise exception 'current hp not imported'; end if;
  if (select xp_balance from public.player_state where student_id = '8-1-001') <> 40 then raise exception 'xp not imported'; end if;
  if (select store_locked from public.store_settings where id) is not true then raise exception 'store must start locked'; end if;
  if (select xp_per_point from public.store_settings where id) <> 6 then raise exception 'xp_per_point not imported'; end if;
  if (select count(*) from public.hp_transactions) <> 1 then raise exception 'orphan hp log row should be skipped'; end if;
  if (r->'orphanRowsSkipped'->>'HP_Log')::int <> 1 then raise exception 'orphan not reported: %', r; end if;
  if (select action from public.guild_actions limit 1) <> 'STRIKE' then raise exception 'guild action not imported'; end if;
  r := public.api_import_reconcile('00000000-0000-0000-0000-0000000000a1');
  if not (r->>'ok')::boolean then raise exception 'reconcile mismatch: %', jsonb_path_query_array(r, '$.checks[*] ? (@.ok == false)'); end if;
end $$;

-- cannot promote twice, and cannot overwrite live data without replace
select pg_temp.expect_error($$select public.api_import_promote('00000000-0000-0000-0000-0000000000a1')$$, 'reviewed');

-- plaintext PIN is rejected and rolls the whole promotion back
insert into public.legacy_import_batches(snapshot_id, source_label, status) values ('00000000-0000-0000-0000-0000000000a2', 'plain', 'reviewed');
insert into public.legacy_sheet_rows(snapshot_id, sheet_name, source_row, row_data) values
 ('00000000-0000-0000-0000-0000000000a2', '8-2', 2, '{"Name":"Cy Dee","Guild":"Blades"}'),
 ('00000000-0000-0000-0000-0000000000a2', 'Store_Control', 2, '{"Key":"StorePIN","Value":"1234"}');
select pg_temp.expect_error($$select public.api_import_promote('00000000-0000-0000-0000-0000000000a2', true)$$, 'plaintext');
do $$ begin
  if (select count(*) from public.students) <> 2 then raise exception 'failed promotion must roll back (replace wipe included)'; end if;
end $$;

-- replace works and reconcile is still clean
do $$
declare r jsonb;
begin
  update public.legacy_import_batches set status = 'reviewed' where snapshot_id = '00000000-0000-0000-0000-0000000000a1';
  r := public.api_import_promote('00000000-0000-0000-0000-0000000000a1', true);
  if (select count(*) from public.students) <> 2 then raise exception 'replace should leave 2 students'; end if;
  if not (public.api_import_reconcile('00000000-0000-0000-0000-0000000000a1')->>'ok')::boolean then raise exception 'reconcile after replace'; end if;
end $$;

select public.ll_wipe_live_data();
