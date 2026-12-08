-- XP store, skill store, currency, inventory, ability and store-settings functions.
-- All writes run inside one transaction and are idempotent by request ID where the
-- Apps Script API accepted one.

create or replace function public.ll_ensure_player_state(p_student_id text) returns void
language sql security definer set search_path = ''
as $$ insert into public.player_state(student_id) values (p_student_id) on conflict (student_id) do nothing $$;

-- Attribute snapshot {base, bonus, guild, final} with upper-case keys.
create or replace function public.ll_attr_snapshot(p_student_id text) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare ps public.player_state%rowtype; s public.students%rowtype; k text; out_base jsonb := '{}'; out_bonus jsonb := '{}';
  out_guild jsonb := '{}'; out_final jsonb := '{}'; b int; o int; g int;
begin
  select * into s from public.students where student_id = p_student_id;
  select * into ps from public.player_state where student_id = p_student_id;
  foreach k in array array['STR','DEX','CON','INT','WIS','CHA'] loop
    b := round(public.ll_num(ps.base_attributes->>k, 0))::int;
    o := round(public.ll_num(ps.bonus_attributes->>k, 0))::int;
    g := case when public.ll_guild_attribute(s.guild) = k then 2 else 0 end;
    out_base := out_base || jsonb_build_object(k, b);
    out_bonus := out_bonus || jsonb_build_object(k, o);
    out_guild := out_guild || jsonb_build_object(k, g);
    out_final := out_final || jsonb_build_object(k, b + o + g);
  end loop;
  return jsonb_build_object('base', out_base, 'bonus', out_bonus, 'guild', out_guild, 'final', out_final);
end $$;

-- Store PIN/window check shared by both purchase flows. Returns the settings row.
create or replace function public.ll_store_gate(p_pin text, p_nonce text, p_require_nonce boolean) returns public.store_settings
language plpgsql stable security definer set search_path = ''
as $$
declare s public.store_settings%rowtype; v_pin text := public.ll_norm_pin(p_pin); v_nonce text := public.ll_norm_text(p_nonce);
begin
  select * into s from public.store_settings where id;
  if s.store_locked then raise exception 'Store is closed.'; end if;
  if s.pin_hash = '' then raise exception 'Store PIN is not set.'; end if;
  if v_pin = '' or public.ll_sha256_hex(v_pin) <> s.pin_hash then raise exception 'Invalid Store PIN.'; end if;
  if p_require_nonce then
    if s.open_nonce <> '' and v_nonce <> '' and v_nonce <> s.open_nonce then raise exception 'Invalid store window.'; end if;
    if s.open_nonce <> '' and v_nonce = '' then raise exception 'Missing store window token.'; end if;
  end if;
  return s;
end $$;

create or replace function public.ll_xp_last_write() returns timestamptz
language sql stable security definer set search_path = ''
as $$
  select greatest((select max(created_at) from public.xp_transactions),
                  (select max(created_at) from public.skill_transactions),
                  (select updated_at from public.store_settings where id))
$$;

create or replace function public.api_versions() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'adminApiVersion', '2026-09-18.2+supabase',
    'hpLastWriteIso', coalesce((select max(created_at)::text from public.hp_transactions), ''),
    'xpLastWriteIso', coalesce(public.ll_xp_last_write()::text, ''), 'now', now())
$$;

create or replace function public.api_xp_state() returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare s public.store_settings%rowtype;
begin
  select * into s from public.store_settings where id;
  return jsonb_build_object('ok', true, 'storeLocked', s.store_locked, 'windowLabel', s.window_label,
    'xpPerPoint', s.xp_per_point, 'maxPointsPerOpen', s.max_points_per_open, 'skillTokenCost', s.skill_token_cost,
    'openNonce', s.open_nonce, 'now', now(), 'xpLastWriteIso', coalesce(public.ll_xp_last_write()::text, ''));
end $$;

