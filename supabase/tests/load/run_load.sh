#!/usr/bin/env bash
# Concurrency/latency smoke test on a SCRATCH Postgres (never a real project).
# Usage: PGHOST=/tmp PGPORT=54329 PGUSER=postgres supabase/tests/load/run_load.sh [clients] [seconds]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; clients="${1:-50}"; secs="${2:-20}"; db="ll_load_$$"
psql -q -d postgres -c "create database $db" >/dev/null
trap 'psql -q -d postgres -c "drop database if exists $db" >/dev/null' EXIT
psql -v ON_ERROR_STOP=1 -q -d "$db" -f "$here/../00_supabase_stub.sql" >/dev/null
for f in "$here"/../../migrations/*.sql; do psql -v ON_ERROR_STOP=1 -q -d "$db" -f "$f" >/dev/null 2>&1; done
psql -v ON_ERROR_STOP=1 -q -d "$db" <<'S' >/dev/null
set role service_role;
do $$ declare hr int; i int; arr jsonb := '[]'; r jsonb; p int;
begin
  for hr in 1..10 loop for i in 1..25 loop
    arr := arr || jsonb_build_object('first','S'||i,'last','L'||lpad(i::text,3,'0'),'homeroom','8-'||hr,'guild',(array['Blades','Scouts','Scholars','Shadows'])[1+(i%4)]);
  end loop; end loop;
  perform public.api_admin_import_students(jsonb_build_object('students', arr));
  for p in 0..4 loop
    perform public.api_battle_start(jsonb_build_object('homeroom','8-'||(2*p+1),'pairTo','8-'||(2*p+2),'quest','load','turn','GUILD','bossHP',100000000));
  end loop;
end $$;
S
echo "== mixed load: $clients clients, ${secs}s (5 paired battles, 10 homerooms, 250 students) =="
pgbench -n -c "$clients" -j 4 -T "$secs" -P 5 -r \
  -f "$here/hp.pgb@5" -f "$here/boss.pgb@3" -f "$here/guild.pgb@2" "$db" 2>&1 | grep -v "^$"
echo "== consistency =="
psql -q -d "$db" -At <<'S'
select 'boss hp matches events', bool_and(bi.max_hp + coalesce(e.s,0) = bi.current_hp)
  from public.boss_instances bi left join (select boss_instance_id, sum(delta) s from public.boss_events group by 1) e using (boss_instance_id);
select 'hp in range', bool_and(current_hp between 0 and base_hp) from public.player_state;
S
