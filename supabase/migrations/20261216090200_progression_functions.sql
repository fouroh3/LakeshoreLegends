-- Progression functions: legacy mirroring, Renown and Legend Rank, skill
-- ranks, practice, techniques, equipment, Deeds and Trials.
-- All student-facing functions take one jsonb argument and are executable by
-- service_role only (the game-api edge function), like the existing api_* set.

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
create or replace function public.ll_guild_id(g text) returns text
language sql immutable set search_path = ''
as $$ select case lower(trim(coalesce(g, ''))) when 'blades' then 'blades' when 'shadows' then 'shadows'
  when 'guardians' then 'guardians' when 'scholars' then 'scholars' when 'scouts' then 'scouts'
  when 'diplomats' then 'diplomats' else '' end $$;

create or replace function public.ll_item_id(p_key text) returns text
language sql stable security definer set search_path = ''
as $$ select coalesce((select id from public.item_defs where id = trim(p_key)),
                      (select id from public.item_defs where lower(name) = lower(trim(p_key)))) $$;

create or replace function public.ll_renown(p_student_id text) returns integer
language sql stable security definer set search_path = ''
as $$
  select (coalesce((select sum(xp) from public.xp_transactions where student_id = p_student_id and transaction_type <> 'SPEND' and xp > 0), 0)
        + coalesce((select renown_bonus from public.player_state where student_id = p_student_id), 0))::integer
$$;

-- Legend Rank n needs multiplier * n * (n - 1) Renown; ranks 1 to 20.
create or replace function public.ll_legend_rank(p_renown integer) returns integer
language sql stable security definer set search_path = ''
as $$
  select coalesce(max(n), 1)::integer from generate_series(1, 20) n
  where round((select renown_multiplier from public.progression_settings where id) * n * (n - 1)) <= greatest(p_renown, 0)
$$;

-- Idempotency: returns the stored result when this request already ran.
create or replace function public.ll_receipt_begin(p_op text, p_request text, p_fp text) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v public.mutation_receipts%rowtype;
begin
  if coalesce(p_request, '') = '' then return null; end if;
  insert into public.mutation_receipts(operation, request_id, request_fingerprint) values (p_op, p_request, p_fp)
    on conflict (operation, request_id) do nothing;
  if found then return null; end if;
  select * into v from public.mutation_receipts where operation = p_op and request_id = p_request;
  if v.request_fingerprint <> p_fp then raise exception 'Request ID was already used for a different request.'; end if;
  return coalesce(v.result, jsonb_build_object('ok', true)) || jsonb_build_object('deduped', true);
end $$;

