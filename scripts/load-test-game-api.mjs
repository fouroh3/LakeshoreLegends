#!/usr/bin/env node
/**
 * Rehearsal load test THROUGH the deployed game-api (network + Edge Function + database).
 * Run it only against the NEW backend, before go-live. It starts a throwaway battle for one pair of
 * homerooms, has many virtual students act at once, checks the numbers add up, then ends the battle.
 * It changes HP/boss state, so re-import a fresh snapshot (promote --replace) before the real battle.
 *
 *   TEACHER_PASSCODE='...' node scripts/load-test-game-api.mjs --api https://<ref>.supabase.co/functions/v1/game-api \
 *       --leader 8-1 --pair 8-2 --users 60 --seconds 60
 */
import process from "node:process";

const args = process.argv.slice(2);
const opt = (n, d = "") => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : d; };
const api = opt("--api").replace(/\/+$/, "");
const leader = opt("--leader", "8-1"), pair = opt("--pair", "");
const users = Number(opt("--users", "60")), seconds = Number(opt("--seconds", "60"));
const region = opt("--region", ""); // e.g. ca-central-1 : pins the Edge Function region (query param, no CORS preflight)
const baseline = Number(opt("--baseline", "10")); // sequential requests before the concurrent run
const passcode = process.env.TEACHER_PASSCODE || "";
if (!api || !passcode) { console.error("Need --api <url> and TEACHER_PASSCODE in the environment."); process.exit(2); }

const failReasons = {}; const stats = {}; const serverMs = []; const regions = {};
const record = (name, ms, ok) => { (stats[name] ||= { ms: [], fail: 0 }); stats[name].ms.push(ms); if (!ok) stats[name].fail += 1; };
async function call(name, action, body, method = "POST") {
  const t0 = performance.now();
  let json = null, ok = false;
  try {
    const res = await fetch(`${api}?action=${action}&_=${Date.now()}${region ? `&forceFunctionRegion=${region}` : ""}`, {
      signal: AbortSignal.timeout(15000), method, headers: method === "POST" ? { "Content-Type": "text/plain;charset=UTF-8" } : undefined, body: method === "POST" ? JSON.stringify(body) : undefined,
    });
    json = await res.json();
    const st = /handler;dur=([\d.]+)/.exec(res.headers.get("server-timing") || "");
    if (st) serverMs.push(Number(st[1]));
    const rg = res.headers.get("x-ll-region"); if (rg) regions[rg] = (regions[rg] || 0) + 1;
    ok = res.ok && json && json.ok !== false;
  } catch (e) { ok = false; json = { error: `network/timeout: ${e && e.name}` }; }
  if (!ok) { const k = `${name}: ${String((json && json.error) || 'http error').slice(0, 120)}`; failReasons[k] = (failReasons[k] || 0) + 1; }
  record(name, performance.now() - t0, ok);
  return { ok, json };
}
const pct = (arr, p) => { const s = [...arr].sort((a, b) => a - b); return s.length ? Math.round(s[Math.min(s.length - 1, Math.floor((p / 100) * s.length))]) : 0; };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const login = await call("teacher login", "battleteacherlogin", { passcode });
if (!login.ok) { console.error("Teacher login failed:", login.json); process.exit(1); }
const token = login.json.teacherToken;

// Sequential baseline: one request at a time shows pure round-trip cost (network + function), no queueing.
if (baseline > 0) {
  const t = [];
  for (let i = 0; i < baseline; i++) { const t0 = performance.now(); await fetch(`${api}?action=ping&_=${Date.now()}${region ? `&forceFunctionRegion=${region}` : ""}`).then((r) => r.text()); t.push(performance.now() - t0); }
  console.log(`Sequential ping x${baseline}: first ${Math.round(t[0])} ms, then p50 ${pct(t.slice(1), 50)} ms, max ${pct(t.slice(1), 100)} ms`);
}

const roster = await (await fetch(`${api}?action=roster`)).text();
const lines = roster.trim().split(/\r?\n/).slice(1).map((l) => l.split('","').map((c) => c.replace(/^"|"$/g, "")));
const homerooms = [leader, ...(pair ? [pair] : [])];
const students = lines.filter((c) => homerooms.includes(c[2])).map((c) => ({ id: c[0], homeroom: c[2], guild: c[3] })).filter((s) => s.guild);
if (!students.length) { console.error("No students with guilds in", homerooms.join(", ")); process.exit(1); }

