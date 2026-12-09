# Go-live and fallback runbook (Supabase backend)

Production = Apps Script + Firestore until the steps below are done. Nothing here touches the live Sheet.

## Verified so far
- 24/24 reconcile checks on the imported Sheet data; SQL, import, router and lint tests pass.
- Real-network load test (30 students, 45 s, ca-central-1): 0 failures, student-action p95 ~340 ms, max ~1 s, boss HP exact.

## Before the battle (needs a fresh export, because the load tests changed HP and boss state)
1. Export the Sheet to xlsx and the Firestore guildActions, then: `xlsx-to-snapshot` -> `stage` -> `review` -> `promote --replace` -> `reconcile` -> `compare-backends`. Reconcile must be 24/24.
2. Decide store state (promoted locked) and make sure no battle is ACTIVE in the Sheet.

## Runtime switch (no rebuild, no Netlify deploy)
1. Put a file `config/backend.json` on the public R2 bucket (uploaded by hand):
   - Supabase: `{"backend":"supabase","apiUrl":"https://fizausrzgmbleznvwnpv.supabase.co/functions/v1/game-api"}`
   - Optional `"region"` (default `ca-central-1`) pins the function next to the database; the site adds it to every game-api call.
   - Fallback: `{"backend":"appsscript"}`
   Serve it with a short cache (`Cache-Control: max-age=30`) and CORS allowing the site origin.
2. Set `VITE_BACKEND_CONFIG_URL` to that file's URL in the ONE merge/deploy to main.
3. To fall back during a battle: upload the `appsscript` file. Pages pick it up on next load (within about 30 s plus a reload). Battle state lives in whichever backend was active, so only switch between battles.

## One merge, one deploy (needs Daniel's explicit go)
Merge `codex/supabase-migration` to main once, with no branch deploys or previews. Then set `GAME_API_ALLOWED_ORIGIN` to the site origin (currently `*`).

## After
Reset the DB password used during setup; change the teacher passcode after battle week; set Firestore rules to deny-all only once nothing reads Firestore.
