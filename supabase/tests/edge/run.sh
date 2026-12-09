#!/usr/bin/env bash
# Router/auth tests for the game-api Edge Function with a fake database client (no network, no real project).
set -euo pipefail
d="$(cd "$(dirname "$0")" && pwd)"; tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cp "$d"/../../functions/game-api/*.ts "$tmp"/; echo "export * from \"./fake.ts\";" > "$tmp/db.ts"; cp "$d/fake_supabase.ts" "$tmp/fake.ts"; sed 's#./fake_supabase.ts#./fake.ts#; s#../../functions/game-api/index.ts#./index.ts#' "$d/router.test.ts" > "$tmp/t.ts"
echo '{"nodeModulesDir":"none","imports":{"npm:@supabase/supabase-js@2":"./fake.ts"}}' > "$tmp/deno.json"
cd "$tmp" && deno run -A t.ts