const BOSS_HP = 1_000_000;
const start = await call("battle start", "battleteacherstart", { homeroom: leader, ...(pair ? { pairTo: pair } : {}), quest: "LOAD TEST", turn: "GUILD", bossHP: BOSS_HP, teacherToken: token });
if (!start.ok) { console.error("Could not start the test battle:", start.json); process.exit(1); }
const control = (await (await fetch(`${api}?action=battlecontrol`)).json());
const row = (control.rows || control.battles || []).find((r) => r.homeroom === leader) || {};
const sessionId = row.activeBattleSessionId || row.sessionId || start.json.sessionId;
const bossInstanceId = row.bossInstanceId || start.json.bossInstanceId;
const bossKey = row.bossKey || start.json.bossKey;
if (!sessionId || !bossInstanceId) { console.error("Could not find the battle session/boss in the response.", { start: start.json, row }); process.exit(1); }

let bossApplied = 0, run = 0;
const stopAt = Date.now() + seconds * 1000;
async function virtualStudent(n) {
  const me = students[n % students.length];
  while (Date.now() < stopAt) {
    const roll = Math.random(); const rid = `lt-${n}-${run++}-${Math.random().toString(36).slice(2, 8)}`;
    if (roll < 0.55) await call("hp log", "log", { sessionId, studentId: me.id, delta: Math.random() < 0.5 ? -1 : 1, note: "load test", requestId: rid });
    else if (roll < 0.85) { const r = await call("boss attack", "bossdelta", { requestId: rid, bossInstanceId, bossKey, delta: -1, round: 1, homeroom: me.homeroom, guild: me.guild }); if (r.ok) bossApplied += 1; }
    else await call("guild action", "guildaction", { sessionId, homeroom: me.homeroom, guild: me.guild, round: 1, guildAction: "ATTACK", event: { requestId: rid, amount: 1, targets: [] } });
    await sleep(150 + Math.random() * 600);
  }
}
console.log(`Running ${users} virtual students for ${seconds}s across ${homerooms.join(" + ")} ...`);
await Promise.all(Array.from({ length: users }, (_, n) => virtualStudent(n)));

const boss = (await call("boss state", "bossstate&bossInstanceId=" + encodeURIComponent(bossInstanceId), {}, "GET")).json;
const expected = BOSS_HP - bossApplied, actual = Number(boss?.boss?.currentHP);
const ended = await call("battle end", "battleteacherend", { sessionId, teacherToken: token });
if (!ended.ok) console.error("Could not end the test battle:", ended.json);

console.log(`\nServer-side handler time (inside the function): p50 ${pct(serverMs, 50)} ms, p95 ${pct(serverMs, 95)} ms, max ${pct(serverMs, 100)} ms; regions seen: ${JSON.stringify(regions)}`);
if (Object.keys(failReasons).length) console.log("\nFailure reasons:", JSON.stringify(failReasons, null, 1));
console.log("\naction            calls   fail    p50ms   p95ms   p99ms   max");
let failures = 0;
for (const [name, s] of Object.entries(stats)) {
  failures += s.fail;
  console.log(`${name.padEnd(16)} ${String(s.ms.length).padStart(6)} ${String(s.fail).padStart(6)} ${String(pct(s.ms, 50)).padStart(8)} ${String(pct(s.ms, 95)).padStart(7)} ${String(pct(s.ms, 99)).padStart(7)} ${String(pct(s.ms, 100)).padStart(6)}`);
}
console.log(`\nBoss HP: expected ${expected} (= ${BOSS_HP} - ${bossApplied} accepted attacks), actual ${actual}  ->  ${expected === actual ? "MATCH" : "MISMATCH"}`);
const slow = Object.values(stats).some((s) => s.ms.length >= 20 && pct(s.ms, 95) > 800); // one-off calls (login, start, end) are reported but not judged
console.log(failures === 0 && expected === actual && !slow ? "\nRESULT: PASS" : `\nRESULT: FAIL (failures=${failures}, boss ${expected === actual ? "ok" : "mismatch"}, p95>800ms=${slow})`);
process.exit(failures === 0 && expected === actual && !slow ? 0 : 1);
