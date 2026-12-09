-- Schema hardening and additions needed for full Apps Script / Firestore parity.
-- Still isolated on the migration branch; nothing here touches the live game.

-- ---------------------------------------------------------------------------
-- 1. Lock the public schema down to the service role only.
--    The browser never talks to Postgres directly; every call goes through the
--    game-api Edge Function using the server-side service-role key.
-- ---------------------------------------------------------------------------
revoke all on all tables in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;
revoke execute on all functions in schema public from public, anon, authenticated;
alter default privileges in schema public revoke all on tables from anon, authenticated;
alter default privileges in schema public revoke all on sequences from anon, authenticated;
alter default privileges in schema public revoke execute on functions from public, anon, authenticated;
grant usage on schema public to service_role;
grant all on all tables in schema public to service_role;
grant all on all sequences in schema public to service_role;

-- ---------------------------------------------------------------------------
-- 2. Roster lifecycle: Apps Script keeps a DELETED tombstone so IDs are never reused.
-- ---------------------------------------------------------------------------
alter table public.students drop constraint if exists students_roster_status_check;
alter table public.students add constraint students_roster_status_check
  check (roster_status in ('ACTIVE','ARCHIVED','RESERVED','MOVED','DELETED'));
create index if not exists students_homeroom_idx on public.students(homeroom) where roster_status = 'ACTIVE';

-- ---------------------------------------------------------------------------
-- 3. Guild actions (Firestore guildActions).
--    * Firestore never enforced a battle_sessions parent, and legacy sessions have
--      no battle_sessions row, so the foreign keys are dropped.
--    * The STRIKE action exists in the console and Final Examiner flows.
--    * History request IDs are unique per session, not globally.
-- ---------------------------------------------------------------------------
alter table public.guild_actions drop constraint if exists guild_actions_session_id_fkey;
alter table public.guild_actions drop constraint if exists guild_actions_action_check;
alter table public.guild_actions add constraint guild_actions_action_check
  check (action in ('WAITING','ATTACK','HEAL','STRIKE'));

alter table public.guild_action_events drop constraint if exists guild_action_events_session_id_fkey;
alter table public.guild_action_events drop constraint if exists guild_action_events_action_check;
alter table public.guild_action_events add constraint guild_action_events_action_check
  check (action in ('ATTACK','HEAL','STRIKE'));
alter table public.guild_action_events drop constraint if exists guild_action_events_pkey;
alter table public.guild_action_events add primary key (session_id, request_id);
create index if not exists guild_action_events_session_idx on public.guild_action_events(session_id, created_at desc);

-- ---------------------------------------------------------------------------
-- 4. Battle control: fixed 8-1..8-10 rows, valid status values.
-- ---------------------------------------------------------------------------
alter table public.battle_controls drop constraint if exists battle_controls_status_check;
alter table public.battle_controls add constraint battle_controls_status_check
  check (status in ('ACTIVE','PAUSED','INACTIVE'));
insert into public.battle_controls(homeroom, status, round, turn, current_state_summary)
select hr, 'INACTIVE', 1, 'BOSS', 'Inactive'
from unnest(array['8-1','8-2','8-3','8-4','8-5','8-6','8-7','8-8','8-9','8-10']) as hr
on conflict (homeroom) do nothing;

-- ---------------------------------------------------------------------------
-- 5. Store: teachers can view the PIN (as in Teacher Admin today); students verify
--    against the hash. The PIN never leaves the service role / teacher actions.
-- ---------------------------------------------------------------------------
alter table public.store_settings add column if not exists store_pin text not null default '';
alter table public.store_settings alter column max_points_per_open set default 8;

-- ---------------------------------------------------------------------------
-- 6. Media transactions (Media_Transactions sheet) and year-end archives.
-- ---------------------------------------------------------------------------
create table if not exists public.media_transactions (
  id bigint generated always as identity primary key,
  student_id text not null,
  student_name text not null default '',
  kind text not null default '',
  action text not null default '',
  object_key text not null default '',
  public_url text not null default '',
  bucket text not null default '',
  note text not null default '',
  created_at timestamptz not null default now()
);
create index if not exists media_transactions_student_idx on public.media_transactions(student_id);

create table if not exists public.school_year_archives (
  archive_id uuid primary key default gen_random_uuid(),
  label text not null,
  created_at timestamptz not null default now(),
  table_counts jsonb not null default '{}'::jsonb,
  payload jsonb not null default '{}'::jsonb
);

-- Teacher login throttle: a failed passcode attempt is recorded per client key.
create table if not exists public.teacher_login_failures (
  id bigint generated always as identity primary key,
  client_key text not null,
  failed_at timestamptz not null default now()
);
create index if not exists teacher_login_failures_key_idx on public.teacher_login_failures(client_key, failed_at desc);

