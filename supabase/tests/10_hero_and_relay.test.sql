-- Own-hero numbers and relay admission.
\set ON_ERROR_STOP on
set role service_role;
do $$
declare r jsonb; v_id text; h text := repeat('f', 64);
begin
  perform public.api_admin_import_students('{"students":[{"first":"Gus","last":"Glen","homeroom":"8-6","guild":"Guardians"}]}');
  select student_id into v_id from public.students where homeroom = '8-6' limit 1;
  insert into public.student_sessions(token_hash, student_id, expires_at) values (h, v_id, now() + interval '1 hour');
  update public.player_state set current_hp = 11, base_attributes = '{"STR":2,"DEX":0,"CON":3,"INT":1,"WIS":0,"CHA":0}', bonus_attributes = '{"STR":1,"DEX":0,"CON":0,"INT":0,"WIS":0,"CHA":0}' where student_id = v_id;
  r := public.api_student_hero(jsonb_build_object('studentId', v_id));
  assert (r->>'hp')::int = 11 and (r->>'maxHp')::int = 20 and (r->'attributes'->>'str')::int = 3 and (r->'attributes'->>'con')::int = 3, 'real hp and attributes: ' || r::text;
  assert (public.api_relay_verify(h, v_id, '8-6')->>'ok')::boolean, 'own homeroom admitted';
  assert not (public.api_relay_verify(h, v_id, '8-7')->>'ok')::boolean, 'other room refused';
  assert not (public.api_relay_verify(h, '8-7-001', '8-6')->>'ok')::boolean, 'other id refused';
  assert not (public.api_relay_verify(repeat('0', 64), v_id, '8-6')->>'ok')::boolean, 'unknown token refused';
end $$;
select 'hero and relay ok';
