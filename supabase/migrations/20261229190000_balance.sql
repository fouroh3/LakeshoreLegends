-- Game balance: the numbers a teacher can turn, the stats behind them, and a small, limited amount of real XP
-- for adventuring in the world. Used by the Balance page in the World repo's Teacher Studio.
--
-- Everything here is additive. The classroom dashboard keeps working as it does today.

alter table public.progression_settings
  add column if not exists raid_xp_win integer not null default 5 check (raid_xp_win between 0 and 50),
  add column if not exists raid_xp_stand integer not null default 2 check (raid_xp_stand between 0 and 50),
  add column if not exists raid_xp_fallen integer not null default 0 check (raid_xp_fallen between 0 and 50),
  add column if not exists adventure_xp_monthly integer not null default 2 check (adventure_xp_monthly between 0 and 20),
  add column if not exists adventure_points_per_xp integer not null default 40 check (adventure_points_per_xp between 5 and 1000),
  add column if not exists attributes_in_battle integer not null default 1 check (attributes_in_battle between 0 and 2),
  add column if not exists boss_edge jsonb not null default '{}'::jsonb check (jsonb_typeof(boss_edge) = 'object'),
  add column if not exists shop_price integer not null default 100 check (shop_price between 100 and 300),
  add column if not exists shop_pays integer not null default 100 check (shop_pays between 25 and 100),
  add column if not exists year_end date not null default '2027-06-25';

-- Legend Ranks were paced for about 100 XP a term. Students earn about 40 XP in a year, so a typical student
-- would have stopped at rank 4 of 20 and never met a second technique. Nobody has a world account yet.
alter table public.progression_settings alter column renown_multiplier set default 1.0;
update public.progression_settings set renown_multiplier = 1.0 where id and renown_multiplier = 2.5;

create table if not exists public.balance_audit (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  actor text not null default '',
  note text not null default '',
  changes jsonb not null
);
alter table public.balance_audit enable row level security;
revoke all on public.balance_audit from anon, authenticated;
grant all on public.balance_audit to service_role;

create index if not exists xp_transactions_student_target_idx on public.xp_transactions(student_id, target);

-- Where a piece of XP came from. Older awards were typed in by hand, so the note decides.
create or replace function public.ll_xp_source(p_target text, p_note text) returns text
language sql immutable set search_path = ''
as $$
  select case
    when p_target = 'RAID' then 'battles'
    when p_target = 'ADVENTURE' then 'adventure'
    when p_target = 'TRIAL' then 'trials'
    when p_note ~* '(quest|boss|battle|armoury|armory)' then 'battles'
    else 'classwork' end
$$;

-- ---------------------------------------------------------------------------
-- Adventure XP: points earned in the world (quests, jobs, fights) turn into real XP, up to a monthly limit.
-- The points come from the student's own device, so the limit is what keeps this fair.
-- ---------------------------------------------------------------------------
create or replace function public.ll_grant_adventure_xp(p_student_id text) returns integer
language plpgsql security definer set search_path = ''
as $$
declare s public.progression_settings%rowtype; v_points numeric; v_due integer; v_month integer; v_give integer; v_before integer;
begin
  select * into s from public.progression_settings where id;
  if s.adventure_xp_monthly <= 0 then return 0; end if;
  select public.ll_num(state->>'xp', 0) into v_points from public.player_world_state where student_id = p_student_id;
  if coalesce(v_points, 0) < s.adventure_points_per_xp then return 0; end if;
  select xp_balance into v_before from public.player_state where student_id = p_student_id for update;
  if not found then return 0; end if;
  select coalesce(sum(xp), 0),
         coalesce(sum(xp) filter (where (created_at at time zone 'America/Edmonton') >= date_trunc('month', now() at time zone 'America/Edmonton')), 0)
    into v_due, v_month from public.xp_transactions where student_id = p_student_id and target = 'ADVENTURE' and transaction_type = 'EARN';
  v_due := floor(v_points / s.adventure_points_per_xp)::integer - v_due;
  v_give := least(v_due, s.adventure_xp_monthly - v_month);
  if v_give <= 0 then return 0; end if;
  update public.player_state set xp_balance = coalesce(v_before, 0) + v_give, updated_at = now() where student_id = p_student_id;
  insert into public.xp_transactions(student_id, transaction_type, xp, target, points, balance_before, balance_after, note, window_label)
    values (p_student_id, 'EARN', v_give, 'ADVENTURE', 0, coalesce(v_before, 0), coalesce(v_before, 0) + v_give, 'Adventures in the world', 'World');
  return v_give;
end $$;

create or replace function public.ll_world_state_adventure_trg() returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  -- A save must never fail because of the reward.
  begin
    perform public.ll_grant_adventure_xp(new.student_id);
  exception when others then raise warning 'adventure xp for % failed: %', new.student_id, sqlerrm;
  end;
  return null;
end $$;
drop trigger if exists player_world_state_adventure_ins on public.player_world_state;
create trigger player_world_state_adventure_ins after insert on public.player_world_state
  for each row when (new.updated_by = 'student') execute function public.ll_world_state_adventure_trg();
