-- Live class raids (Lakeshore Legends World): the teacher console hosts the raid
-- and keeps a snapshot here so a reload resumes it; at the end it commits the
-- results, which apply HP through apply_hp_batch and award XP.

create table if not exists public.class_raids (
  raid_id text primary key,
  class_id text not null,
  boss_key text not null default '',
  status text not null default 'LIVE' check (status in ('LIVE', 'VICTORY', 'DEFEAT', 'ENDED')),
  state jsonb not null default '{}'::jsonb,
  outcome jsonb,
  committed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists class_raids_class_idx on public.class_raids(class_id, updated_at desc);
alter table public.class_raids enable row level security;
revoke all on public.class_raids from public, anon, authenticated;

create or replace function public.ll_raid_status(p_phase text) returns text
language sql immutable set search_path = ''
as $$
  select case upper(coalesce(p_phase, ''))
    when 'VICTORY' then 'VICTORY'
    when 'DEFEAT' then 'DEFEAT'
    when 'ENDED' then 'ENDED'
    else 'LIVE' end
$$;

-- { raidId, classId, state }
create or replace function public.api_raid_save(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_raid text := coalesce(p->>'raidId', '');
  v_class text := coalesce(p->>'classId', '');
  v_state jsonb := p->'state';
begin
  if v_raid = '' or v_class = '' or jsonb_typeof(v_state) <> 'object' then
    raise exception 'Missing raidId, classId or state';
  end if;
  insert into public.class_raids(raid_id, class_id, boss_key, status, state)
  values (v_raid, v_class, coalesce(v_state->'boss'->>'key', ''), public.ll_raid_status(v_state->>'phase'), v_state)
  on conflict (raid_id) do update
    set state = excluded.state, status = excluded.status, updated_at = now()
    -- A snapshot never overwrites a newer one (the state carries a sequence number).
    where coalesce((public.class_raids.state->>'seq')::bigint, 0) <= coalesce((excluded.state->>'seq')::bigint, 0);
  return jsonb_build_object('ok', true, 'raidId', v_raid, 'now', now());
end $$;

-- { classId } -> the class's raid still running in the last 6 hours, if any
create or replace function public.api_raid_load(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  r public.class_raids%rowtype;
begin
  select * into r from public.class_raids
    where class_id = coalesce(p->>'classId', '') and status = 'LIVE' and updated_at > now() - interval '6 hours'
    order by updated_at desc limit 1;
  if not found then return jsonb_build_object('ok', true, 'state', null); end if;
  return jsonb_build_object('ok', true, 'raidId', r.raid_id, 'state', r.state);
end $$;

-- { classId } -> the class's heroes as the game records them, so the teacher console can seat each
-- student with their true HP, attributes, skills and cards instead of trusting the student's device.
create or replace function public.api_raid_roster(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'classId', public.ll_norm_text(coalesce(p->>'classId', '')), 'now', now(),
    'heroes', coalesce(jsonb_agg(jsonb_build_object(
      'studentId', s.student_id,
      'name', coalesce(nullif(s.display_name, ''), nullif(trim(s.first_name || ' ' || s.last_name), ''), s.student_id),
      'homeroom', s.homeroom, 'guild', s.guild, 'portraitUrl', s.portrait_url,
      'hp', coalesce(ps.current_hp, 20), 'maxHp', coalesce(ps.base_hp, 20),
      'attributes', public.ll_attr_snapshot(s.student_id)->'final',
      'skills', to_jsonb(coalesce(ps.roster_skills, '{}'::text[]) || coalesce(ps.purchased_skills, '{}'::text[])),
      'inventory', coalesce(ps.inventory, '[]'::jsonb)) order by s.student_id), '[]'::jsonb))
  from public.students s left join public.player_state ps on ps.student_id = s.student_id
  where s.roster_status = 'ACTIVE' and s.homeroom = public.ll_norm_text(coalesce(p->>'classId', ''))
$$;

-- "Healing Elixir", "healing-elixir" and "healing_elixir" are the same card.
create or replace function public.ll_raid_card_key(p text) returns text
language sql immutable set search_path = ''
as $$
  select trim(both '_' from regexp_replace(lower(coalesce(p, '')), '[^a-z0-9]+', '_', 'g'))
$$;

-- { outcome: { raidId, classId, bossKey, outcome, rounds, results: [{ studentId, finalHp, xp, ... }] } }
-- HP: each hero leaves the raid with the HP they ended on. XP: as reviewed by the teacher.
-- Cards: each results[].cardsUsed entry ({ id, qty }) is taken out of the hero's inventory, matched
-- loosely ("healing_elixir" == "Healing Elixir"); a card the hero no longer holds is skipped.
-- Idempotent per raid: a second commit returns the first result.
create or replace function public.api_raid_commit(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  o jsonb := p->'outcome';
  v_raid text := coalesce(o->>'raidId', '');
  v_existing public.mutation_receipts%rowtype;
  v_entries jsonb := '[]'::jsonb;
  v_hp jsonb := null;
  r jsonb;
  v_id text;
  v_cur integer;
  v_xp integer;
  v_before integer;
  v_xp_count integer := 0;
  v_skipped jsonb := '[]'::jsonb;
  c jsonb;
  v_key text;
  v_take integer;
  v_taken integer;
  v_inv jsonb;
  v_after jsonb;
  v_item text;
  v_card_count integer := 0;
  v_result jsonb;
begin
  if v_raid = '' or jsonb_typeof(o->'results') <> 'array' then raise exception 'Missing raid outcome'; end if;

  insert into public.mutation_receipts(operation, request_id, request_fingerprint)
  values ('raid_commit', v_raid, md5((o->'results')::text))
  on conflict (operation, request_id) do nothing;
  if not found then
    select * into v_existing from public.mutation_receipts where operation = 'raid_commit' and request_id = v_raid;
    return coalesce(v_existing.result, jsonb_build_object('ok', true)) || jsonb_build_object('deduped', true);
  end if;

  for r in select value from jsonb_array_elements(o->'results') loop
    v_id := coalesce(r->>'studentId', '');
    select current_hp into v_cur from public.player_state where student_id = v_id;
    if not found then
      v_skipped := v_skipped || to_jsonb(v_id);
      continue;
    end if;
    if coalesce((r->>'finalHp')::integer, v_cur) <> v_cur then
      v_entries := v_entries || jsonb_build_array(jsonb_build_object(
        'studentId', v_id, 'delta', (r->>'finalHp')::integer - v_cur, 'note', 'Raid ' || v_raid));
    end if;
    v_xp := greatest(0, least(50, coalesce((r->>'xp')::integer, 0)));
    if v_xp > 0 then
      select xp_balance into v_before from public.player_state where student_id = v_id for update;
      update public.player_state set xp_balance = coalesce(v_before, 0) + v_xp, updated_at = now() where student_id = v_id;
      insert into public.xp_transactions(request_id, student_id, transaction_type, xp, target, points, balance_before, balance_after, note)
      values ('raid:' || v_raid || ':' || v_id, v_id, 'EARN', v_xp, 'RAID', 0, coalesce(v_before, 0), coalesce(v_before, 0) + v_xp,
        coalesce(o->>'outcome', '') || ' vs ' || coalesce(o->>'bossKey', ''));
      v_xp_count := v_xp_count + 1;
    end if;

    if jsonb_typeof(r->'cardsUsed') = 'array' then
      for c in select value from jsonb_array_elements(r->'cardsUsed') loop
        v_key := public.ll_raid_card_key(c->>'id');
        v_take := greatest(0, least(20, coalesce((c->>'qty')::integer, 1)));
        if v_key = '' or v_take = 0 then continue; end if;
        select coalesce(inventory, '[]'::jsonb) into v_inv from public.player_state where student_id = v_id for update;
        v_after := '[]'::jsonb;
        v_taken := 0;
        for v_item in select x from jsonb_array_elements_text(v_inv) x loop
          if v_taken < v_take and public.ll_raid_card_key(v_item) = v_key then v_taken := v_taken + 1;
          else v_after := v_after || to_jsonb(v_item); end if;
        end loop;
        if v_taken > 0 then
          update public.player_state set inventory = v_after, updated_at = now() where student_id = v_id;
          insert into public.inventory_transactions(request_id, student_id, transaction_type, card_key, card_name, quantity, before_inventory, after_inventory, source, note)
          values ('raid:' || v_raid || ':' || v_id || ':' || v_key, v_id, 'REMOVE', v_key, coalesce(c->>'id', v_key), v_taken, v_inv, v_after, 'RAID', 'Used in raid ' || v_raid);
          v_card_count := v_card_count + v_taken;
        end if;
      end loop;
    end if;
  end loop;

  if jsonb_array_length(v_entries) > 0 then
    v_hp := public.apply_hp_batch('raid:' || v_raid, v_raid, v_entries, 'Live raid');
  end if;

  update public.class_raids set outcome = o, committed_at = now(), status = public.ll_raid_status(o->>'outcome'), updated_at = now()
    where raid_id = v_raid;
  if not found then
    insert into public.class_raids(raid_id, class_id, boss_key, status, outcome, committed_at)
    values (v_raid, coalesce(o->>'classId', ''), coalesce(o->>'bossKey', ''), public.ll_raid_status(o->>'outcome'), o, now());
  end if;

  v_result := jsonb_build_object('ok', true, 'raidId', v_raid,
    'message', format('Recorded: HP for %s heroes, XP for %s, %s used cards removed.', jsonb_array_length(v_entries), v_xp_count, v_card_count),
    'hpChanged', jsonb_array_length(v_entries), 'xpAwarded', v_xp_count, 'cardsRemoved', v_card_count, 'skipped', v_skipped, 'hp', v_hp);
  update public.mutation_receipts set result = v_result where operation = 'raid_commit' and request_id = v_raid;
  return v_result;
end $$;

revoke all on function public.api_raid_save(jsonb) from public, anon, authenticated;
revoke all on function public.api_raid_load(jsonb) from public, anon, authenticated;
revoke all on function public.api_raid_commit(jsonb) from public, anon, authenticated;
revoke all on function public.api_raid_roster(jsonb) from public, anon, authenticated;
grant execute on function public.api_raid_roster(jsonb) to service_role;
grant execute on function public.api_raid_save(jsonb) to service_role;
grant execute on function public.api_raid_load(jsonb) to service_role;
grant execute on function public.api_raid_commit(jsonb) to service_role;