create or replace function public.ll_receipt_end(p_op text, p_request text, p_result jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
begin
  if coalesce(p_request, '') <> '' then
    update public.mutation_receipts set result = p_result where operation = p_op and request_id = p_request;
  end if;
  return p_result;
end $$;

create or replace function public.ll_active_player(p_student_id text) returns public.player_state
language plpgsql security definer set search_path = ''
as $$
declare ps public.player_state%rowtype;
begin
  if coalesce(p_student_id, '') = '' then raise exception 'Missing studentId.'; end if;
  insert into public.player_state(student_id)
    select student_id from public.students where student_id = p_student_id and roster_status = 'ACTIVE'
    on conflict (student_id) do nothing;
  select ps_.* into ps from public.player_state ps_ join public.students s on s.student_id = ps_.student_id and s.roster_status = 'ACTIVE'
    where ps_.student_id = p_student_id for update of ps_;
  if not found then raise exception 'Active student not found: %', p_student_id; end if;
  return ps;
end $$;

-- ---------------------------------------------------------------------------
-- Legacy mirroring: the dashboard's arrays stay the write path for "which
-- skills / items a student has"; these keep player_skills and player_items equal.
-- ---------------------------------------------------------------------------
create or replace function public.ll_sync_player_skills(p_student_id text) returns void
language plpgsql security definer set search_path = ''
as $$
declare v_wanted text[]; v_sig text;
begin
  select coalesce(array_agg(distinct d.id), '{}') into v_wanted
  from public.player_state ps, unnest(ps.roster_skills || ps.purchased_skills) x
  join public.skill_defs d on d.id = public.ll_skill_id(x)
  where ps.student_id = p_student_id;

  select d.id into v_sig from public.students s join public.skill_defs d on d.signature_guild = public.ll_guild_id(s.guild)
    where s.student_id = p_student_id;
  if v_sig is not null and not (v_sig = any (v_wanted)) then v_wanted := v_wanted || v_sig; end if;

  delete from public.player_skills where student_id = p_student_id and not (skill_id = any (v_wanted));
  insert into public.player_skills(student_id, skill_id, rank, source)
    select p_student_id, w, 1, case when w = v_sig then 'guild' else 'legacy' end from unnest(v_wanted) w
    on conflict (student_id, skill_id) do nothing;
end $$;

create or replace function public.ll_sync_player_items(p_student_id text) returns void
language plpgsql security definer set search_path = ''
as $$
begin
  with counts as (
    select x as item_key, count(*)::integer as qty
    from public.player_state ps, jsonb_array_elements_text(coalesce(ps.inventory, '[]'::jsonb)) x
    where ps.student_id = p_student_id and trim(x) <> '' group by x)
  insert into public.player_items(student_id, item_key, item_id, qty, slot, acquired_from)
    select p_student_id, c.item_key, public.ll_item_id(c.item_key), c.qty,
           case when d.slot = 'fate' then 'fate' end, 'legacy'
    from counts c left join public.item_defs d on d.id = public.ll_item_id(c.item_key)
    on conflict (student_id, item_key) do update set qty = excluded.qty, item_id = excluded.item_id, updated_at = now()
      where public.player_items.qty is distinct from excluded.qty or public.player_items.item_id is distinct from excluded.item_id;

  delete from public.player_items pi where pi.student_id = p_student_id and not exists (
    select 1 from public.player_state ps, jsonb_array_elements_text(coalesce(ps.inventory, '[]'::jsonb)) x
    where ps.student_id = p_student_id and x = pi.item_key);
end $$;

create or replace function public.ll_player_state_sync_trg() returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if tg_op = 'INSERT' or new.roster_skills is distinct from old.roster_skills or new.purchased_skills is distinct from old.purchased_skills then
    perform public.ll_sync_player_skills(new.student_id);
  end if;
  if tg_op = 'INSERT' or new.inventory is distinct from old.inventory then
    perform public.ll_sync_player_items(new.student_id);
  end if;
  return null;
end $$;

drop trigger if exists player_state_progression_sync on public.player_state;
create trigger player_state_progression_sync after insert or update of roster_skills, purchased_skills, inventory
  on public.player_state for each row execute function public.ll_player_state_sync_trg();

create or replace function public.ll_students_guild_sync_trg() returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if exists (select 1 from public.player_state where student_id = new.student_id) then
    perform public.ll_sync_player_skills(new.student_id);
  end if;
  return null;
end $$;

drop trigger if exists students_guild_progression_sync on public.students;
create trigger students_guild_progression_sync after update of guild on public.students
  for each row when (old.guild is distinct from new.guild) execute function public.ll_students_guild_sync_trg();

-- Add or remove inventory through the legacy array so both apps stay in step.
create or replace function public.ll_inventory_change(p_student_id text, p_key text, p_delta integer, p_source text, p_note text) returns void
language plpgsql security definer set search_path = ''
as $$
declare v_before jsonb; v_after jsonb; v_remaining integer; v_item text; i integer;
begin
  select coalesce(inventory, '[]'::jsonb) into v_before from public.player_state where student_id = p_student_id for update;
  v_after := v_before;
  if p_delta > 0 then
    for i in 1..p_delta loop v_after := v_after || to_jsonb(p_key); end loop;
  elsif p_delta < 0 then
    if (select count(*) from jsonb_array_elements_text(v_before) x where x = p_key) < -p_delta then
      raise exception 'Not enough % to use.', p_key;
    end if;
    v_remaining := -p_delta; v_after := '[]'::jsonb;
    for v_item in select x from jsonb_array_elements_text(v_before) x loop
      if v_remaining > 0 and v_item = p_key then v_remaining := v_remaining - 1; else v_after := v_after || to_jsonb(v_item); end if;
    end loop;
  else
    return;
  end if;
  update public.player_state set inventory = v_after, updated_at = now() where student_id = p_student_id;
  insert into public.inventory_transactions(student_id, transaction_type, card_key, card_name, quantity, before_inventory, after_inventory, source, note)
    values (p_student_id, case when p_delta > 0 then 'GIVE' else 'REMOVE' end, p_key,
            coalesce((select name from public.item_defs where id = public.ll_item_id(p_key)), p_key), abs(p_delta), v_before, v_after, p_source, p_note);
end $$;

-- Practice, capped per student per day (in the school's time zone).
create or replace function public.ll_grant_practice(p_student_id text, p_skill_id text, p_amount integer, p_source text) returns integer
language plpgsql security definer set search_path = ''
as $$
declare v_day date := (now() at time zone 'America/Edmonton')::date; v_cap integer; v_used integer; v_give integer;
begin
  if p_amount <= 0 then return 0; end if;
  if not exists (select 1 from public.player_skills where student_id = p_student_id and skill_id = p_skill_id) then return 0; end if;
  select daily_practice_cap into v_cap from public.progression_settings where id;
  insert into public.daily_counters(student_id, day) values (p_student_id, v_day) on conflict do nothing;
  select practice_earned into v_used from public.daily_counters where student_id = p_student_id and day = v_day for update;
  v_give := least(p_amount, greatest(0, v_cap - v_used));
  if v_give = 0 then return 0; end if;
  update public.daily_counters set practice_earned = practice_earned + v_give where student_id = p_student_id and day = v_day;
  update public.player_skills set practice = practice + v_give, updated_at = now() where student_id = p_student_id and skill_id = p_skill_id;
  insert into public.progression_transactions(student_id, action, subject, detail)
    values (p_student_id, 'PRACTICE', p_skill_id, jsonb_build_object('amount', v_give, 'source', p_source));
  return v_give;
end $$;

-- ---------------------------------------------------------------------------
-- Read: everything the world needs about one hero's progression
-- ---------------------------------------------------------------------------
create or replace function public.api_progression_state(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_renown integer; v_rank integer; ps public.player_state%rowtype;
  v_mult numeric;
begin
  if v_id = '' then raise exception 'Missing studentId.'; end if;
  select * into ps from public.player_state where student_id = v_id;
  if not found then raise exception 'Student not found: %', v_id; end if;
  select renown_multiplier into v_mult from public.progression_settings where id;
  v_renown := public.ll_renown(v_id);
  v_rank := public.ll_legend_rank(v_renown);
  return jsonb_build_object('ok', true, 'studentId', v_id,
    'xp', ps.xp_balance, 'skillTokens', ps.skill_tokens, 'renown', v_renown, 'legendRank', v_rank,
    'nextRankRenown', case when v_rank < 20 then round(v_mult * (v_rank + 1) * v_rank)::int end,
    'title', ps.title,
    'skills', coalesce((select jsonb_object_agg(skill_id, jsonb_build_object('rank', rank, 'practice', practice)) from public.player_skills where student_id = v_id), '{}'::jsonb),
    'techniques', coalesce((select jsonb_object_agg(tier::text, technique_id) from public.player_techniques where student_id = v_id), '{}'::jsonb),
    'items', coalesce((select jsonb_agg(jsonb_build_object('itemKey', item_key, 'itemId', item_id, 'qty', qty, 'slot', slot, 'upgradeLevel', upgrade_level) order by item_key)
                       from public.player_items where student_id = v_id), '[]'::jsonb),
    'materials', coalesce((select jsonb_object_agg(material_id, qty) from public.player_materials where student_id = v_id and qty > 0), '{}'::jsonb),
    'unseenDeeds', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'category', category, 'unit', unit, 'xp', xp, 'tokens', tokens, 'items', items, 'note', note, 'at', created_at) order by created_at)
                       from public.deeds where student_id = v_id and seen_at is null), '[]'::jsonb),
    'now', now());
