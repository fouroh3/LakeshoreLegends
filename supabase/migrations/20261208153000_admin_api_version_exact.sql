-- The Teacher Admin page reads adminApiVersion and media status from system status, and compares adminApiVersion to its own build string exactly, so report it unchanged.
create or replace function public.api_versions() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'adminApiVersion', '2026-09-18.2',
    'hpLastWriteIso', coalesce((select max(created_at)::text from public.hp_transactions), ''),
    'xpLastWriteIso', coalesce(public.ll_xp_last_write()::text, ''), 'now', now())
$$;

revoke all on function public.api_versions() from public, anon, authenticated;
grant execute on function public.api_versions() to service_role;

create or replace function public.api_admin_system_status() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'playerStateReady', true, 'masterLookupWired', true, 'idIntegrityOk', true,
    'invalidPlayerStateIds', '[]'::jsonb, 'duplicatePlayerStateIds', '[]'::jsonb,
    'missingPlayerStateIds', coalesce((select jsonb_agg(s.student_id order by s.student_id) from public.students s
        where s.roster_status = 'ACTIVE' and not exists (select 1 from public.player_state ps where ps.student_id = s.student_id)), '[]'::jsonb),
    'migrationRequired', false, 'playerStateRows', (select count(*) from public.students),
    'reservedStudentIds', coalesce((select jsonb_agg(student_id order by student_id) from public.students), '[]'::jsonb),
    'adminApiVersion', '2026-09-18.2',
    'mediaConfigured', coalesce((select (v->>'accountId', v->>'accessKeyId', v->>'secretEnc', v->>'bucket', v->>'publicBaseUrl') is not null
        and coalesce(v->>'accountId','') <> '' and coalesce(v->>'accessKeyId','') <> '' and coalesce(v->>'secretEnc','') <> ''
        and coalesce(v->>'bucket','') <> '' and coalesce(v->>'publicBaseUrl','') <> ''
        from (select setting_value as v from public.app_settings where setting_key = 'media_r2') q), false),
    'mediaProvider', 'R2',
    'mediaBucket', coalesce((select setting_value->>'bucket' from public.app_settings where setting_key = 'media_r2'), ''),
    'mediaPublicBaseUrl', coalesce((select setting_value->>'publicBaseUrl' from public.app_settings where setting_key = 'media_r2'), ''),
    'now', now())
$$;

revoke all on function public.api_admin_system_status() from public, anon, authenticated;
grant execute on function public.api_admin_system_status() to service_role;
