-- Sign-in limits sized for a class. A school shares one internet address and a whole homeroom
-- shares a join-code space, so the old limits (60 per address, 10 per homeroom) locked classes out
-- on ordinary typos. Join codes are 6 characters from 25 symbols, so 40 guesses in 10 minutes
-- per homeroom is still safe. Passwords stay at 10 wrong tries per email.
create or replace function public.ll_student_auth_blocked(p_client text, p_key text) returns boolean
language sql stable security definer set search_path = ''
as $$
  select (select count(*) from public.student_login_failures where client_key = p_client and failed_at > now() - interval '10 minutes') >= 400
      or (select count(*) from public.student_login_failures where homeroom = p_key and failed_at > now() - interval '10 minutes')
           >= case when position('@' in coalesce(p_key, '')) > 0 then 10 else 40 end
$$;
