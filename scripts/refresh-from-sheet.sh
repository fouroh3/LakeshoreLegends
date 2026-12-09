#!/usr/bin/env bash
# One command to refresh the NEW backend from a fresh copy of the live Sheet (read-only on the Sheet side).
# Usage:  scripts/refresh-from-sheet.sh "/path/to/Lakeshore Legends Game Spreadsheet.xlsx"
# It asks once for the Supabase secret key (hidden) and nothing is stored. It stops at the first problem.
set -euo pipefail
cd "$(dirname "$0")/.."
xlsx="${1:-$HOME/Downloads/Lakeshore Legends Game Spreadsheet.xlsx}"
[ -f "$xlsx" ] || { echo "Cannot find the spreadsheet: $xlsx"; exit 2; }
ref=fizausrzgmbleznvwnpv
export SUPABASE_URL="https://$ref.supabase.co"
if [ -z "${SUPABASE_SERVICE_ROLE_KEY:-}" ]; then read -rs -p "Supabase secret key (hidden): " SUPABASE_SERVICE_ROLE_KEY; echo; export SUPABASE_SERVICE_ROLE_KEY; fi
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
echo "1/6 Reading Firestore guild actions (read-only)"; node scripts/export-firestore-guildactions.mjs --output "$work/guildActions.json"
echo "2/6 Converting the spreadsheet"; node scripts/xlsx-to-snapshot.mjs --input "$xlsx" --output "$work/snapshot.json" --guild-actions "$work/guildActions.json"
echo "3/6 Validating"; node scripts/stage-sheets-snapshot.mjs validate --input "$work/snapshot.json"
echo "4/6 Staging"; out="$(node scripts/stage-sheets-snapshot.mjs stage --input "$work/snapshot.json" --project-ref $ref --apply | tee /dev/stderr)"
id="$(printf '%s' "$out" | grep -Eo '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | tail -1)"
[ -n "$id" ] || { echo "Could not find the snapshot id in the output."; exit 1; }
node scripts/stage-sheets-snapshot.mjs review --snapshot "$id" --reviewer "Claude refresh" --project-ref $ref
echo "5/6 Replacing the live data in the NEW backend with this snapshot"; node scripts/stage-sheets-snapshot.mjs promote --snapshot "$id" --project-ref $ref --replace --apply
echo "6/6 Checking it matches the Sheet"; node scripts/stage-sheets-snapshot.mjs reconcile --snapshot "$id" --project-ref $ref
echo "DONE: paste everything above back to Claude."