create or replace function public.api_xp_summary(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', ''));
  v_hist boolean := lower(coalesce(p->>'includeHistory', 'false')) in ('true','1','yes','y');
  v_attrs boolean := lower(coalesce(p->>'includeAttributes', 'false')) in ('true','1','yes','y');
  s public.store_settings%rowtype; v_bal integer := 0; v_earned bigint := 0; v_spent bigint := 0; v_recent jsonb := '[]';
begin
  if v_id = '' then raise exception 'Missing studentId'; end if;
  select * into s from public.store_settings where id;
  select xp_balance into v_bal from public.player_state where student_id = v_id;
  v_bal := coalesce(v_bal, 0);
  if v_hist then
    select coalesce(sum(xp) filter (where transaction_type = 'SPEND'), 0), coalesce(sum(xp) filter (where transaction_type <> 'SPEND'), 0)
      into v_spent, v_earned from public.xp_transactions where student_id = v_id;
    select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('timestamp', t.created_at, 'type',
        case when t.transaction_type = 'SPEND' then 'SPEND' else 'EARN' end, 'xp', t.xp,
        'target', nullif(upper(t.target), ''), 'note', nullif(t.note, ''))) order by t.created_at desc), '[]')
      into v_recent from (select * from public.xp_transactions where student_id = v_id order by created_at desc, id desc limit 12) t;
  end if;
  return jsonb_strip_nulls(jsonb_build_object('ok', true, 'studentId', v_id, 'earned', v_earned, 'spent', v_spent,
    'balance', v_bal, 'spendablePoints', floor(greatest(0, v_bal)::numeric / s.xp_per_point), 'recent', v_recent,
    'attrs', case when v_attrs then public.ll_attr_snapshot(v_id) end, 'now', now()));
end $$;

