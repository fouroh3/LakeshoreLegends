#!/usr/bin/env bash
# Applies every migration to a fresh scratch database, then runs supabase/tests/*.test.sql.
# Usage: PGHOST=/tmp PGPORT=54329 PGUSER=postgres supabase/tests/run.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
db="ll_test_$$"
psql -v ON_ERROR_STOP=1 -q -d postgres -c "create database $db" >/dev/null
trap 'psql -q -d postgres -c "drop database if exists $db" >/dev/null' EXIT
psql -v ON_ERROR_STOP=1 -q -d "$db" -f "$here/00_supabase_stub.sql" >/dev/null
for f in "$here"/../migrations/*.sql; do
  echo "migration: $(basename "$f")"
  psql -v ON_ERROR_STOP=1 -q -d "$db" -f "$f" >/dev/null
done
for f in "$here"/*.test.sql; do
  echo "test: $(basename "$f")"
  psql -v ON_ERROR_STOP=1 -q -d "$db" -f "$f"
done
echo "ALL SQL TESTS PASSED"
