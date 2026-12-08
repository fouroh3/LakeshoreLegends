# Supabase migration

## Safety boundary

This branch is a parallel build from the pre-migration main revision. It does not change the deployed Netlify site, Apps Script web app, Google Sheets, Firebase, or Cloudflare R2. Do not merge or configure a production Supabase URL until the migration checklist below is complete.

## What the current game uses

The app currently has several backends:

- Google Sheets through one Google Apps Script web app for roster/player state, HP, bosses, XP, skills, inventory, abilities, store settings, battle control, archives, and the Final Examiner.
- Firebase Firestore for guild action state/history.
- Cloudflare R2 for student media files; the Apps Script stores configuration and public URLs.
- Netlify serves the React/Vite app. GoDaddy may continue to own the domain and DNS; neither needs to host the database.

The round based battle's boss writes currently use <code>LockService.getScriptLock()</code> in Apps Script, a single script-wide mutex around spreadsheet edits. That explains why concurrent writes can time out even though it does not prove the spreadsheet itself is crashing. The Supabase transaction functions below update one boss row and its event record atomically, with request-id deduplication handled in the same database transaction.

## Initial Postgres model

supabase/migrations/20261208120000_initial_game_schema.sql creates the first normalized model:

| Existing data | Supabase tables |
| --- | --- |
| Master, student roster | students |
| HP_State, XP and skill state, Player_State | player_state |
| HP_Log, Boss_Log | hp_transactions, boss_events |
| Boss_State | boss_instances |
| Battle_Control and battle lifecycle | battle_controls, battle_sessions |
| Firestore guildActions collection | guild_actions, guild_action_events |
| XP/skill/item/ability transaction sheets | corresponding transaction tables |
| Archived_Roster and roster changes | archived_roster, roster_transactions |
| Store_Control / XP_Control | store_settings |
| Final Examiner config/state/log sheets | final_examiner_* tables |
| Media configuration and student URLs | app_settings and student URL fields; media blobs stay in R2 |

Two initial database functions are included for the high traffic operations: apply_boss_delta and apply_hp_batch. They use row-level locking, atomic state-plus-log writes, and durable idempotency receipts. The Supabase service-role key must remain server-side; exposed tables have RLS enabled and no browser-facing table grants.

## Cutover sequence

1. Provision a dedicated Supabase project and store its project URL and service-role key as server secrets. The React app must never contain the service-role key.
2. Finish a parity matrix for every Apps Script read/write action and the Firestore guild-action functions. Port the remaining admin, store, skill, archive, rollover, teacher-session, and media-configuration flows.
3. Export a reviewed snapshot of the source sheets and Firestore battle-control state. Do not use this branch to write to the live game.
4. Import a staging snapshot and compare row counts, student IDs, HP totals, XP balances, inventory, boss HP, battle-control rows, and log counts. Keep R2 media URLs intact.
5. Verify public read access, teacher-only controls, allowed guild actions, idempotency, concurrent attacks, and rollback behavior against staging.
6. After a battle ends, pause writes briefly, export and import the final delta, switch the Netlify environment variable to the Supabase Edge Function, and verify totals before resuming.
7. Keep the Google Sheet export as a read-only backup until the new backend has carried a complete school cycle.

## GoDaddy and Netlify

No GoDaddy hosting move is required. Keep the frontend on Netlify and keep the GoDaddy domain/DNS pointed at Netlify. Supabase will be a separate backend endpoint. If desired, the frontend can move hosts later without changing the database or domain owner.

## Current readiness

The database schema and transactional core are staged on this branch. The project itself is not provisioned from this workspace, and production data has not been copied. The feature is not enabled in the app. The next code phase is the remaining API parity layer and a staging import tool; only then is it ready for a controlled post-battle cutover.