create or replace function public.api_spend_xp(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  s public.store_settings%rowtype;
  v_student text := public.ll_norm_id(coalesce(p->>'studentId', ''));
  v_request text := public.ll_norm_text(coalesce(p->>'requestId', ''));
  v_raw jsonb; v_purchases jsonb; v_total integer; v_cost integer; v_before integer; v_after integer;
  v_fp text; v_receipt public.mutation_receipts%rowtype; v_attrs jsonb; v_first text; v_first_pts integer; v_after_attr integer;
  v_result jsonb; v_iso timestamptz := now(); r record; ps public.player_state%rowtype;
begin
  s := public.ll_store_gate(p->>'pin', p->>'openNonce', true);
  if v_student = '' then raise exception 'Missing studentId.'; end if;

  if jsonb_typeof(p->'purchases') = 'array' and jsonb_array_length(p->'purchases') > 0 then v_raw := p->'purchases';
  else v_raw := jsonb_build_array(jsonb_build_object('target', p->>'target', 'points', p->>'points')); end if;

  -- Aggregate by attribute, preserving first-seen order.
  select coalesce(jsonb_agg(jsonb_build_object('target', t, 'points', pts) order by first_seen), '[]'), coalesce(sum(pts), 0)::int
  into v_purchases, v_total
  from (select upper(coalesce(e->>'target', '')) as t, sum(greatest(1, round(public.ll_num(e->>'points', 1))::int)) as pts, min(ord) as first_seen
        from jsonb_array_elements(v_raw) with ordinality as x(e, ord) group by 1) g;
  if exists (select 1 from jsonb_array_elements(v_purchases) e where e->>'target' not in ('STR','DEX','CON','INT','WIS','CHA')) then
    raise exception 'Invalid target.';
  end if;
  if v_total < 1 then raise exception 'Invalid points.'; end if;
  if v_total > s.max_points_per_open then raise exception 'Too many points for this store window.'; end if;

  if v_request <> '' then
    v_fp := md5(v_student || '|' || v_purchases::text);
    insert into public.mutation_receipts(operation, request_id, request_fingerprint) values ('spend_xp', v_request, v_fp)
      on conflict (operation, request_id) do nothing;
    if not found then
      select * into v_receipt from public.mutation_receipts where operation = 'spend_xp' and request_id = v_request;
      if v_receipt.request_fingerprint <> v_fp then raise exception 'Request ID was already used for a different purchase.'; end if;
      return coalesce(v_receipt.result, jsonb_build_object('ok', true)) || jsonb_build_object('deduped', true);
    end if;
  end if;

  select ps_.* into ps from public.player_state ps_ join public.students st on st.student_id = ps_.student_id and st.roster_status = 'ACTIVE'
    where ps_.student_id = v_student for update of ps_;
  if not found then raise exception 'Student not found in XP_State.'; end if;

  v_cost := s.xp_per_point * v_total;
  v_before := ps.xp_balance;
  if v_before < v_cost then raise exception 'Not enough XP.'; end if;
  v_after := v_before - v_cost;

  for r in select e->>'target' as t, (e->>'points')::int as pts from jsonb_array_elements(v_purchases) e loop
    update public.player_state set bonus_attributes = jsonb_set(bonus_attributes, array[r.t],
        to_jsonb(round(public.ll_num(bonus_attributes->>r.t, 0))::int + r.pts))
      where student_id = v_student;
    insert into public.xp_transactions(request_id, student_id, transaction_type, xp, target, points, balance_before, balance_after, note, window_label, open_nonce)
    values (nullif(v_request, '') || ':' || r.t, v_student, 'SPEND', s.xp_per_point * r.pts, r.t, r.pts, v_before, v_after,
      case when jsonb_array_length(v_purchases) > 1 then 'Multi-attribute checkout' else '' end, s.window_label, s.open_nonce);
  end loop;
  update public.player_state set xp_balance = v_after, updated_at = v_iso where student_id = v_student;
  update public.store_settings set updated_at = v_iso where id;

  v_attrs := public.ll_attr_snapshot(v_student);
  v_first := v_purchases->0->>'target'; v_first_pts := (v_purchases->0->>'points')::int;
  v_after_attr := (v_attrs->'final'->>v_first)::int;
  v_result := jsonb_build_object('ok', true, 'studentId', v_student, 'target', v_first, 'points', v_total,
    'purchases', v_purchases, 'costXp', v_cost, 'balanceBefore', v_before, 'balanceAfter', v_after,
    'beforeAttr', v_after_attr - v_first_pts, 'afterAttr', v_after_attr, 'attributeTotals', v_attrs->'final',
    'xpLastWriteIso', v_iso, 'summary', jsonb_build_object('studentId', v_student, 'earned', 0, 'spent', 0, 'balance', v_after,
      'spendablePoints', floor(greatest(0, v_after)::numeric / s.xp_per_point), 'recent', '[]'::jsonb, 'attrs', v_attrs, 'now', v_iso));
  if v_request <> '' then
    update public.mutation_receipts set result = v_result where operation = 'spend_xp' and request_id = v_request;
  end if;
  return v_result;
end $$;

-- ---------------------------------------------------------------------------
-- Skill store
-- ---------------------------------------------------------------------------
create or replace function public.api_skill_summary(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', ''));
  v_hist boolean := lower(coalesce(p->>'includeHistory', 'false')) in ('true','1','yes','y');
  ps public.player_state%rowtype; s public.store_settings%rowtype; v_recent jsonb := '[]';
begin
  if v_id = '' then raise exception 'Missing studentId.'; end if;
  select * into s from public.store_settings where id;
  select * into ps from public.player_state where student_id = v_id;
  if v_hist then
    select coalesce(jsonb_agg(jsonb_build_object('timestamp', t.created_at, 'skillName', t.skill_name, 'cost', abs(t.tokens),
      'source', t.source) order by t.created_at desc), '[]') into v_recent
    from (select * from public.skill_transactions where student_id = v_id order by created_at desc, id desc limit 12) t;
  end if;
  return jsonb_build_object('ok', true, 'studentId', v_id, 'studentName', coalesce(public.ll_student_name(v_id), ''),
    'skillTokens', coalesce(ps.skill_tokens, 0), 'skillCost', greatest(1, s.skill_token_cost),
    'purchasedSkills', to_jsonb(coalesce(ps.purchased_skills, '{}'::text[])), 'recent', v_recent, 'now', now());
end $$;

create or replace function public.api_skill_snapshot() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'now', now(), 'purchasedSkills', coalesce(jsonb_agg(jsonb_build_object(
    'studentId', ps.student_id, 'studentName', public.ll_roster_name(s.first_name, s.last_name),
    'skills', to_jsonb(ps.purchased_skills)) order by ps.student_id), '[]'::jsonb))
  from public.player_state ps join public.students s on s.student_id = ps.student_id
  where cardinality(ps.purchased_skills) > 0
$$;

create or replace function public.api_purchase_skill(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  s public.store_settings%rowtype;
  v_student text := public.ll_norm_id(coalesce(p->>'studentId', ''));
  v_request text := public.ll_norm_text(coalesce(p->>'requestId', ''));
  v_skill text := public.ll_canonical_skill(coalesce(p->>'skillId', p->>'skillName', ''));
  v_skill_id text; v_cost integer; v_fp text; v_receipt public.mutation_receipts%rowtype; ps public.player_state%rowtype;
  st public.students%rowtype; v_result jsonb; v_after integer; v_name text; v_iso timestamptz := now();
begin
  s := public.ll_store_gate(p->>'pin', null, false);
  if v_student = '' then raise exception 'Missing studentId.'; end if;
  if v_skill is null then raise exception 'Invalid skill.'; end if;
  v_skill_id := public.ll_skill_id(v_skill);
  v_cost := greatest(1, s.skill_token_cost);

  if v_request <> '' then
    v_fp := md5(v_student || '|' || v_skill_id);
    insert into public.mutation_receipts(operation, request_id, request_fingerprint) values ('purchase_skill', v_request, v_fp)
      on conflict (operation, request_id) do nothing;
    if not found then
      select * into v_receipt from public.mutation_receipts where operation = 'purchase_skill' and request_id = v_request;
      if v_receipt.request_fingerprint <> v_fp then raise exception 'Request ID was already used for a different purchase.'; end if;
      return coalesce(v_receipt.result, jsonb_build_object('ok', true)) || jsonb_build_object('deduped', true);
    end if;
  end if;

  select * into st from public.students where student_id = v_student and roster_status = 'ACTIVE';
  if not found then raise exception 'Student not found in Skill_State.'; end if;
  select * into ps from public.player_state where student_id = v_student for update;
  if not found then raise exception 'Student not found in Skill_State.'; end if;
  v_name := public.ll_roster_name(st.first_name, st.last_name);

  if public.ll_guild_skill(st.guild) is not null and public.ll_skill_id(public.ll_guild_skill(st.guild)) = v_skill_id then
    raise exception 'Skill already granted by the student''s guild.';
  end if;
  if exists (select 1 from unnest(ps.roster_skills || ps.purchased_skills) x where public.ll_skill_id(x) = v_skill_id) then
    raise exception 'Skill already owned.';
  end if;
  if ps.skill_tokens < v_cost then raise exception 'Not enough Skill Tokens.'; end if;
  v_after := ps.skill_tokens - v_cost;

  update public.player_state set skill_tokens = v_after, purchased_skills = purchased_skills || v_skill, updated_at = v_iso
    where student_id = v_student;
  insert into public.skill_transactions(request_id, student_id, transaction_type, skill_id, skill_name, tokens, before_tokens, after_tokens, source, note)
    values (nullif(v_request, ''), v_student, 'SPEND', v_skill_id, v_skill, -v_cost, ps.skill_tokens, v_after, 'STORE', 'Skill purchase');
  update public.store_settings set updated_at = v_iso where id;

  v_result := jsonb_build_object('ok', true, 'studentId', v_student, 'studentName', v_name, 'skillId', v_skill_id, 'skillName', v_skill,
    'cost', v_cost, 'beforeTokens', ps.skill_tokens, 'afterTokens', v_after, 'now', v_iso,
    'summary', jsonb_build_object('ok', true, 'studentId', v_student, 'studentName', v_name, 'skillTokens', v_after,
      'skillCost', v_cost, 'purchasedSkills', to_jsonb(ps.purchased_skills || v_skill), 'recent', '[]'::jsonb, 'now', v_iso));
  if v_request <> '' then
    update public.mutation_receipts set result = v_result where operation = 'purchase_skill' and request_id = v_request;
  end if;
  return v_result;
end $$;

-- ---------------------------------------------------------------------------
-- Teacher Admin: currency
-- ---------------------------------------------------------------------------
create or replace function public.api_admin_currency_snapshot() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'now', now(), 'rows', coalesce(jsonb_agg(jsonb_build_object(
    'studentId', s.student_id, 'xp', greatest(0, coalesce(ps.xp_balance, 0)), 'skillTokens', greatest(0, coalesce(ps.skill_tokens, 0)))
    order by s.student_id), '[]'::jsonb))
  from public.students s left join public.player_state ps on ps.student_id = s.student_id where s.roster_status = 'ACTIVE'
$$;

create or replace function public.api_admin_adjust_currency(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_ids text[]; v_currency text := upper(public.ll_norm_text(coalesce(p->>'currency', '')));
  v_mode text := upper(public.ll_norm_text(coalesce(p->>'mode', ''))); v_amount integer := greatest(0, floor(public.ll_num(p->>'amount', 0))::integer);
  v_reason text := public.ll_norm_text(coalesce(p->>'reason', '')); v_results jsonb := '[]'; r record; v_before integer; v_after integer;
  v_name text; v_iso timestamptz := now();
begin
  select array(select distinct public.ll_norm_id(x) from jsonb_array_elements_text(coalesce(p->'studentIds', '[]'::jsonb)) x
               where public.ll_norm_id(x) <> '' order by 1) into v_ids;
  if cardinality(v_ids) = 0 then raise exception 'No students selected.'; end if;
  if v_currency not in ('XP','SKILL_TOKENS') then raise exception 'Currency must be XP or SKILL_TOKENS.'; end if;
  if v_mode not in ('ADD','REMOVE') then raise exception 'Mode must be ADD or REMOVE.'; end if;
  if v_amount < 1 then raise exception 'Amount must be at least 1.'; end if;
  if v_reason = '' then raise exception 'A reason is required for teacher currency adjustments.'; end if;

  if (select count(*) from public.students where student_id = any (v_ids) and roster_status = 'ACTIVE') <> cardinality(v_ids) then
    raise exception 'Student not found: %', (select string_agg(i, ', ') from unnest(v_ids) i
      where not exists (select 1 from public.students s where s.student_id = i and s.roster_status = 'ACTIVE'));
  end if;
  insert into public.player_state(student_id) select unnest(v_ids) on conflict (student_id) do nothing;

  -- Lock in a stable order, validate everything, then write: all or nothing.
  for r in select ps.student_id, ps.xp_balance, ps.skill_tokens from public.player_state ps
           where ps.student_id = any (v_ids) order by ps.student_id for update loop
    v_before := case when v_currency = 'XP' then r.xp_balance else r.skill_tokens end;
    v_name := public.ll_student_name(r.student_id);
    if v_mode = 'REMOVE' and v_before < v_amount then
      raise exception '% only has % %.', coalesce(nullif(v_name, ''), r.student_id), v_before,
        case when v_currency = 'XP' then 'XP' else 'Skill Tokens' end;
    end if;
  end loop;

  for r in select ps.student_id, ps.xp_balance, ps.skill_tokens from public.player_state ps
           where ps.student_id = any (v_ids) order by ps.student_id loop
    v_before := case when v_currency = 'XP' then r.xp_balance else r.skill_tokens end;
    v_after := case when v_mode = 'ADD' then v_before + v_amount else v_before - v_amount end;
    if v_currency = 'XP' then
      update public.player_state set xp_balance = v_after, updated_at = v_iso where student_id = r.student_id;
      insert into public.xp_transactions(student_id, transaction_type, xp, target, points, balance_before, balance_after, note, window_label)
      values (r.student_id, case when v_mode = 'ADD' then 'EARN' else 'SPEND' end, v_amount, 'ADMIN', 0, v_before, v_after, v_reason, 'Teacher Admin');
    else
      update public.player_state set skill_tokens = v_after, updated_at = v_iso where student_id = r.student_id;
      insert into public.skill_transactions(student_id, transaction_type, tokens, before_tokens, after_tokens, source, note)
      values (r.student_id, case when v_mode = 'ADD' then 'EARN' else 'SPEND' end,
              case when v_mode = 'ADD' then v_amount else -v_amount end, v_before, v_after, 'ADMIN', v_reason);
    end if;
    v_results := v_results || jsonb_build_array(jsonb_build_object('studentId', r.student_id,
      'studentName', public.ll_student_name(r.student_id), 'before', v_before, 'after', v_after));
  end loop;
  return jsonb_build_object('ok', true, 'updated', jsonb_array_length(v_results), 'currency', v_currency, 'mode', v_mode,
    'amount', v_amount, 'reason', v_reason, 'results', v_results, 'now', v_iso);
end $$;

-- ---------------------------------------------------------------------------
-- Teacher Admin: inventory
-- ---------------------------------------------------------------------------
create or replace function public.api_admin_inventory_snapshot() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'now', now(), 'rows', coalesce(jsonb_agg(jsonb_build_object(
    'studentId', s.student_id, 'inventory', coalesce(ps.inventory, '[]'::jsonb)) order by s.student_id), '[]'::jsonb))
  from public.students s left join public.player_state ps on ps.student_id = s.student_id where s.roster_status = 'ACTIVE'
$$;

create or replace function public.api_admin_adjust_inventory(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_ids text[]; v_mode text := upper(public.ll_norm_text(coalesce(p->>'mode', ''))); v_key text := public.ll_norm_text(coalesce(p->>'cardKey', ''));
  v_name text := public.ll_norm_text(coalesce(nullif(p->>'cardName', ''), p->>'cardKey', '')); v_qty integer := greatest(0, floor(public.ll_num(p->>'quantity', 0))::integer);
  v_reason text := public.ll_norm_text(coalesce(p->>'reason', '')); r record; v_before jsonb; v_after jsonb; v_owned integer; v_remaining integer;
  v_item text; v_results jsonb := '[]'; v_iso timestamptz := now(); i integer;
begin
  select array(select distinct public.ll_norm_id(x) from jsonb_array_elements_text(coalesce(p->'studentIds', '[]'::jsonb)) x
               where public.ll_norm_id(x) <> '' order by 1) into v_ids;
  if cardinality(v_ids) = 0 then raise exception 'No students selected.'; end if;
  if v_mode not in ('GIVE','REMOVE') then raise exception 'Inventory mode must be GIVE or REMOVE.'; end if;
  if v_key = '' then raise exception 'Missing card key.'; end if;
  if v_qty < 1 then raise exception 'Quantity must be at least 1.'; end if;
  if v_reason = '' then raise exception 'A reason is required for inventory changes.'; end if;
  if (select count(*) from public.students where student_id = any (v_ids) and roster_status = 'ACTIVE') <> cardinality(v_ids) then
    raise exception 'Active student not found: %', (select string_agg(i2, ', ') from unnest(v_ids) i2
      where not exists (select 1 from public.students s where s.student_id = i2 and s.roster_status = 'ACTIVE'));
  end if;
  insert into public.player_state(student_id) select unnest(v_ids) on conflict (student_id) do nothing;

  for r in select ps.student_id, ps.inventory from public.player_state ps where ps.student_id = any (v_ids) order by ps.student_id for update loop
    v_before := coalesce(r.inventory, '[]'::jsonb);
    select count(*) into v_owned from jsonb_array_elements_text(v_before) x where lower(x) = lower(v_key);
    if v_mode = 'REMOVE' and v_owned < v_qty then
      raise exception '% only has % × %.', coalesce(nullif(public.ll_student_name(r.student_id), ''), r.student_id), v_owned, v_name;
    end if;
    v_after := v_before;
    if v_mode = 'GIVE' then
      for i in 1..v_qty loop v_after := v_after || to_jsonb(v_key); end loop;
    else
      v_remaining := v_qty; v_after := '[]'::jsonb;
      for v_item in select x from jsonb_array_elements_text(v_before) x loop
        if v_remaining > 0 and lower(v_item) = lower(v_key) then v_remaining := v_remaining - 1;
        else v_after := v_after || to_jsonb(v_item); end if;
      end loop;
    end if;
    update public.player_state set inventory = v_after, updated_at = v_iso where student_id = r.student_id;
    insert into public.inventory_transactions(student_id, transaction_type, card_key, card_name, quantity, before_inventory, after_inventory, source, note)
      values (r.student_id, v_mode, v_key, v_name, v_qty, v_before, v_after, 'ADMIN', v_reason);
    v_results := v_results || jsonb_build_array(jsonb_build_object('studentId', r.student_id,
      'studentName', public.ll_student_name(r.student_id), 'inventory', v_after));
  end loop;
  return jsonb_build_object('ok', true, 'updated', jsonb_array_length(v_results), 'mode', v_mode, 'cardKey', v_key,
    'cardName', v_name, 'quantity', v_qty, 'reason', v_reason, 'results', v_results, 'now', v_iso);
end $$;

-- ---------------------------------------------------------------------------
-- Teacher Admin: attributes and skills
-- ---------------------------------------------------------------------------
create or replace function public.ll_attr_lower(a jsonb) returns jsonb
language sql immutable set search_path = ''
as $$ select jsonb_build_object('str', round(public.ll_num(a->>'STR', 0))::int, 'dex', round(public.ll_num(a->>'DEX', 0))::int,
  'con', round(public.ll_num(a->>'CON', 0))::int, 'int', round(public.ll_num(a->>'INT', 0))::int,
  'wis', round(public.ll_num(a->>'WIS', 0))::int, 'cha', round(public.ll_num(a->>'CHA', 0))::int) $$;

create or replace function public.ll_ability_snapshot(p_student_id text) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare ps public.player_state%rowtype; st public.students%rowtype;
begin
  select * into st from public.students where student_id = p_student_id and roster_status = 'ACTIVE';
  if not found then raise exception 'Active student not found: %', p_student_id; end if;
  select * into ps from public.player_state where student_id = p_student_id;
  return jsonb_build_object('ok', true, 'studentId', p_student_id, 'studentName', public.ll_roster_name(st.first_name, st.last_name),
    'baseAttributes', public.ll_attr_lower(coalesce(ps.base_attributes, '{}')), 'bonusAttributes', public.ll_attr_lower(coalesce(ps.bonus_attributes, '{}')),
    'rosterSkills', to_jsonb(coalesce((select array_agg(x order by x) from unnest(coalesce(ps.roster_skills, '{}')) x), '{}'::text[])),
    'purchasedSkills', to_jsonb(coalesce(ps.purchased_skills, '{}'::text[])), 'now', now());
end $$;

create or replace function public.api_admin_ability_snapshot(p jsonb) returns jsonb
language sql stable security definer set search_path = ''
as $$ select public.ll_ability_snapshot(public.ll_norm_id(coalesce(p->>'studentId', ''))) $$;

create or replace function public.api_admin_update_abilities(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_reason text := public.ll_norm_text(coalesce(p->>'reason', ''));
  k text; v int; v_base jsonb := '{}'; v_bonus jsonb := '{}'; v_skills text[]; x text; c text; ps public.player_state%rowtype;
  v_iso timestamptz := now(); v_changes integer := 0; v_before text; v_after text;
begin
  if v_id = '' then raise exception 'Missing studentId.'; end if;
  if v_reason = '' then raise exception 'A reason is required for ability changes.'; end if;
  foreach k in array array['str','dex','con','int','wis','cha'] loop
    v := round(public.ll_num(p->'baseAttributes'->>k, 0))::int;
    if v < -99 or v > 99 then raise exception '% must be between -99 and 99.', upper(k); end if;
    v_base := v_base || jsonb_build_object(upper(k), v);
    v := round(public.ll_num(p->'bonusAttributes'->>k, 0))::int;
    if v < -99 or v > 99 then raise exception '% must be between -99 and 99.', upper(k); end if;
    v_bonus := v_bonus || jsonb_build_object(upper(k), v);
  end loop;
  v_skills := '{}';
  for x in select jsonb_array_elements_text(coalesce(p->'rosterSkills', '[]'::jsonb)) loop
    c := public.ll_canonical_skill(x);
    if c is null then raise exception 'Invalid skill: %', x; end if;
    if not c = any (v_skills) then v_skills := v_skills || c; end if;
  end loop;
  select coalesce(array_agg(s order by s), '{}') into v_skills from unnest(v_skills) s;

  perform 1 from public.students where student_id = v_id and roster_status = 'ACTIVE';
  if not found then raise exception 'Active student not found: %', v_id; end if;
  perform public.ll_ensure_player_state(v_id);
  select * into ps from public.player_state where student_id = v_id for update;

  foreach k in array array['STR','DEX','CON','INT','WIS','CHA'] loop
    if round(public.ll_num(ps.base_attributes->>k, 0))::int <> (v_base->>k)::int then
      insert into public.ability_transactions(student_id, action, field, before_value, after_value, source, note)
      values (v_id, 'SET_BASE_ATTRIBUTE', k, to_jsonb(round(public.ll_num(ps.base_attributes->>k, 0))::int), to_jsonb((v_base->>k)::int), 'ADMIN', v_reason);
      v_changes := v_changes + 1;
    end if;
    if round(public.ll_num(ps.bonus_attributes->>k, 0))::int <> (v_bonus->>k)::int then
      insert into public.ability_transactions(student_id, action, field, before_value, after_value, source, note)
      values (v_id, 'SET_BONUS_ATTRIBUTE', k || '_BONUS', to_jsonb(round(public.ll_num(ps.bonus_attributes->>k, 0))::int), to_jsonb((v_bonus->>k)::int), 'ADMIN', v_reason);
      v_changes := v_changes + 1;
    end if;
  end loop;
  select array_to_string(coalesce(array_agg(s order by s), '{}'), ', ') into v_before from unnest(ps.roster_skills) s;
  v_after := array_to_string(v_skills, ', ');
  if v_before <> v_after then
    insert into public.ability_transactions(student_id, action, field, before_value, after_value, source, note)
    values (v_id, 'SET_ROSTER_SKILLS', 'Skills', to_jsonb(v_before), to_jsonb(v_after), 'ADMIN', v_reason);
    v_changes := v_changes + 1;
  end if;
  update public.player_state set base_attributes = v_base, bonus_attributes = v_bonus, roster_skills = v_skills, updated_at = v_iso
    where student_id = v_id;
  return public.ll_ability_snapshot(v_id) || jsonb_build_object('updated', v_changes > 0, 'now', v_iso);
end $$;

create or replace function public.api_admin_adjust_skill(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_id text := public.ll_norm_id(coalesce(p->>'studentId', '')); v_mode text := upper(public.ll_norm_text(coalesce(p->>'mode', '')));
  v_skill text := public.ll_canonical_skill(coalesce(p->>'skillName', p->>'skillId', '')); v_reason text := public.ll_norm_text(coalesce(p->>'reason', ''));
  ps public.player_state%rowtype; v_sid text; v_in_roster boolean; v_in_purchased boolean;
begin
  if v_id = '' then raise exception 'Missing studentId.'; end if;
  if v_mode not in ('GRANT','REVOKE') then raise exception 'Skill mode must be GRANT or REVOKE.'; end if;
  if v_skill is null then raise exception 'Invalid skill.'; end if;
  if v_reason = '' then raise exception 'A reason is required for skill changes.'; end if;
  perform 1 from public.students where student_id = v_id and roster_status = 'ACTIVE';
  if not found then raise exception 'Active student not found: %', v_id; end if;
  perform public.ll_ensure_player_state(v_id);
  select * into ps from public.player_state where student_id = v_id for update;
  v_sid := public.ll_skill_id(v_skill);
  v_in_roster := exists (select 1 from unnest(ps.roster_skills) x where public.ll_skill_id(x) = v_sid);
  v_in_purchased := exists (select 1 from unnest(ps.purchased_skills) x where public.ll_skill_id(x) = v_sid);

  if v_mode = 'GRANT' then
    if v_in_roster or v_in_purchased then raise exception 'Skill already owned.'; end if;
    update public.player_state set purchased_skills = purchased_skills || v_skill, updated_at = now() where student_id = v_id;
    insert into public.skill_transactions(student_id, transaction_type, skill_id, skill_name, tokens, before_tokens, after_tokens, source, note)
      values (v_id, 'ADMIN_GRANT', v_sid, v_skill, 0, ps.skill_tokens, ps.skill_tokens, 'ADMIN', v_reason);
  else
    if v_in_roster and not v_in_purchased then
      raise exception 'That is a roster skill. Uncheck it under Roster Skills and save instead.';
    end if;
    if not v_in_purchased then raise exception 'Purchased/granted skill not found.'; end if;
    update public.player_state set purchased_skills = coalesce((select array_agg(x) from unnest(purchased_skills) x
        where public.ll_skill_id(x) <> v_sid), '{}'), updated_at = now() where student_id = v_id;
    insert into public.skill_transactions(student_id, transaction_type, skill_id, skill_name, tokens, before_tokens, after_tokens, source, note)
      values (v_id, 'ADMIN_REVOKE', v_sid, v_skill, 0, ps.skill_tokens, ps.skill_tokens, 'ADMIN', v_reason);
  end if;
  return public.ll_ability_snapshot(v_id) || jsonb_build_object('mode', v_mode, 'skillName', v_skill);
end $$;

-- ---------------------------------------------------------------------------
-- Teacher Admin: store settings
-- ---------------------------------------------------------------------------
create or replace function public.ll_store_settings_json() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('storeLocked', s.store_locked, 'storePin', s.store_pin, 'xpPerPoint', s.xp_per_point,
    'skillTokenCost', s.skill_token_cost, 'maxPointsPerOpen', s.max_points_per_open, 'windowLabel', s.window_label,
    'updatedAt', s.updated_at) from public.store_settings s where s.id
$$;

create or replace function public.api_admin_store_snapshot() returns jsonb
language sql stable security definer set search_path = ''
as $$ select jsonb_build_object('ok', true, 'settings', public.ll_store_settings_json(), 'now', now()) $$;

create or replace function public.api_admin_update_store(p jsonb) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  st jsonb := coalesce(p->'settings', '{}');
  v_locked boolean := lower(coalesce(st->>'storeLocked', 'true')) in ('true','1','yes','y');
  v_pin text := public.ll_norm_pin(coalesce(st->>'storePin', ''));
  v_xp integer := greatest(1, least(999, round(public.ll_num(st->>'xpPerPoint', 5))::int));
  v_cost integer := greatest(1, least(99, round(public.ll_num(st->>'skillTokenCost', 1))::int));
  v_max integer := greatest(1, least(99, round(public.ll_num(st->>'maxPointsPerOpen', 8))::int));
  v_label text := public.ll_norm_text(coalesce(st->>'windowLabel', ''));
begin
  if v_pin = '' then raise exception 'Store PIN cannot be blank.'; end if;
  if v_label = '' then raise exception 'Store window label cannot be blank.'; end if;
  update public.store_settings set store_locked = v_locked, store_pin = v_pin, pin_hash = public.ll_sha256_hex(v_pin),
    xp_per_point = v_xp, skill_token_cost = v_cost, max_points_per_open = v_max, window_label = v_label,
    open_nonce = replace(gen_random_uuid()::text, '-', ''), updated_at = now() where id;
  return jsonb_build_object('ok', true, 'settings', public.ll_store_settings_json(), 'now', now());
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