-- Cheap "last write" lookups for the versions action (replaces script properties).
create index if not exists hp_transactions_created_idx on public.hp_transactions(created_at desc);
create index if not exists xp_transactions_created_idx on public.xp_transactions(created_at desc);
create index if not exists skill_transactions_created_idx on public.skill_transactions(created_at desc);
create index if not exists player_state_updated_idx on public.player_state(updated_at desc);
create index if not exists xp_transactions_student_idx on public.xp_transactions(student_id, created_at desc);
create index if not exists skill_transactions_student_idx on public.skill_transactions(student_id, created_at desc);
create index if not exists inventory_transactions_student_idx on public.inventory_transactions(student_id, created_at desc);
create index if not exists ability_transactions_student_idx on public.ability_transactions(student_id, created_at desc);

-- ---------------------------------------------------------------------------
-- 7. Import batches: track the source file hash, review and promotion.
-- ---------------------------------------------------------------------------
alter table public.legacy_import_batches add column if not exists source_sha256 text;
alter table public.legacy_import_batches add column if not exists exported_at timestamptz;
alter table public.legacy_import_batches add column if not exists reviewed_at timestamptz;
alter table public.legacy_import_batches add column if not exists reviewed_by text not null default '';
alter table public.legacy_import_batches add column if not exists promoted_at timestamptz;
alter table public.legacy_import_batches add column if not exists reconcile_report jsonb;
alter table public.legacy_import_batches drop constraint if exists legacy_import_batches_status_check;
alter table public.legacy_import_batches add constraint legacy_import_batches_status_check
  check (status in ('loading','staged','validated','reviewed','promoted','rejected'));
alter table public.legacy_import_batches alter column status set default 'loading';
create unique index if not exists legacy_import_batches_sha_idx
  on public.legacy_import_batches(source_sha256) where source_sha256 is not null and status <> 'rejected';

alter table public.media_transactions enable row level security;
alter table public.school_year_archives enable row level security;
alter table public.teacher_login_failures enable row level security;
revoke all on public.media_transactions, public.school_year_archives, public.teacher_login_failures from anon, authenticated;
grant all on public.media_transactions, public.school_year_archives, public.teacher_login_failures to service_role;
grant all on all sequences in schema public to service_role;

-- ---------------------------------------------------------------------------
-- 8. Shared helpers (mirror Apps Script norm_/normId_/normPin_).
-- ---------------------------------------------------------------------------
create or replace function public.ll_norm_text(v text) returns text
language sql immutable set search_path = ''
as $$
  select btrim(translate(
    regexp_replace(coalesce(v, ''), '^["''‘’“”]+|["''‘’“”]+$', '', 'g'),
    E' –—', ' --'))
$$;

create or replace function public.ll_norm_id(v text) returns text
language sql immutable set search_path = ''
as $$ select upper(regexp_replace(public.ll_norm_text(v), '\s+', '', 'g')) $$;

create or replace function public.ll_norm_pin(v text) returns text
language sql immutable set search_path = ''
as $$ select upper(btrim(regexp_replace(replace(coalesce(v, ''), E' ', ' '), '[^0-9A-Za-z]', '', 'g'))) $$;

create or replace function public.ll_sha256_hex(v text) returns text
language sql immutable set search_path = ''
as $$ select encode(sha256(convert_to(coalesce(v, ''), 'UTF8')), 'hex') $$;

-- Parse a number the way Apps Script asNum_ does (strips everything but digits . -).
create or replace function public.ll_num(v text, fallback numeric default 0) returns numeric
language plpgsql immutable set search_path = ''
as $$
declare s text := regexp_replace(coalesce(v, ''), '[^0-9.\-]', '', 'g');
begin
  if s = '' or s = '-' or s = '.' then return fallback; end if;
  return s::numeric;
exception when others then return fallback;
end $$;

create or replace function public.ll_quest_to_boss_key(quest text) returns text
language sql immutable set search_path = ''
as $$
  select case public.ll_norm_text(quest)
    when 'The Lake of Shadows' then 'KEEPER_SHADOWS'
    when 'The Alchemists Lair' then 'THE_ALCHEMIST'
    when 'The Ensnaring Crypt' then 'CRYPT_WARDEN'
    when 'The Final Examiner' then 'FINAL_EXAMINER'
    when 'The Plagueborn Woods' then 'PLAGUEBEARER'
    when 'The Prism Tower' then 'PRISM_SENTINEL'
    else upper(regexp_replace(regexp_replace(public.ll_norm_text(quest), '[^A-Za-z0-9]+', '_', 'g'), '^_+|_+$', '', 'g'))
  end
$$;

create or replace function public.ll_boss_name_from_key(boss_key text) returns text
language sql immutable set search_path = ''
as $$
  select coalesce(nullif(btrim(initcap(replace(lower(public.ll_norm_text(boss_key)), '_', ' '))), ''), 'Boss')
$$;

-- Student ID <-> roster slot, e.g. 8-1-001 <-> homeroom 8-1, slot 1.
create or replace function public.ll_student_id_for_slot(p_homeroom text, p_slot integer) returns text
language sql immutable set search_path = ''
as $$ select p_homeroom || '-' || lpad(p_slot::text, 3, '0') $$;