end $$;

-- ---------------------------------------------------------------------------
-- Skills
-- ---------------------------------------------------------------------------
create or replace function public.api_rank_up_skill(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', ''));
  v_skill text := public.ll_skill_id(coalesce(p->>'skillId', ''));
  v_request text := public.ll_norm_text(coalesce(p->>'requestId', ''));
  v_dedup jsonb; ps public.player_state%rowtype; d public.skill_defs%rowtype; cur public.player_skills%rowtype;
  v_target smallint; rule public.skill_rank_rules%rowtype; v_cost integer; v_rank integer; v_sig boolean; v_result jsonb;
begin
  v_dedup := public.ll_receipt_begin('rank_up_skill', v_request, md5(v_id || '|' || v_skill));
  if v_dedup is not null then return v_dedup; end if;
  ps := public.ll_active_player(v_id);
  select * into d from public.skill_defs where id = v_skill;
  if not found then raise exception 'Unknown skill: %', p->>'skillId'; end if;
  select * into cur from public.player_skills where student_id = v_id and skill_id = v_skill for update;
  v_target := coalesce(cur.rank, 0) + 1;
  if v_target > 4 then raise exception '% is already at Master rank.', d.name; end if;
  select * into rule from public.skill_rank_rules where rank = v_target;
  v_sig := d.signature_guild <> '' and d.signature_guild = (select public.ll_guild_id(guild) from public.students where student_id = v_id);
  v_cost := greatest(0, rule.token_cost - case when v_sig then 1 else 0 end);
  v_rank := public.ll_legend_rank(public.ll_renown(v_id));
  if coalesce(cur.practice, 0) < rule.practice_required then
    raise exception 'Needs % practice in % (has %).', rule.practice_required, d.name, coalesce(cur.practice, 0);
  end if;
  if v_rank < rule.min_legend_rank then raise exception 'Needs Legend Rank % (is %).', rule.min_legend_rank, v_rank; end if;
  if rule.needs_mastery_quest and not exists (
      select 1 from public.player_quests pq join public.content_quests q on q.id = pq.quest_id
      where pq.student_id = v_id and pq.status = 'complete' and q.kind = 'mastery' and q.requires @> jsonb_build_object('skill', v_skill)) then
    raise exception 'Complete the % mastery quest first.', d.name;
  end if;
  if ps.skill_tokens < v_cost then raise exception 'Needs % Skill Tokens (has %).', v_cost, ps.skill_tokens; end if;

  update public.player_state set skill_tokens = skill_tokens - v_cost, updated_at = now() where student_id = v_id;
  insert into public.skill_transactions(request_id, student_id, transaction_type, skill_id, skill_name, tokens, before_tokens, after_tokens, source, note)
    values (nullif(v_request, ''), v_id, 'SPEND', v_skill, d.name, v_cost, ps.skill_tokens, ps.skill_tokens - v_cost, 'WORLD', 'Rank ' || v_target);
  if v_target = 1 then
    -- Learning a new skill goes through the legacy array so the dashboard sees it; the trigger creates the row.
    update public.player_state set purchased_skills = purchased_skills || d.name where student_id = v_id;
    update public.player_skills set source = 'world' where student_id = v_id and skill_id = v_skill;
  else
    update public.player_skills set rank = v_target, updated_at = now() where student_id = v_id and skill_id = v_skill;
  end if;
  insert into public.progression_transactions(request_id, student_id, action, subject, detail)
    values (nullif(v_request, ''), v_id, 'RANK_UP', v_skill, jsonb_build_object('rank', v_target, 'tokens', v_cost));
  v_result := jsonb_build_object('ok', true, 'skillId', v_skill, 'rank', v_target, 'tokensSpent', v_cost, 'skillTokens', ps.skill_tokens - v_cost);
  return public.ll_receipt_end('rank_up_skill', v_request, v_result);
end $$;

-- Practice from using a skill at a world gate (first time per gate only).
create or replace function public.api_use_skill_gate(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_skill text := public.ll_skill_id(coalesce(p->>'skillId', ''));
  v_gate text := public.ll_norm_text(coalesce(p->>'gateId', '')); v_rank integer := coalesce((p->>'rank')::int, 1); v_given integer := 0;
begin
  perform public.ll_active_player(v_id);
  if v_gate = '' then raise exception 'Missing gateId.'; end if;
  if not exists (select 1 from public.player_skills where student_id = v_id and skill_id = v_skill and rank >= v_rank) then
    return jsonb_build_object('ok', true, 'passed', false);
  end if;
  insert into public.player_flags(student_id, flag) values (v_id, 'gate:' || v_gate) on conflict do nothing;
  if found then v_given := public.ll_grant_practice(v_id, v_skill, 1, 'gate:' || v_gate); end if;
  return jsonb_build_object('ok', true, 'passed', true, 'practice', v_given);
end $$;

-- ---------------------------------------------------------------------------
-- Guild techniques (one per tier; choosing again swaps for a small fee)
-- ---------------------------------------------------------------------------
create or replace function public.api_unlock_technique(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_tech text := public.ll_norm_text(coalesce(p->>'techniqueId', ''));
  v_request text := public.ll_norm_text(coalesce(p->>'requestId', '')); v_dedup jsonb; ps public.player_state%rowtype;
  t public.technique_defs%rowtype; v_guild text; v_existing text; v_cost integer; v_rank integer; v_result jsonb;
begin
  v_dedup := public.ll_receipt_begin('unlock_technique', v_request, md5(v_id || '|' || v_tech));
  if v_dedup is not null then return v_dedup; end if;
  ps := public.ll_active_player(v_id);
  select * into t from public.technique_defs where id = v_tech;
  if not found then raise exception 'Unknown technique: %', v_tech; end if;
  select public.ll_guild_id(guild) into v_guild from public.students where student_id = v_id;
  if t.guild <> v_guild then raise exception 'That technique belongs to another guild.'; end if;
  select technique_id into v_existing from public.player_techniques where student_id = v_id and tier = t.tier for update;
  if v_existing = v_tech then raise exception 'Already chosen.'; end if;
  v_rank := public.ll_legend_rank(public.ll_renown(v_id));
  if v_existing is null then
    if v_rank < t.min_legend_rank then raise exception 'Needs Legend Rank % (is %).', t.min_legend_rank, v_rank; end if;
    if t.needs_signature_rank > 0 and not exists (
        select 1 from public.player_skills ps2 join public.skill_defs d on d.id = ps2.skill_id
        where ps2.student_id = v_id and d.signature_guild = v_guild and ps2.rank >= t.needs_signature_rank) then
      raise exception 'Needs your guild skill at rank %.', t.needs_signature_rank;
    end if;
    v_cost := t.token_cost;
  else
    select technique_swap_cost into v_cost from public.progression_settings where id;
  end if;
  if ps.skill_tokens < v_cost then raise exception 'Needs % Skill Tokens (has %).', v_cost, ps.skill_tokens; end if;
  update public.player_state set skill_tokens = skill_tokens - v_cost, updated_at = now() where student_id = v_id;
  insert into public.skill_transactions(request_id, student_id, transaction_type, skill_id, skill_name, tokens, before_tokens, after_tokens, source, note)
    values (nullif(v_request, ''), v_id, 'SPEND', v_tech, t.name, v_cost, ps.skill_tokens, ps.skill_tokens - v_cost, 'WORLD',
            case when v_existing is null then 'Technique' else 'Technique swap from ' || v_existing end);
  insert into public.player_techniques(student_id, tier, technique_id) values (v_id, t.tier, v_tech)
    on conflict (student_id, tier) do update set technique_id = excluded.technique_id, unlocked_at = now();
  insert into public.progression_transactions(request_id, student_id, action, subject, detail)
    values (nullif(v_request, ''), v_id, case when v_existing is null then 'TECHNIQUE' else 'TECHNIQUE_SWAP' end, v_tech,
            jsonb_build_object('tier', t.tier, 'tokens', v_cost, 'replaced', v_existing));
  v_result := jsonb_build_object('ok', true, 'techniqueId', v_tech, 'tier', t.tier, 'tokensSpent', v_cost, 'skillTokens', ps.skill_tokens - v_cost);
  return public.ll_receipt_end('unlock_technique', v_request, v_result);
end $$;

-- ---------------------------------------------------------------------------
-- Equipment
-- ---------------------------------------------------------------------------
create or replace function public.api_equip_item(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_key text := public.ll_norm_text(coalesce(p->>'itemKey', ''));
  v_slot text := nullif(lower(public.ll_norm_text(coalesce(p->>'slot', ''))), ''); it public.player_items%rowtype; d public.item_defs%rowtype;
begin
  perform public.ll_active_player(v_id);
  select * into it from public.player_items where student_id = v_id and item_key = v_key for update;
  if not found then raise exception 'You do not have that item.'; end if;
  if it.slot = 'fate' then raise exception 'Fate cards cannot be moved; they must be cleansed.'; end if;
  if v_slot is null then
    update public.player_items set slot = null, updated_at = now() where student_id = v_id and item_key = v_key;
    return jsonb_build_object('ok', true, 'itemKey', v_key, 'slot', null);
  end if;
  select * into d from public.item_defs where id = it.item_id;
  if not found then raise exception 'That item cannot be equipped.'; end if;
  if not ((d.slot = 'weapon' and v_slot = 'weapon') or (d.slot = 'armour' and v_slot = 'armour')
       or (d.slot = 'relic' and v_slot in ('relic1','relic2')) or (d.slot = 'belt' and v_slot in ('belt1','belt2','belt3'))) then
    raise exception '% does not go in the % slot.', d.name, v_slot;
  end if;
  update public.player_items set slot = null, updated_at = now() where student_id = v_id and slot = v_slot and item_key <> v_key;
  update public.player_items set slot = v_slot, updated_at = now() where student_id = v_id and item_key = v_key;
  return jsonb_build_object('ok', true, 'itemKey', v_key, 'slot', v_slot);
end $$;

-- ---------------------------------------------------------------------------
-- Deeds: teacher-recorded effort, arriving in the world as a sealed scroll
-- ---------------------------------------------------------------------------
create or replace function public.api_teacher_award_deed(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_ids text[]; v_xp integer := greatest(0, floor(public.ll_num(p->>'xp', 0))::int); v_tokens integer := greatest(0, floor(public.ll_num(p->>'tokens', 0))::int);
  v_items jsonb := coalesce(p->'items', '[]'::jsonb); v_category text := public.ll_norm_text(coalesce(p->>'category', ''));
  v_unit text := public.ll_norm_text(coalesce(p->>'unit', '')); v_note text := public.ll_norm_text(coalesce(p->>'note', ''));
  v_teacher text := public.ll_norm_text(coalesce(p->>'teacher', '')); v_bounty bigint := nullif(p->>'bountyId', '')::bigint;
  v_request text := public.ll_norm_text(coalesce(p->>'requestId', '')); v_dedup jsonb; r record; v_item text; v_count integer := 0; v_result jsonb;
begin
  select array(select distinct public.ll_norm_id(x) from jsonb_array_elements_text(coalesce(p->'studentIds', '[]'::jsonb)) x
               where public.ll_norm_id(x) <> '' order by 1) into v_ids;
  if cardinality(v_ids) = 0 then raise exception 'No students selected.'; end if;
  if v_xp = 0 and v_tokens = 0 and jsonb_array_length(v_items) = 0 then raise exception 'A deed needs XP, tokens or an item.'; end if;
  if v_note = '' and v_category = '' then raise exception 'Say what the deed was for.'; end if;
  v_dedup := public.ll_receipt_begin('award_deed', v_request, md5(array_to_string(v_ids, ',') || '|' || v_xp || '|' || v_tokens || '|' || v_items::text));
  if v_dedup is not null then return v_dedup; end if;

  for r in select ps.* from public.player_state ps join public.students s on s.student_id = ps.student_id and s.roster_status = 'ACTIVE'
           where ps.student_id = any (v_ids) order by ps.student_id for update of ps loop
    if v_xp > 0 then
      update public.player_state set xp_balance = xp_balance + v_xp, updated_at = now() where student_id = r.student_id;
      insert into public.xp_transactions(student_id, transaction_type, xp, target, points, balance_before, balance_after, note, window_label)
        values (r.student_id, 'EARN', v_xp, 'DEED', 0, r.xp_balance, r.xp_balance + v_xp, coalesce(nullif(v_note, ''), v_category), 'Deed');
    end if;
    if v_tokens > 0 then
      update public.player_state set skill_tokens = skill_tokens + v_tokens, updated_at = now() where student_id = r.student_id;
      insert into public.skill_transactions(student_id, transaction_type, tokens, before_tokens, after_tokens, source, note)
        values (r.student_id, 'EARN', v_tokens, r.skill_tokens, r.skill_tokens + v_tokens, 'DEED', coalesce(nullif(v_note, ''), v_category));
    end if;
    for v_item in select x from jsonb_array_elements_text(v_items) x loop
      if public.ll_item_id(v_item) is null then raise exception 'Unknown item: %', v_item; end if;
      perform public.ll_inventory_change(r.student_id, public.ll_item_id(v_item), 1, 'DEED', coalesce(nullif(v_note, ''), v_category));
    end loop;
    insert into public.deeds(request_id, student_id, teacher, category, unit, xp, tokens, items, bounty_id, note)
      values (case when v_request <> '' then v_request || ':' || r.student_id end, r.student_id, v_teacher, v_category, v_unit, v_xp, v_tokens, v_items, v_bounty, v_note);
    if v_bounty is not null then
      insert into public.bounty_claims(bounty_id, student_id, status, done_at) values (v_bounty, r.student_id, 'done', now())
        on conflict (bounty_id, student_id) do update set status = 'done', done_at = now();
    end if;
    v_count := v_count + 1;
  end loop;
  if v_count <> cardinality(v_ids) then raise exception 'Some students are not active.'; end if;
  v_result := jsonb_build_object('ok', true, 'awarded', v_count, 'xp', v_xp, 'tokens', v_tokens, 'items', v_items);
  return public.ll_receipt_end('award_deed', v_request, v_result);
end $$;

create or replace function public.api_mark_deeds_seen(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_n integer;
begin
  update public.deeds set seen_at = now() where student_id = v_id and seen_at is null;
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'marked', v_n);
end $$;

-- ---------------------------------------------------------------------------
-- Trials: questions go out without answers; grading happens here
-- ---------------------------------------------------------------------------
create or replace function public.api_start_trial(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_bank text := public.ll_norm_text(coalesce(p->>'bankId', ''));
  b public.trial_banks%rowtype; v_n integer; v_qids bigint[]; v_attempt bigint;
begin
  perform public.ll_active_player(v_id);
  select * into b from public.trial_banks where id = v_bank and published;
  if not found then raise exception 'Trial not found.'; end if;
  select trial_questions into v_n from public.progression_settings where id;
  select array(select id from public.trial_questions where bank_id = v_bank and active order by random() limit v_n) into v_qids;
  if cardinality(v_qids) = 0 then raise exception 'This Trial has no questions yet.'; end if;
  insert into public.trial_attempts(student_id, bank_id, question_ids) values (v_id, v_bank, v_qids) returning id into v_attempt;
  return jsonb_build_object('ok', true, 'attemptId', v_attempt, 'bank', jsonb_build_object('id', b.id, 'name', b.name, 'unit', b.unit, 'skillId', b.skill_id),
    'questions', (select jsonb_agg(jsonb_build_object('id', q.id, 'type', q.question_type, 'prompt', q.prompt,
                    'choices', case when q.question_type = 'choice' then to_jsonb(q.choices) end) order by array_position(v_qids, q.id))
                  from public.trial_questions q where q.id = any (v_qids)));
end $$;

create or replace function public.ll_trial_correct(q public.trial_questions, a text) returns boolean
language plpgsql immutable set search_path = ''
as $$
declare v_a numeric; v_k numeric;
begin
  a := trim(coalesce(a, ''));
  if q.question_type = 'number' then
    begin v_a := replace(a, ',', '')::numeric; v_k := replace(q.answer, ',', '')::numeric;
    exception when others then return false; end;
    return abs(v_a - v_k) <= q.tolerance;
  end if;
  return lower(regexp_replace(a, '\s+', ' ', 'g')) = lower(regexp_replace(trim(q.answer), '\s+', ' ', 'g'));
end $$;

create or replace function public.api_submit_trial(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_attempt bigint := (p->>'attemptId')::bigint;
  v_answers jsonb := coalesce(p->'answers', '{}'::jsonb); att public.trial_attempts%rowtype; b public.trial_banks%rowtype;
  s public.progression_settings%rowtype; v_score integer := 0; v_review jsonb := '[]'; q public.trial_questions%rowtype;
  v_ok boolean; v_passed boolean; v_rewarded boolean := false; v_practice integer := 0; v_xp integer := 0; v_mat jsonb; v_day date;
  ps public.player_state%rowtype;
begin
  ps := public.ll_active_player(v_id);
  select * into att from public.trial_attempts where id = v_attempt and student_id = v_id for update;
  if not found then raise exception 'Trial attempt not found.'; end if;
  if att.submitted_at is not null then raise exception 'This Trial was already submitted.'; end if;
  select * into b from public.trial_banks where id = att.bank_id;
  select * into s from public.progression_settings where id;
  for q in select * from public.trial_questions where id = any (att.question_ids) order by array_position(att.question_ids, id) loop
    v_ok := public.ll_trial_correct(q, v_answers->>(q.id::text));
    if v_ok then v_score := v_score + 1; end if;
    v_review := v_review || jsonb_build_array(jsonb_build_object('id', q.id, 'correct', v_ok,
      'answer', case when not v_ok then q.answer end, 'explanation', case when not v_ok then nullif(q.explanation, '') end));
  end loop;
  v_passed := v_score >= least(s.trial_pass_score, cardinality(att.question_ids));
  v_day := (now() at time zone 'America/Edmonton')::date;
  if v_passed and not exists (select 1 from public.trial_attempts where student_id = v_id and bank_id = att.bank_id and rewarded
                              and (submitted_at at time zone 'America/Edmonton')::date = v_day) then
    v_rewarded := true;
    v_practice := public.ll_grant_practice(v_id, b.skill_id, s.trial_practice_reward, 'trial:' || b.id);
    for v_mat in select * from jsonb_array_elements(b.material_reward) loop
      insert into public.player_materials(student_id, material_id, qty) values (v_id, v_mat->>'material', greatest(1, coalesce((v_mat->>'qty')::int, 1)))
        on conflict (student_id, material_id) do update set qty = public.player_materials.qty + excluded.qty;
    end loop;
    if s.trial_xp_enabled and b.xp_reward > 0 then
      v_xp := least(b.xp_reward, s.content_xp_cap);
      update public.player_state set xp_balance = xp_balance + v_xp, updated_at = now() where student_id = v_id;
      insert into public.xp_transactions(student_id, transaction_type, xp, target, points, balance_before, balance_after, note, window_label)
        values (v_id, 'EARN', v_xp, 'TRIAL', 0, ps.xp_balance, ps.xp_balance + v_xp, b.name, 'Trial');
    end if;
  end if;
  update public.trial_attempts set answers = v_answers, score = v_score, passed = v_passed, rewarded = v_rewarded, submitted_at = now()
    where id = v_attempt;
  return jsonb_build_object('ok', true, 'score', v_score, 'outOf', cardinality(att.question_ids), 'passed', v_passed, 'rewarded', v_rewarded,
    'practice', v_practice, 'xp', v_xp, 'materials', case when v_rewarded then b.material_reward else '[]'::jsonb end, 'review', v_review);
end $$;

-- ---------------------------------------------------------------------------
-- Backfill every existing player once
-- ---------------------------------------------------------------------------
do $$
declare r record;
begin
  for r in select student_id from public.player_state loop
    perform public.ll_sync_player_skills(r.student_id);
    perform public.ll_sync_player_items(r.student_id);
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- Grants: service role only
-- ---------------------------------------------------------------------------
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in (
             'll_guild_id','ll_item_id','ll_renown','ll_legend_rank','ll_receipt_begin','ll_receipt_end','ll_active_player',
             'll_sync_player_skills','ll_sync_player_items','ll_player_state_sync_trg','ll_students_guild_sync_trg',
             'll_inventory_change','ll_grant_practice','ll_trial_correct',
             'api_progression_state','api_rank_up_skill','api_use_skill_gate','api_unlock_technique','api_equip_item',
             'api_teacher_award_deed','api_mark_deeds_seen','api_start_trial','api_submit_trial') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
