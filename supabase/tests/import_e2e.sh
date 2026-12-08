#!/usr/bin/env bash
# xlsx -> snapshot -> staged rows -> promote -> reconcile on a scratch Postgres, with SYNTHETIC data.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"; db="ll_e2e_$$"
psql -v ON_ERROR_STOP=1 -q -d postgres -c "create database $db" >/dev/null
trap 'psql -q -d postgres -c "drop database if exists $db" >/dev/null' EXIT
psql -v ON_ERROR_STOP=1 -q -d "$db" -f "$root/supabase/tests/00_supabase_stub.sql" >/dev/null
for f in "$root"/supabase/migrations/*.sql; do psql -v ON_ERROR_STOP=1 -q -d "$db" -f "$f" >/dev/null 2>&1; done
node "$root/scripts/tests/make-synthetic.mjs" | psql -v ON_ERROR_STOP=1 -q -d "$db" >/dev/null
psql -v ON_ERROR_STOP=1 -q -d "$db" <<'S'
select public.ll_wipe_live_data();
insert into public.app_settings(setting_key, setting_value) values ('import_promotion_enabled','true'::jsonb) on conflict (setting_key) do update set setting_value = excluded.setting_value;
select public.api_import_mark_reviewed('00000000-0000-0000-0000-0000000000b1','tester');
do $$ declare r jsonb; begin
  r := public.api_import_promote('00000000-0000-0000-0000-0000000000b1');
  assert (select count(*) from public.students) = 2, 'two students';
  assert exists (select 1 from public.students where student_id = '8-1-003' and last_name = 'Chen' ), 'blank row keeps slot: Bo Chen must be 8-1-003';
  assert (select current_hp from public.player_state where student_id = '8-1-001') = 15, 'hp';
  assert (select pin_hash from public.store_settings where id) = public.ll_sha256_hex('1234'), 'PIN hash must equal the DB hash of the normalised PIN (12-34 -> 1234)';
  assert (select session_id from public.hp_transactions) = 's1', 'repeated header: first column wins';
  assert (select action from public.guild_actions) = 'STRIKE', 'guild action';
  assert (select count(*) from public.guild_action_events) = 1, 'guild history';
  r := public.api_import_reconcile('00000000-0000-0000-0000-0000000000b1');
  assert (r->>'ok')::boolean, 'reconcile: ' || jsonb_path_query_array(r, '$.checks[*] ? (@.ok == false)')::text;
end $$;
S
echo "IMPORT E2E PASSED"
