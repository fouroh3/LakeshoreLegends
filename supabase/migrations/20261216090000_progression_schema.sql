-- Character progression for Lakeshore Legends World: skill ranks, guild
-- techniques, equipment, materials, Renown/Legend Rank, Deeds, Trials, and the
-- teacher-authored content tables (quests, NPCs, bounties).
-- Design: https://claude.ai/artifact/LYQCk82TqiZiVGiyAZYRjj
--
-- Coexistence: the classroom dashboard keeps writing player_state.roster_skills,
-- purchased_skills and inventory. Triggers (next migrations) mirror those into
-- player_skills and player_items, so both apps agree without a cutover.

-- ---------------------------------------------------------------------------
-- Settings (one row)
-- ---------------------------------------------------------------------------
create table if not exists public.progression_settings (
  id boolean primary key default true check (id),
  renown_multiplier numeric not null default 2.5 check (renown_multiplier > 0),
  daily_practice_cap integer not null default 30 check (daily_practice_cap >= 0),
  daily_gather_cap integer not null default 20 check (daily_gather_cap >= 0),
  trial_questions integer not null default 5 check (trial_questions between 1 and 20),
  trial_pass_score integer not null default 4 check (trial_pass_score >= 1),
  trial_practice_reward integer not null default 5 check (trial_practice_reward >= 0),
  trial_xp_enabled boolean not null default false,
  content_xp_cap integer not null default 10 check (content_xp_cap >= 0),
  content_token_cap integer not null default 1 check (content_token_cap >= 0),
  technique_swap_cost integer not null default 1 check (technique_swap_cost >= 0),
  updated_at timestamptz not null default now()
);
insert into public.progression_settings(id) values (true) on conflict (id) do nothing;

-- ---------------------------------------------------------------------------
-- Reference tables, seeded from LakeshoreLegendsWorld src/content/progression
-- ---------------------------------------------------------------------------
create table if not exists public.skill_defs (
  id text primary key,
  name text not null,
  attribute text not null check (attribute in ('STR','DEX','CON','INT','WIS','CHA')),
  signature_guild text not null default '',
  curriculum text[] not null default '{}',
  world_use text not null default '',
  raid_trait jsonb not null default '{}'::jsonb
);

create table if not exists public.skill_rank_rules (
  rank smallint primary key check (rank between 1 and 4),
  title text not null,
  token_cost integer not null,
  practice_required integer not null,
  min_legend_rank integer not null,
  needs_mastery_quest boolean not null default false,
  raid_check_bonus integer not null
);

create table if not exists public.technique_defs (
  id text primary key,
  guild text not null,
  tier smallint not null check (tier between 1 and 4),
  name text not null,
  description text not null default '',
  effects jsonb not null default '[]'::jsonb,
  min_legend_rank integer not null,
  token_cost integer not null,
  needs_signature_rank smallint not null default 0
);

create table if not exists public.item_defs (
  id text primary key,
  name text not null,
  item_type text not null check (item_type in ('item','potion','relic','fate','weapon','armour')),
  slot text not null check (slot in ('belt','relic','fate','weapon','armour')),
  rarity text not null default 'common',
  uses text not null default 'passive',
  effect_text text not null default '',
  effects jsonb not null default '[]'::jsonb,
  guild_line text not null default '',
  details jsonb not null default '{}'::jsonb
);
create unique index if not exists item_defs_lower_name on public.item_defs (lower(name));

create table if not exists public.material_defs (
  id text primary key,
  name text not null,
  site text not null,
  rarity text not null default 'common',
  description text not null default ''
);

create table if not exists public.recipe_defs (
  id text primary key,
  output_item_id text not null references public.item_defs(id),
  output_qty integer not null default 1,
  inputs jsonb not null,
  required_skill_id text references public.skill_defs(id),
  required_rank smallint,
  station text not null
);