drop trigger if exists player_world_state_adventure_upd on public.player_world_state;
create trigger player_world_state_adventure_upd after update on public.player_world_state
  for each row when (new.updated_by = 'student' and (new.state->'xp') is distinct from (old.state->'xp')) execute function public.ll_world_state_adventure_trg();

-- ---------------------------------------------------------------------------
-- Rules every game client may read. No names, no student data, no store PIN.
-- ---------------------------------------------------------------------------
create or replace function public.api_game_rules() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true,
    'xpPerPoint', st.xp_per_point, 'maxPoints', st.max_points_per_open, 'shrineOpen', not st.store_locked,
    'renownMultiplier', s.renown_multiplier, 'practiceCap', s.daily_practice_cap,
    'raidXp', jsonb_build_object('win', s.raid_xp_win, 'stand', s.raid_xp_stand, 'fallen', s.raid_xp_fallen),
    'adventureXpMonthly', s.adventure_xp_monthly, 'adventurePointsPerXp', s.adventure_points_per_xp,
    'attributesInBattle', s.attributes_in_battle, 'bossEdge', s.boss_edge,
    'shopPrice', s.shop_price, 'shopPays', s.shop_pays, 'yearEnd', s.year_end)
  from public.progression_settings s, public.store_settings st where s.id and st.id
$$;

