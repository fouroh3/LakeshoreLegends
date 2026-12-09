-- The Teacher Admin page compares adminApiVersion to its own build string exactly, so report it unchanged.
create or replace function public.api_versions() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('ok', true, 'adminApiVersion', '2026-09-18.2',
    'hpLastWriteIso', coalesce((select max(created_at)::text from public.hp_transactions), ''),
    'xpLastWriteIso', coalesce(public.ll_xp_last_write()::text, ''), 'now', now())
$$;

revoke all on function public.api_versions() from public, anon, authenticated;
grant execute on function public.api_versions() to service_role;