-- ---------------------------------------------------------------------------
-- Teacher-authored content (lives only in the database; no deploy needed)
-- ---------------------------------------------------------------------------
create table if not exists public.content_arcs (
  id text primary key,
  title text not null,
  term text not null default '',
  sort_order integer not null default 0,
  published boolean not null default false,
  updated_at timestamptz not null default now()
);

create table if not exists public.content_chapters (
  id text primary key,
  arc_id text not null references public.content_arcs(id) on delete cascade,
  title text not null,
  unit text not null default '',
  zone text not null default '',
  sort_order integer not null default 0,
  published boolean not null default false,
  updated_at timestamptz not null default now()
);

create table if not exists public.npc_defs (
  id text primary key,
  name text not null,
  portrait_url text not null default '',
  zone text not null default '',
  spot text not null default '',
  dialogue jsonb not null default '{"start":null,"nodes":{}}'::jsonb,
  published boolean not null default false,
  updated_at timestamptz not null default now()
);

create table if not exists public.content_quests (
  id text primary key,
  chapter_id text references public.content_chapters(id) on delete set null,
  kind text not null check (kind in ('story','side','mastery','cleanse','guild')),
  title text not null,
  summary text not null default '',
  giver_npc_id text references public.npc_defs(id) on delete set null,
  requires jsonb,
  steps jsonb not null default '[]'::jsonb,
  rewards jsonb not null default '[]'::jsonb,
  published boolean not null default false,
  updated_at timestamptz not null default now()
);

create table if not exists public.trial_banks (
  id text primary key,
  name text not null,
  unit text not null default '',
  skill_id text not null references public.skill_defs(id),
  xp_reward integer not null default 0 check (xp_reward >= 0),
  material_reward jsonb not null default '[]'::jsonb,
  published boolean not null default false,
  updated_at timestamptz not null default now()
);

-- Answers are only read by security-definer functions; no client role has table access.
create table if not exists public.trial_questions (
  id bigint generated always as identity primary key,
  bank_id text not null references public.trial_banks(id) on delete cascade,
  question_type text not null check (question_type in ('choice','number','text')),
  prompt text not null,
  answer text not null,
  choices text[] not null default '{}',
  tolerance numeric not null default 0 check (tolerance >= 0),
  explanation text not null default '',
  active boolean not null default true
);
create index if not exists trial_questions_bank on public.trial_questions(bank_id) where active;