-- ---------------------------------------------------------------------------
-- Teacher: the numbers behind the game
-- ---------------------------------------------------------------------------
create or replace function public.api_admin_balance(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$
  with active as (select * from public.students where roster_status = 'ACTIVE'),
  earned as (
    select t.student_id, sum(t.xp) as xp,
      sum(t.xp) filter (where public.ll_xp_source(t.target, t.note) = 'classwork') as classwork,
      sum(t.xp) filter (where public.ll_xp_source(t.target, t.note) = 'battles') as battles,
      sum(t.xp) filter (where public.ll_xp_source(t.target, t.note) in ('adventure', 'trials')) as play
    from public.xp_transactions t join active a on a.student_id = t.student_id
    where t.transaction_type <> 'SPEND' and t.xp > 0 group by 1),
  months as (
    select to_char(t.created_at at time zone 'America/Edmonton', 'YYYY-MM') as month, a.homeroom, public.ll_xp_source(t.target, t.note) as source,
      sum(t.xp) as xp, count(distinct t.student_id) as students
    from public.xp_transactions t join active a on a.student_id = t.student_id
    where t.transaction_type <> 'SPEND' and t.xp > 0 group by 1, 2, 3)
  select jsonb_build_object('ok', true, 'now', now(), 'settings', public.api_game_rules() - 'ok',
    'students', coalesce((select jsonb_agg(jsonb_build_object(
      'studentId', a.student_id, 'name', coalesce(nullif(a.display_name, ''), nullif(trim(a.first_name || ' ' || a.last_name), ''), a.student_id),
      'homeroom', a.homeroom, 'guild', a.guild, 'hasAccount', ac.student_id is not null,
      'xp', coalesce(ps.xp_balance, 0), 'earned', coalesce(e.xp, 0), 'classwork', coalesce(e.classwork, 0), 'battles', coalesce(e.battles, 0), 'play', coalesce(e.play, 0),
      'tokens', coalesce(ps.skill_tokens, 0), 'hp', coalesce(ps.current_hp, 20), 'maxHp', coalesce(ps.base_hp, 20),
      'attributes', public.ll_attr_snapshot(a.student_id)->'final',
      'skills', (select count(*) from public.player_skills k where k.student_id = a.student_id),
      'cards', coalesce(jsonb_array_length(ps.inventory), 0),
      'renown', coalesce(e.xp, 0) + coalesce(ps.renown_bonus, 0),
      'coins', public.ll_num(w.state->>'coins', 0), 'points', public.ll_num(w.state->>'xp', 0), 'lastPlayed', w.updated_at) order by a.homeroom, a.last_name, a.first_name)
      from active a left join public.player_state ps on ps.student_id = a.student_id
        left join earned e on e.student_id = a.student_id
        left join public.student_accounts ac on ac.student_id = a.student_id
        left join public.player_world_state w on w.student_id = a.student_id), '[]'::jsonb),
    'months', coalesce((select jsonb_agg(to_jsonb(m) order by m.month, m.homeroom, m.source) from months m), '[]'::jsonb),
    'battles', coalesce((select jsonb_agg(jsonb_build_object('bossKey', r.boss_key, 'classId', r.class_id, 'outcome', r.status, 'at', r.committed_at) order by r.committed_at desc)
      from (select * from public.class_raids where committed_at is not null order by committed_at desc limit 40) r), '[]'::jsonb),
    'changes', coalesce((select jsonb_agg(jsonb_build_object('at', c.at, 'actor', c.actor, 'note', c.note, 'changes', c.changes) order by c.at desc)
      from (select * from public.balance_audit order by at desc limit 20) c), '[]'::jsonb))
$$;

-- { changes: { xpPerPoint: 6, ... }, note } Only the numbers sent are changed; anything out of range is refused.
create or replace function public.api_admin_save_balance(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  c jsonb := coalesce(p->'changes', '{}'::jsonb); v_before jsonb := public.api_game_rules() - 'ok'; v_after jsonb; v_key text; v_val jsonb; v_diff jsonb := '{}'; v_n numeric;
  v_lo numeric; v_hi numeric;
begin
  if jsonb_typeof(c) <> 'object' or c = '{}'::jsonb then raise exception 'Nothing to change.'; end if;
  for v_key, v_val in select * from jsonb_each(c) loop
    if v_key = 'shrineOpen' then
      if jsonb_typeof(v_val) <> 'boolean' then raise exception 'shrineOpen must be on or off.'; end if; continue;
    elsif v_key = 'yearEnd' then
      perform (v_val #>> '{}')::date; continue;
    elsif v_key = 'raidXp' then
      if jsonb_typeof(v_val) <> 'object' or exists (select 1 from jsonb_each(v_val) x where x.key not in ('win', 'stand', 'fallen') or jsonb_typeof(x.value) <> 'number'
        or (x.value #>> '{}')::numeric not between 0 and 50) then raise exception 'Battle XP must be 0 to 50.'; end if; continue;
    elsif v_key = 'bossEdge' then
      if jsonb_typeof(v_val) <> 'object' or exists (select 1 from jsonb_each(v_val) x where x.key !~ '^[A-Z_]{3,40}$' or jsonb_typeof(x.value) <> 'number'
        or (x.value #>> '{}')::numeric not in (-1, 0, 1)) then raise exception 'A boss can be gentle, normal or fierce.'; end if; continue;
    end if;
    select lo, hi into v_lo, v_hi from (values ('xpPerPoint', 1, 50), ('maxPoints', 1, 99), ('renownMultiplier', 0.2, 10), ('practiceCap', 0, 500), ('adventureXpMonthly', 0, 20),
      ('adventurePointsPerXp', 5, 1000), ('attributesInBattle', 0, 2), ('shopPrice', 100, 300), ('shopPays', 25, 100)) r(k, lo, hi) where k = v_key;
    if not found then raise exception 'Unknown setting: %', v_key; end if;
    if jsonb_typeof(v_val) <> 'number' then raise exception '% must be a number.', v_key; end if;
    v_n := (v_val #>> '{}')::numeric;
    if v_n < v_lo or v_n > v_hi then raise exception '% must be between % and %.', v_key, v_lo, v_hi; end if;
  end loop;
  update public.progression_settings set
    renown_multiplier = coalesce((c->>'renownMultiplier')::numeric, renown_multiplier),
    daily_practice_cap = coalesce((c->>'practiceCap')::numeric::integer, daily_practice_cap),
    raid_xp_win = coalesce((c->'raidXp'->>'win')::numeric::integer, raid_xp_win),
    raid_xp_stand = coalesce((c->'raidXp'->>'stand')::numeric::integer, raid_xp_stand),
    raid_xp_fallen = coalesce((c->'raidXp'->>'fallen')::numeric::integer, raid_xp_fallen),
    adventure_xp_monthly = coalesce((c->>'adventureXpMonthly')::numeric::integer, adventure_xp_monthly),
    adventure_points_per_xp = coalesce((c->>'adventurePointsPerXp')::numeric::integer, adventure_points_per_xp),
    attributes_in_battle = coalesce((c->>'attributesInBattle')::numeric::integer, attributes_in_battle),
    boss_edge = boss_edge || coalesce(c->'bossEdge', '{}'::jsonb),
    shop_price = coalesce((c->>'shopPrice')::numeric::integer, shop_price),
    shop_pays = coalesce((c->>'shopPays')::numeric::integer, shop_pays),
    year_end = coalesce((c->>'yearEnd')::date, year_end), updated_at = now() where id;
  if c ?| array['xpPerPoint', 'maxPoints', 'shrineOpen'] then
    -- The dashboard's store reads the same row; a new nonce makes a checkout started under the old price ask again.
    update public.store_settings set xp_per_point = coalesce((c->>'xpPerPoint')::numeric::integer, xp_per_point),
      max_points_per_open = coalesce((c->>'maxPoints')::numeric::integer, max_points_per_open),
      store_locked = coalesce(not (c->>'shrineOpen')::boolean, store_locked),
      open_nonce = replace(gen_random_uuid()::text, '-', ''), updated_at = now() where id;
  end if;
  v_after := public.api_game_rules() - 'ok';
  select coalesce(jsonb_object_agg(k, jsonb_build_object('from', v_before->k, 'to', v_after->k)), '{}'::jsonb) into v_diff
    from jsonb_object_keys(v_after) k where v_before->k is distinct from v_after->k;
  if v_diff <> '{}'::jsonb then
    insert into public.balance_audit(actor, note, changes) values (coalesce(p->>'actor', ''), left(coalesce(p->>'note', ''), 300), v_diff);
  end if;
  return jsonb_build_object('ok', true, 'settings', v_after, 'changed', v_diff);
end $$;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('ll_xp_source', 'll_grant_adventure_xp', 'll_world_state_adventure_trg', 'api_game_rules', 'api_admin_balance', 'api_admin_save_balance') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
