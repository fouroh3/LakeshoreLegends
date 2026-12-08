-- Lakeshore Legends schema, isolated on the migration branch.
-- Apps Script/Sheets remains the production source of truth until cutover.
create extension if not exists pgcrypto with schema extensions;

create table if not exists public.students (
  student_id text primary key,
  first_name text not null default '',
  last_name text not null default '',
  display_name text not null default '',
  homeroom text not null default '',
  guild text not null default '',
  portrait_url text not null default '',
  roster_status text not null default 'ACTIVE' check (roster_status in ('ACTIVE','ARCHIVED','RESERVED','MOVED')),
  moved_to_student_id text references public.students(student_id) on update cascade,
  archived_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.player_state (
  student_id text primary key references public.students(student_id) on update cascade on delete cascade,
  base_hp integer not null default 20 check (base_hp between 1 and 20),
  current_hp integer not null default 20 check (current_hp >= 0),
  xp_balance integer not null default 0 check (xp_balance >= 0),
  skill_tokens integer not null default 0 check (skill_tokens >= 0),
  base_attributes jsonb not null default '{"STR":0,"DEX":0,"CON":0,"INT":0,"WIS":0,"CHA":0}'::jsonb,
  bonus_attributes jsonb not null default '{"STR":0,"DEX":0,"CON":0,"INT":0,"WIS":0,"CHA":0}'::jsonb,
  roster_skills text[] not null default '{}',
  purchased_skills text[] not null default '{}',
  inventory jsonb not null default '[]'::jsonb,
  companion_url text not null default '',
  companion_status text not null default '',
  updated_at timestamptz not null default now(),
  check (current_hp <= base_hp)
);

create table if not exists public.mutation_receipts (
  operation text not null,
  request_id text not null,
  request_fingerprint text not null,
  result jsonb,
  created_at timestamptz not null default now(),
  primary key (operation, request_id)
);

create table if not exists public.hp_transactions (
  id bigint generated always as identity primary key,
  request_id text unique,
  session_id text not null default '',
  student_id text not null references public.students(student_id) on update cascade,
  delta integer not null,
  before_hp integer not null,
  after_hp integer not null,
  note text not null default '',
  created_at timestamptz not null default now()
);
create index if not exists hp_transactions_session_created_idx on public.hp_transactions(session_id, created_at desc);
create index if not exists hp_transactions_student_created_idx on public.hp_transactions(student_id, created_at desc);

create table if not exists public.boss_instances (
  boss_instance_id text primary key,
  boss_key text not null default '',
  boss_name text not null default '',
  max_hp integer not null check (max_hp > 0),
  current_hp integer not null check (current_hp >= 0 and current_hp <= max_hp),
  updated_at timestamptz not null default now()
);
create table if not exists public.boss_events (
  id bigint generated always as identity primary key,
  request_id text unique,
  boss_instance_id text not null references public.boss_instances(boss_instance_id) on update cascade,
  boss_key text not null default '',
  action_type text not null default 'ATTACK',
  round integer,
  homeroom text not null default '',
  guild text not null default '',
  delta integer not null,
  new_hp integer not null,
  source text not null default '',
  created_at timestamptz not null default now()
);
create index if not exists boss_events_instance_created_idx on public.boss_events(boss_instance_id, created_at desc);

create table if not exists public.battle_sessions (
  session_id text primary key,
  leader_homeroom text not null,
  homerooms text[] not null default '{}',
  quest text not null default '',
  status text not null default 'ACTIVE' check (status in ('ACTIVE','PAUSED','ENDED')),
  round integer not null default 1 check (round >= 1),
  turn text not null default 'GUILD' check (turn in ('BOSS','GUILD')),
  boss_key text not null default '',
  boss_instance_id text not null default '',
  started_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  ended_at timestamptz
);
create table if not exists public.battle_controls (
  homeroom text primary key,
  status text not null default 'INACTIVE',
  quest text not null default '',
  round integer not null default 1 check (round >= 1),
  turn text not null default 'BOSS' check (turn in ('BOSS','GUILD')),
  pair_to text not null default '',
  leader_homeroom text not null default '',
  active_battle_session_id text not null default '',
  boss_key text not null default '',
  boss_instance_id text not null default '',
  current_state_summary text not null default '',
  last_updated timestamptz not null default now()
);
create table if not exists public.guild_actions (
  session_id text not null references public.battle_sessions(session_id) on update cascade on delete cascade,
  round integer not null check (round >= 1),
  homeroom text not null,
  guild text not null,
  action text not null check (action in ('WAITING','ATTACK','HEAL')),
  updated_at timestamptz not null default now(),
  primary key (session_id, round, homeroom, guild)
);
create table if not exists public.guild_action_events (
  request_id text primary key,
  session_id text not null references public.battle_sessions(session_id) on update cascade on delete cascade,
  round integer not null,
  homeroom text not null,
  guild text not null,
  action text not null check (action in ('ATTACK','HEAL')),
  amount integer not null default 0,
  targets jsonb not null default '[]'::jsonb,
  created_at timestamptz not null default now()
);

create table if not exists public.store_settings (
  id boolean primary key default true check (id),
  store_locked boolean not null default true,
  pin_hash text not null default '',
  xp_per_point integer not null default 5 check (xp_per_point > 0),
  skill_token_cost integer not null default 1 check (skill_token_cost > 0),
  max_points_per_open integer not null default 999 check (max_points_per_open > 0),
  window_label text not null default '',
  open_nonce text not null default '',
  updated_at timestamptz not null default now()
);
insert into public.store_settings(id) values (true) on conflict (id) do nothing;
create table if not exists public.xp_transactions (
  id bigint generated always as identity primary key,
  request_id text unique,
  student_id text not null references public.students(student_id) on update cascade,
  transaction_type text not null,
  xp integer not null,
  target text not null default '',
  points integer not null default 0,
  balance_before integer not null,
  balance_after integer not null,
  note text not null default '',
  window_label text not null default '',
  open_nonce text not null default '',
  created_at timestamptz not null default now()
);
create table if not exists public.skill_transactions (
  id bigint generated always as identity primary key,
  request_id text unique,
  student_id text not null references public.students(student_id) on update cascade,
  transaction_type text not null,
  skill_id text not null default '',
  skill_name text not null default '',
  tokens integer not null,
  before_tokens integer not null,
  after_tokens integer not null,
  source text not null default '',
  note text not null default '',
  created_at timestamptz not null default now()
);
create table if not exists public.inventory_transactions (
  id bigint generated always as identity primary key,
  request_id text unique,
  student_id text not null references public.students(student_id) on update cascade,
  transaction_type text not null,
  card_key text not null default '',
  card_name text not null default '',
  quantity integer not null,
  before_inventory jsonb not null,
  after_inventory jsonb not null,
  source text not null default '',
  note text not null default '',
  created_at timestamptz not null default now()
);
create table if not exists public.ability_transactions (
  id bigint generated always as identity primary key,
  student_id text not null references public.students(student_id) on update cascade,
  action text not null,
  field text not null,
  before_value jsonb,
  after_value jsonb,
  source text not null default '',
  note text not null default '',
  created_at timestamptz not null default now()
);
create table if not exists public.roster_transactions (
  id bigint generated always as identity primary key,
  student_id text not null,
  student_name text not null default '',
  action text not null,
  homeroom text not null default '',
  guild text not null default '',
  reason text not null default '',
  detail text not null default '',
  created_at timestamptz not null default now()
);
create table if not exists public.archived_roster (
  student_id text primary key,
  student_name text not null default '',
  homeroom text not null default '',
  guild text not null default '',
  roster_snapshot jsonb not null default '{}'::jsonb,
  hp_snapshot jsonb not null default '{}'::jsonb,
  archived_at timestamptz not null default now(),
  reason text not null default ''
);

create table if not exists public.final_examiner_config (
  class_key text primary key,
  label text not null,
  homerooms text[] not null default '{}',
  updated_at timestamptz not null default now()
);
create table if not exists public.final_examiner_classes (
  raid_id text not null,
  class_key text not null,
  label text not null,
  homerooms text[] not null default '{}',
  starting_hp integer not null default 0,
  current_hp integer not null default 0 check (current_hp >= 0),
  updated_at timestamptz not null default now(),
  primary key (raid_id, class_key)
);
create table if not exists public.final_examiner_bosses (
  raid_id text not null,
  boss_key text not null,
  boss_name text not null,
  max_hp integer not null check (max_hp > 0),
  current_hp integer not null check (current_hp >= 0 and current_hp <= max_hp),
  locked boolean not null default false,
  defeated boolean not null default false,
  updated_at timestamptz not null default now(),
  primary key (raid_id, boss_key)
);
create table if not exists public.final_examiner_events (
  id bigint generated always as identity primary key,
  request_id text unique,
  raid_id text not null,
  class_key text not null,
  action text not null,
  target_boss_key text not null default '',
  requested_amount integer not null,
  applied_amount integer not null,
  overkill_lost integer not null default 0,
  class_hp_after integer not null default 0,
  boss_hp_after integer,
  note text not null default '',
  created_at timestamptz not null default now()
);
create table if not exists public.app_settings (
  setting_key text primary key,
  setting_value jsonb not null,
  updated_at timestamptz not null default now()
);
create table if not exists public.teacher_sessions (
  token_hash text primary key,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  revoked_at timestamptz
);
create table if not exists public.legacy_import_batches (
  snapshot_id uuid primary key default gen_random_uuid(),
  source_label text not null default '',
  created_at timestamptz not null default now(),
  sheet_counts jsonb not null default '{}'::jsonb,
  status text not null default 'staged' check (status in ('staged','validated','promoted','rejected'))
);
create table if not exists public.legacy_sheet_rows (
  snapshot_id uuid not null references public.legacy_import_batches(snapshot_id) on delete cascade,
  sheet_name text not null,
  source_row integer not null,
  row_data jsonb not null,
  primary key (snapshot_id, sheet_name, source_row)
);
create table if not exists public.legacy_firestore_rows (
  snapshot_id uuid not null references public.legacy_import_batches(snapshot_id) on delete cascade,
  collection_name text not null,
  document_id text not null,
  row_data jsonb not null,
  primary key (snapshot_id, collection_name, document_id)
);

do $$
declare t text;
begin
  foreach t in array array[
    'students','player_state','mutation_receipts','hp_transactions','boss_instances','boss_events',
    'battle_controls','battle_sessions','guild_actions','guild_action_events','store_settings',
    'xp_transactions','skill_transactions','inventory_transactions','ability_transactions',
    'roster_transactions','archived_roster','final_examiner_config','final_examiner_classes',
    'final_examiner_bosses','final_examiner_events','app_settings','teacher_sessions',
    'legacy_import_batches','legacy_sheet_rows','legacy_firestore_rows'
  ] loop
    execute format('alter table public.%I enable row level security', t);
  end loop;
end $$;

create or replace function public.apply_boss_delta(
  p_request_id text,
  p_boss_instance_id text,
  p_boss_key text,
  p_delta integer,
  p_action_type text default 'ATTACK',
  p_round integer default null,
  p_homeroom text default '',
  p_guild text default '',
  p_source text default ''
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_fingerprint text;
  v_existing public.mutation_receipts%rowtype;
  v_boss public.boss_instances%rowtype;
  v_after integer;
  v_result jsonb;
begin
  if coalesce(p_request_id, '') = '' or coalesce(p_boss_instance_id, '') = '' or coalesce(p_delta, 0) = 0 then
    raise exception 'Missing request ID, boss instance, or nonzero delta';
  end if;
  v_fingerprint := md5(concat_ws('|', p_boss_instance_id, p_boss_key, p_delta, p_action_type, p_round, p_homeroom, p_guild));

  insert into public.mutation_receipts(operation, request_id, request_fingerprint)
  values ('boss_delta', p_request_id, v_fingerprint)
  on conflict (operation, request_id) do nothing;
  if not found then
    select * into v_existing from public.mutation_receipts
      where operation = 'boss_delta' and request_id = p_request_id;
    if v_existing.request_fingerprint <> v_fingerprint then
      raise exception 'Request ID was already used for a different boss action';
    end if;
    return coalesce(v_existing.result, jsonb_build_object('ok', true, 'deduped', true));
  end if;

  select * into v_boss from public.boss_instances
    where boss_instance_id = p_boss_instance_id for update;
  if not found then raise exception 'Boss instance not found'; end if;

  v_after := greatest(0, least(v_boss.max_hp, v_boss.current_hp + p_delta));
  update public.boss_instances set current_hp = v_after, updated_at = now()
    where boss_instance_id = p_boss_instance_id;
  insert into public.boss_events(request_id, boss_instance_id, boss_key, action_type, round, homeroom, guild, delta, new_hp, source)
  values (p_request_id, p_boss_instance_id, coalesce(nullif(p_boss_key, ''), v_boss.boss_key), upper(coalesce(p_action_type, 'ATTACK')), p_round, coalesce(p_homeroom, ''), coalesce(p_guild, ''), p_delta, v_after, coalesce(p_source, ''));

  v_result := jsonb_build_object(
    'ok', true, 'requestId', p_request_id, 'bossInstanceId', p_boss_instance_id,
    'bossKey', coalesce(nullif(p_boss_key, ''), v_boss.boss_key), 'bossName', v_boss.boss_name,
    'maxHP', v_boss.max_hp, 'currentHP', v_after, 'updatedAt', now()
  );
  update public.mutation_receipts set result = v_result
    where operation = 'boss_delta' and request_id = p_request_id;
  return v_result;
end;
$$;

create or replace function public.apply_hp_batch(
  p_request_id text,
  p_session_id text,
  p_entries jsonb,
  p_note text default ''
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_fingerprint text;
  v_existing public.mutation_receipts%rowtype;
  v_entry jsonb;
  v_student_id text;
  v_delta integer;
  v_before integer;
  v_after integer;
  v_base integer;
  v_results jsonb := '[]'::jsonb;
  v_result jsonb;
  v_count integer;
  v_distinct_count integer;
begin
  if coalesce(p_request_id, '') = '' or jsonb_typeof(p_entries) <> 'array' or jsonb_array_length(p_entries) = 0 then
    raise exception 'Missing request ID or HP entries';
  end if;
  select count(*), count(distinct coalesce(value->>'studentId', value->>'student_id', ''))
    into v_count, v_distinct_count from jsonb_array_elements(p_entries);
  if v_count <> v_distinct_count then raise exception 'Duplicate student in HP batch'; end if;
  v_fingerprint := md5(concat_ws('|', coalesce(p_session_id, ''), p_entries::text, coalesce(p_note, '')));

  insert into public.mutation_receipts(operation, request_id, request_fingerprint)
  values ('hp_batch', p_request_id, v_fingerprint)
  on conflict (operation, request_id) do nothing;
  if not found then
    select * into v_existing from public.mutation_receipts
      where operation = 'hp_batch' and request_id = p_request_id;
    if v_existing.request_fingerprint <> v_fingerprint then
      raise exception 'Request ID was already used for a different HP action';
    end if;
    return coalesce(v_existing.result, jsonb_build_object('ok', true, 'deduped', true));
  end if;

  perform ps.student_id from public.player_state ps
    where ps.student_id in (
      select coalesce(value->>'studentId', value->>'student_id', '')
      from jsonb_array_elements(p_entries)
    ) order by ps.student_id for update;

  for v_entry in select value from jsonb_array_elements(p_entries) loop
    v_student_id := coalesce(v_entry->>'studentId', v_entry->>'student_id', '');
    v_delta := coalesce((v_entry->>'delta')::integer, 0);
    if v_student_id = '' or v_delta = 0 then raise exception 'Invalid HP entry'; end if;
    select base_hp, current_hp into v_base, v_before from public.player_state where student_id = v_student_id;
    if not found then raise exception 'Player state not found for %', v_student_id; end if;
    v_after := greatest(0, least(v_base, v_before + v_delta));
    update public.player_state set current_hp = v_after, updated_at = now() where student_id = v_student_id;
    insert into public.hp_transactions(request_id, session_id, student_id, delta, before_hp, after_hp, note)
    values (p_request_id || ':' || v_student_id, coalesce(p_session_id, ''), v_student_id, v_delta, v_before, v_after, coalesce(v_entry->>'note', p_note, ''));
    v_results := v_results || jsonb_build_array(jsonb_build_object('studentId', v_student_id, 'before', v_before, 'after', v_after, 'delta', v_delta));
  end loop;

  v_result := jsonb_build_object('ok', true, 'requestId', p_request_id, 'sessionId', coalesce(p_session_id, ''), 'count', v_count, 'results', v_results, 'now', now());
  update public.mutation_receipts set result = v_result where operation = 'hp_batch' and request_id = p_request_id;
  return v_result;
end;
$$;

revoke all on function public.apply_boss_delta(text,text,text,integer,text,integer,text,text,text) from public, anon, authenticated;
revoke all on function public.apply_hp_batch(text,text,jsonb,text) from public, anon, authenticated;
grant execute on function public.apply_boss_delta(text,text,text,integer,text,integer,text,text,text) to service_role;
grant execute on function public.apply_hp_batch(text,text,jsonb,text) to service_role;