create table if not exists public.bounties (
  id bigint generated always as identity primary key,
  homeroom text not null default '',
  title text not null,
  deed_description text not null default '',
  xp integer not null default 0 check (xp >= 0),
  tokens integer not null default 0 check (tokens >= 0),
  items jsonb not null default '[]'::jsonb,
  opens_at timestamptz not null default now(),
  closes_at timestamptz,
  created_by text not null default '',
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- Player progression
-- ---------------------------------------------------------------------------
alter table public.player_state
  -- Renown = lifetime earned XP (xp_transactions) + renown_bonus (quests, raids).
  add column if not exists renown_bonus integer not null default 0 check (renown_bonus >= 0),
  add column if not exists title text not null default '';

create table if not exists public.player_skills (
  student_id text not null references public.students(student_id) on update cascade on delete cascade,
  skill_id text not null references public.skill_defs(id),
  rank smallint not null default 1 check (rank between 1 and 4),
  practice integer not null default 0 check (practice >= 0),
  source text not null default '',
  updated_at timestamptz not null default now(),
  primary key (student_id, skill_id)
);

create table if not exists public.player_techniques (
  student_id text not null references public.students(student_id) on update cascade on delete cascade,
  tier smallint not null check (tier between 1 and 4),
  technique_id text not null references public.technique_defs(id),
  unlocked_at timestamptz not null default now(),
  primary key (student_id, tier)
);

-- One row per owned item key. qty mirrors the legacy inventory array.
create table if not exists public.player_items (
  student_id text not null references public.students(student_id) on update cascade on delete cascade,
  item_key text not null,
  item_id text references public.item_defs(id),
  qty integer not null check (qty >= 1),
  slot text check (slot in ('weapon','armour','relic1','relic2','belt1','belt2','belt3','fate')),
  upgrade_level smallint not null default 0 check (upgrade_level between 0 and 3),
  acquired_from text not null default '',
  updated_at timestamptz not null default now(),
  primary key (student_id, item_key)
);
create unique index if not exists player_items_one_per_slot on public.player_items(student_id, slot)
  where slot is not null and slot <> 'fate';

create table if not exists public.player_materials (
  student_id text not null references public.students(student_id) on update cascade on delete cascade,
  material_id text not null references public.material_defs(id),
  qty integer not null default 0 check (qty >= 0),
  primary key (student_id, material_id)
);

create table if not exists public.player_quests (
  student_id text not null references public.students(student_id) on update cascade on delete cascade,
  quest_id text not null references public.content_quests(id) on delete cascade,
  status text not null default 'active' check (status in ('active','complete','abandoned')),
  step_index integer not null default 0,
  progress jsonb not null default '{}'::jsonb,
  started_at timestamptz not null default now(),
  completed_at timestamptz,
  primary key (student_id, quest_id)
);

create table if not exists public.player_flags (
  student_id text not null references public.students(student_id) on update cascade on delete cascade,
  flag text not null,
  value jsonb not null default 'true'::jsonb,
  updated_at timestamptz not null default now(),
  primary key (student_id, flag)
);

create table if not exists public.daily_counters (
  student_id text not null references public.students(student_id) on update cascade on delete cascade,
  day date not null,
  practice_earned integer not null default 0,
  gathers integer not null default 0,
  primary key (student_id, day)
);

create table if not exists public.deeds (
  id bigint generated always as identity primary key,
  request_id text unique,
  student_id text not null references public.students(student_id) on update cascade on delete cascade,
  teacher text not null default '',
  category text not null default '',
  unit text not null default '',
  xp integer not null default 0 check (xp >= 0),
  tokens integer not null default 0 check (tokens >= 0),
  items jsonb not null default '[]'::jsonb,
  bounty_id bigint references public.bounties(id) on delete set null,
  note text not null default '',
  seen_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists deeds_unseen on public.deeds(student_id) where seen_at is null;

create table if not exists public.bounty_claims (
  bounty_id bigint not null references public.bounties(id) on delete cascade,
  student_id text not null references public.students(student_id) on update cascade on delete cascade,
  status text not null default 'accepted' check (status in ('accepted','done')),
  accepted_at timestamptz not null default now(),
  done_at timestamptz,
  primary key (bounty_id, student_id)
);

create table if not exists public.trial_attempts (
  id bigint generated always as identity primary key,
  student_id text not null references public.students(student_id) on update cascade on delete cascade,
  bank_id text not null references public.trial_banks(id),
  question_ids bigint[] not null,
  answers jsonb,
  score integer,
  passed boolean,
  rewarded boolean not null default false,
  started_at timestamptz not null default now(),
  submitted_at timestamptz
);
create index if not exists trial_attempts_student_bank on public.trial_attempts(student_id, bank_id, submitted_at);

create table if not exists public.progression_transactions (
  id bigint generated always as identity primary key,
  request_id text,
  student_id text not null references public.students(student_id) on update cascade on delete cascade,
  action text not null,
  subject text not null default '',
  detail jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create index if not exists progression_transactions_student on public.progression_transactions(student_id, created_at desc);

-- ---------------------------------------------------------------------------
-- Lock down: service role only (the edge function), like every other table.
-- ---------------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array[
    'progression_settings','skill_defs','skill_rank_rules','technique_defs','item_defs','material_defs','recipe_defs',
    'content_arcs','content_chapters','npc_defs','content_quests','trial_banks','trial_questions','bounties',
    'player_skills','player_techniques','player_items','player_materials','player_quests','player_flags',
    'daily_counters','deeds','bounty_claims','trial_attempts','progression_transactions'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop;
end $$;
grant usage, select on all sequences in schema public to service_role;
