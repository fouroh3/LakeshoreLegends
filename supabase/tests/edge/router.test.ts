import { calls } from "./fake_supabase.ts";
let handler: any;
(Deno as any).serve = (h: any) => { handler = h; };
Deno.env.set("SUPABASE_URL", "http://x"); Deno.env.set("SUPABASE_SERVICE_ROLE_KEY", "k");
const hash = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode("pass")))).map(b=>b.toString(16).padStart(2,"0")).join("");
Deno.env.set("TEACHER_PASSCODE_SHA256", hash);
await import("../../functions/game-api/index.ts");
const call = async (method: string, qs: string, body?: any, ct = "application/json") => {
  const r = await handler(new Request("http://f/game-api?" + qs, { method, body: body === undefined ? undefined : (typeof body === "string" ? body : JSON.stringify(body)), headers: { "content-type": ct } }));
  const t = await r.text(); try { return JSON.parse(t); } catch { return t; }
};
const eq = (a: any, b: any, m: string) => { if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(m + ": " + JSON.stringify(a)); };
eq((await call("GET", "action=ping")).ok, true, "ping");
const csv = await call("GET", "action=roster"); if (!String(csv).includes('"Ada ""A"" L"')) throw new Error("csv " + csv);
eq((await call("POST", "", { action: "bossdelta", requestId: "r", delta: -1 })).currentHP, 1, "bossdelta via body action");
eq((await call("POST", "", "action=log&studentId=8-1-001&delta=-1", "application/x-www-form-urlencoded")).ok, true, "form log");
eq((await call("POST", "action=battleteacherstart", { homeroom: "8-1" })).ok, false, "teacher required");
const bad = await call("POST", "action=battleteacherlogin", { passcode: "nope" }); eq(bad.ok, false, "bad pass");
const good = await call("POST", "action=battleteacherlogin", { passcode: "pass" }); eq(good.ok, true, "login"); 
const st = await call("POST", "action=battleteacherstart", { homeroom: "8-1", teacherToken: good.teacherToken });
eq([st.ok, st.teacherToken === good.teacherToken], [true, true], "start with token");
const last = calls.filter((c) => c[0] === "api_battle_start").pop(); eq(last[1].p.teacherToken, undefined, "token stripped");
eq((await call("GET", "action=guildactions&sessionId=s1")).ok, true, "guildactions");
eq((await call("POST", "action=startfinalexaminerraid", { raidId: "r" })).ok, true, "fe alias first start public");
await call("POST", "action=guildaction", { sessionId: "s", homeroom: "8-1", guild: "Blades", round: 1, guildAction: "ATTACK", event: { requestId: "e1", amount: 3 } });
eq(calls.filter((c) => c[0] === "api_guild_action_submit").pop()[1].p.action, "ATTACK", "guild action reaches SQL");
eq((await call("GET", "action=nope")).ok, false, "unknown");
console.log("ROUTER TESTS PASSED");