create or replace function public.ll_homeroom_capacity(p_homeroom text) returns integer
language sql immutable set search_path = ''
as $$
  -- Matches ADMIN_CLASS_MAX_ROW minus the header row: usable roster slots per class.
  select case p_homeroom
    when '8-1' then 48 when '8-2' then 49 when '8-3' then 50 when '8-4' then 49
    when '8-5' then 49 when '8-6' then 49 when '8-7' then 49 when '8-8' then 49
    when '8-9' then 49 when '8-10' then 49 else 0 end
$$;

create or replace function public.ll_valid_guild(g text) returns boolean
language sql immutable set search_path = ''
as $$ select g in ('Scouts','Guardians','Blades','Shadows','Scholars','Diplomats') $$;

-- Guild benefit attribute for a guild (mirrors GUILD_BENEFITS).
create or replace function public.ll_guild_attribute(g text) returns text
language sql immutable set search_path = ''
as $$ select case g when 'Blades' then 'STR' when 'Shadows' then 'DEX' when 'Guardians' then 'CON'
  when 'Scholars' then 'INT' when 'Scouts' then 'WIS' when 'Diplomats' then 'CHA' else null end $$;

create or replace function public.ll_guild_skill(g text) returns text
language sql immutable set search_path = ''
as $$ select case g when 'Blades' then 'Spontaneous' when 'Shadows' then 'Stealthy' when 'Guardians' then 'Endurance'
  when 'Scholars' then 'History' when 'Scouts' then 'Perception' when 'Diplomats' then 'Team Player' else null end $$;

create or replace function public.ll_skill_id(v text) returns text
language sql immutable set search_path = ''
as $$ select regexp_replace(regexp_replace(regexp_replace(lower(btrim(coalesce(v, ''))), '&', 'and', 'g'), '[^a-z0-9]+', '-', 'g'), '^-+|-+$', '', 'g') $$;

create or replace function public.ll_valid_skills() returns text[]
language sql immutable set search_path = ''
as $$ select array['Acrobatics','Animal Handling','Arcana','Athletic','Deception','Defensive','Endurance','History',
  'Insight','Intimidation','Investigation','Medicine','Nature','Perception','Persuasion','Religious',
  'Sleight of Hand','Spontaneous','Stealthy','Survival','Team Player'] $$;

-- Canonical skill name for any id/name, or null.
create or replace function public.ll_canonical_skill(v text) returns text
language sql immutable set search_path = ''
as $$
  select s from unnest(public.ll_valid_skills()) as s where public.ll_skill_id(s) = public.ll_skill_id(v) limit 1
$$;

-- "Last, First" roster form and "First Last" display form.
create or replace function public.ll_roster_name(first text, last text) returns text
language sql immutable set search_path = ''
as $$
  select case when public.ll_norm_text(last) <> '' and public.ll_norm_text(first) <> ''
    then public.ll_norm_text(last) || ', ' || public.ll_norm_text(first)
    else coalesce(nullif(public.ll_norm_text(last), ''), nullif(public.ll_norm_text(first), ''), '') end
$$;

create or replace function public.ll_display_name(first text, last text) returns text
language sql immutable set search_path = ''
as $$ select btrim(concat_ws(' ', nullif(public.ll_norm_text(first), ''), nullif(public.ll_norm_text(last), ''))) $$;

-- Split a roster "Last, First" or "First Last" name (mirrors splitName in data.ts).
create or replace function public.ll_split_name(v text, out first_name text, out last_name text)
language plpgsql immutable set search_path = ''
as $$
declare s text := public.ll_norm_text(v); parts text[];
begin
  if s = '' then first_name := ''; last_name := ''; return; end if;
  if position(',' in s) > 0 then
    last_name := btrim(split_part(s, ',', 1)); first_name := btrim(substr(s, position(',' in s) + 1));
    return;
  end if;
  parts := regexp_split_to_array(s, '\s+');
  if array_length(parts, 1) = 1 then first_name := parts[1]; last_name := '';
  else
    last_name := parts[array_length(parts, 1)];
    first_name := array_to_string(parts[1:array_length(parts, 1) - 1], ' ');
  end if;
end $$;

-- Key/value lookup across a legacy sheet row: case, space and punctuation insensitive.
create or replace function public.ll_field(row_data jsonb, variadic aliases text[]) returns text
language plpgsql immutable set search_path = ''
as $$
declare a text; k text; v text;
begin
  foreach a in array aliases loop
    for k, v in select key, value from jsonb_each_text(row_data) loop
      if regexp_replace(lower(k), '[^a-z0-9]', '', 'g') = regexp_replace(lower(a), '[^a-z0-9]', '', 'g')
         and btrim(coalesce(v, '')) <> '' then
        return btrim(v);
      end if;
    end loop;
  end loop;
  return '';
end $$;

-- Remember to keep this block last: lock down any function created in this file.
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
