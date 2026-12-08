-- A school network shares one IP, so many teachers can sit behind a single client key.
-- Raise the failed-login limit so one typo-prone class cannot lock everyone out of battle control.
create or replace function public.api_teacher_login_blocked(p_client text) returns boolean
language sql security definer set search_path = ''
as $$
  select (select count(*) from public.teacher_login_failures where client_key = p_client and failed_at > now() - interval '10 minutes') >= 40
$$;
revoke all on function public.api_teacher_login_blocked(text) from public, anon, authenticated;
grant execute on function public.api_teacher_login_blocked(text) to service_role;
