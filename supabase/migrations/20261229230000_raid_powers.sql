-- Class battles use a hero's skill ranks and guild techniques (World repo, src/raid/rules/powers.ts).
-- The roster the teacher's console reads now carries both. Nothing else about it changes, and older game
-- clients ignore the two new fields.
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
      'skillRanks', coalesce((select jsonb_object_agg(k.skill_id, k.rank) from public.player_skills k where k.student_id = s.student_id), '{}'::jsonb),
      'techniques', coalesce((select jsonb_agg(t.technique_id order by t.tier) from public.player_techniques t where t.student_id = s.student_id), '[]'::jsonb),
      'inventory', coalesce(ps.inventory, '[]'::jsonb)) order by s.student_id), '[]'::jsonb))
  from public.students s left join public.player_state ps on ps.student_id = s.student_id
  where s.roster_status = 'ACTIVE' and s.homeroom = public.ll_norm_text(coalesce(p->>'classId', ''))
$$;

revoke all on function public.api_raid_roster(jsonb) from public, anon, authenticated;
grant execute on function public.api_raid_roster(jsonb) to service_role;
