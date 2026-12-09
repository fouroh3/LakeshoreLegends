#!/usr/bin/env bash
# Supabase enables pg_safeupdate: UPDATE/DELETE without WHERE fails at runtime. The scratch Postgres used for
# tests does not, so this lint catches it statically. Fails if any such statement exists in the migrations.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here/../migrations"
out="$(python3 "$here/lint_safeupdate.py" 2>&1 || true)"
echo "$out"
echo "$out" | grep -q "^0 statements without WHERE" || { echo "LINT FAILED: add an explicit WHERE (use 'where true')"; exit 1; }
echo "SAFEUPDATE LINT PASSED"
