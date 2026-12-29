// Lakeshore Legends game-api: Supabase Edge Function that replaces the Apps Script web app.
// Same URL shape as the Apps Script endpoint: ?action=<name> on GET or POST, parameters in the
// query string or body (JSON or form-encoded). Every state change is a single Postgres function
// call (one transaction). The service-role key never leaves this function.
import { createClient } from "./db.ts";

const projectUrl = Deno.env.get("SUPABASE_URL");
const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
if (!projectUrl || !serviceRoleKey) throw new Error("Missing Supabase server secrets.");

const db = createClient(projectUrl, serviceRoleKey, {
  auth: { persistSession: false, autoRefreshToken: false },
});

const TOKEN_TTL_SECONDS = 12 * 60 * 60;
const allowedOrigin = Deno.env.get("GAME_API_ALLOWED_ORIGIN") || "*";
const corsHeaders = {
  "Access-Control-Allow-Origin": allowedOrigin,
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "GET,POST,OPTIONS",
  "Access-Control-Max-Age": "86400",
  "Access-Control-Expose-Headers": "Server-Timing, x-ll-region",
};

type Json = Record<string, unknown>;
class ApiError extends Error {}

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" },
  });
}
function text(body: string, type = "text/plain; charset=utf-8") {
  return new Response(body, { status: 200, headers: { ...corsHeaders, "Content-Type": type, "Cache-Control": "no-store" } });
}
const now = () => new Date().toISOString();
const norm = (v: unknown) => String(v == null ? "" : v).trim();
const truthy = (v: unknown) => ["1", "true", "yes", "y", "on"].includes(norm(v).toLowerCase());

async function sha256Hex(value: string) {
  const bytes = new TextEncoder().encode(value);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(digest)).map((b) => b.toString(16).padStart(2, "0")).join("");
}
function randomToken() {
  const bytes = crypto.getRandomValues(new Uint8Array(32));
  return "t3_" + Array.from(bytes).map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function rpc(fn: string, args?: Json) {
  const { data, error } = await db.rpc(fn, args);
  if (error) throw new ApiError(error.message || "Database error.");
  return data;
}

// ---------------------------------------------------------------------------
// Request parsing (query string wins over body, as in the Apps Script)
// ---------------------------------------------------------------------------
async function parseBody(request: Request): Promise<Json> {
  if (request.method !== "POST") return {};
  const raw = (await request.text()).trim();
  if (!raw) return {};
  if (raw.startsWith("{") || raw.startsWith("[")) {
    try {
      const parsed = JSON.parse(raw);
      return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? parsed : {};
    } catch (_) {
      return {};
    }
  }
  return Object.fromEntries(new URLSearchParams(raw));
}

// ---------------------------------------------------------------------------
// Teacher authorization: shared passcode -> server-issued token (hash stored, 12 h).
// The passcode hash lives in the TEACHER_PASSCODE_SHA256 function secret.
// ---------------------------------------------------------------------------
function clientKey(request: Request) {
  const forwarded = request.headers.get("x-forwarded-for") || request.headers.get("cf-connecting-ip") || "";
  return forwarded.split(",")[0].trim() || "unknown";
}

async function verifyTeacher(request: Request, args: Json): Promise<{ token: string }> {
  const token = norm(args.teacherToken);
  const passcode = norm(args.passcode);
  if (token && (await rpc("api_teacher_session_valid", { p_hash: await sha256Hex(token) })) === true) return { token };

  const configured = (Deno.env.get("TEACHER_PASSCODE_SHA256") || "").trim().toLowerCase();
  const client = clientKey(request);
  if (passcode && configured) {
    if ((await rpc("api_teacher_login_blocked", { p_client: client })) === true) {
      throw new ApiError("Too many failed teacher logins. Wait a few minutes and try again.");
    }
    if ((await sha256Hex(passcode)) === configured) {
      const next = randomToken();
      await rpc("api_teacher_session_create", { p_hash: await sha256Hex(next), p_ttl_seconds: TOKEN_TTL_SECONDS });
      return { token: next };
    }
    await rpc("api_teacher_login_failed", { p_client: client });
  }
  throw new ApiError("Teacher authorization failed.");
}

// ---------------------------------------------------------------------------
// Student sessions (world): school email + password -> server-issued token (hash stored).
// ---------------------------------------------------------------------------
const STUDENT_TTL_SECONDS = 8 * 60 * 60;

async function verifyStudent(args: Json): Promise<string> {
  const token = norm(args.studentToken);
  if (!token) throw new ApiError("Sign in to the world first.");
  const studentId = await rpc("api_student_session_resolve", { p_hash: await sha256Hex(token) });
  if (!studentId || typeof studentId !== "string") throw new ApiError("Your session has ended. Sign in again.");
  return studentId;
}

function stripAuth(args: Json): Json {
  const copy = { ...args };
  delete copy.studentToken;
  delete copy.teacherToken;
  delete copy.passcode;
  delete copy.action;
  return copy;
}

// ---------------------------------------------------------------------------
// Action tables. GET: public reads. POST: student writes. TEACHER: needs a valid teacher.
// ---------------------------------------------------------------------------
const csvCell = (v: unknown) => '"' + String(v == null ? "" : v).replace(/"/g, '""') + '"';
const ROSTER_COLUMNS = [
  "StudentID", "Name", "Homeroom", "Guild", "Strength", "Dexterity", "Constitution", "Intelligence", "Wisdom", "Charisma",
  "STR_Bonus", "DEX_Bonus", "CON_Bonus", "INT_Bonus", "WIS_Bonus", "CHA_Bonus", "Skills", "Inventory", "PortraitURL", "CompanionURL", "CompanionStatus",
];

const publicGet: Record<string, (a: Json) => Promise<unknown>> = {
  versions: () => rpc("api_versions"),
  hp: () => rpc("api_hp_all"),
  bossstate: (a) => rpc("api_boss_state", { p_instance: norm(a.bossInstanceId), p_key: norm(a.bossKey) }),
  finalexaminerstate: (a) => rpc("api_final_examiner_state", { p_raid: norm(a.raidId) }),
  battlecontrol: () => rpc("api_battle_control"),
  // Everything the student battle page refreshes, in one request (one function invocation).
  battlepoll: async () => {
    const [control, hp] = await Promise.all([rpc("api_battle_control"), rpc("api_hp_all")]);
    const live = new Map<string, string>();
    for (const row of ((control as Json)?.rows as Json[]) || []) {
      const id = norm(row.bossInstanceId);
      if (id && ["ACTIVE", "PAUSED"].includes(norm(row.status))) live.set(id, norm(row.bossKey));
    }
    const bosses: Json = {};
    await Promise.all([...live].map(async ([id, key]) => {
      try {
        bosses[id] = await rpc("api_boss_state", { p_instance: id, p_key: key });
      } catch (_) {
        // One missing boss must not blank the whole page.
      }
    }));
    return { ok: true, control, hp, bosses };
  },
  xpstate: () => rpc("api_xp_state"),
  gamerules: () => rpc("api_game_rules"),
  xpsummary: (a) => rpc("api_xp_summary", { p: { studentId: a.studentId, includeHistory: truthy(a.includeHistory), includeAttributes: truthy(a.includeAttributes) } }),
  skillsummary: (a) => rpc("api_skill_summary", { p: { studentId: a.studentId, includeHistory: truthy(a.includeHistory) } }),
  skillsnapshot: () => rpc("api_skill_snapshot"),
  guildtotals: (a) => rpc("api_guild_totals", { p_homeroom: norm(a.homeroom) }),
  recomputeguildtotals: (a) => rpc("api_guild_totals", { p_homeroom: norm(a.homeroom) }),
  battleguildtotals: async () => ({ ok: false, disabled: true, error: "Battle_GuildTotals has been disabled for performance." }),
  recomputebattleguildtotals: async () => ({ ok: false, disabled: true, error: "Battle_GuildTotals has been disabled for performance." }),
  battlecontext: (a) => rpc("api_battle_context", { p_homeroom: norm(a.homeroom) }),
  guildactions: (a) => rpc("api_guild_actions_get", { p_session: norm(a.sessionId) }),
  ensure: async () => ({ ok: true, ensured: true, now: now() }),
};

// action -> RPC for student-facing writes (no teacher token)
const publicPost: Record<string, string> = {
  log: "api_hp_log",
  logbatch: "api_hp_log",
  bossdelta: "api_boss_delta",
  spendxp: "api_spend_xp",
  purchaseskill: "api_purchase_skill",
  finalexamineraction: "api_final_examiner_action",
  guildaction: "api_guild_action_submit",
};

// action -> RPC for signed-in student actions (world). studentId is always taken from the
// student session, never from the request. The progression thread adds its routes here.
const studentPost: Record<string, string> = {
  progressionstate: "api_progression_state",
  studenthero: "api_student_hero",
  progressionmarkdeedsseen: "api_mark_deeds_seen",
  progressionrankupskill: "api_rank_up_skill",
  progressionunlocktechnique: "api_unlock_technique",
  progressionequipitem: "api_equip_item",
  progressionuseskillgate: "api_use_skill_gate",
  progressionstarttrial: "api_start_trial",
  progressionsubmittrial: "api_submit_trial",
  worldstateget: "api_world_state_get",
  worldstateput: "api_world_state_put",
  worldspendxp: "api_world_spend_xp",
  worldshrinestatus: "api_shrine_status",
  worldtrialcatalog: "api_trial_catalog",
  worldbountyboard: "api_bounty_board",
  worldacceptbounty: "api_accept_bounty",
  worldcontent: "api_content_published",
};

// action -> RPC for teacher/admin writes (valid teacher token or passcode required)
const teacherPost: Record<string, string> = {
  battleteacherstart: "api_battle_start",
  battleteacheradvance: "api_battle_advance",
  battleteachersetturn: "api_battle_set_turn",
  battleteacherpause: "api_battle_pause",
  battleteacherresume: "api_battle_resume",
  battleteacherend: "api_battle_end",
  adminimportstudents: "api_admin_import_students",
  adminassignguildbatch: "api_admin_assign_guild_batch",
  admincurrencysnapshot: "api_admin_currency_snapshot",
  adminadjustcurrency: "api_admin_adjust_currency",
  adminyearrolloverpreview: "api_admin_rollover_preview",
  adminmigrateplayerstate: "api_admin_migrate_player_state",
  admininventorysnapshot: "api_admin_inventory_snapshot",
  adminadjustinventory: "api_admin_adjust_inventory",
  // Progression (world): teacher-recorded effort.
  adminawarddeed: "api_teacher_award_deed",
  admintrialbanks: "api_admin_trial_banks",
  adminsavetrialbank: "api_admin_save_trial_bank",
  admindeletetrialbank: "api_admin_delete_trial_bank",
  adminbounties: "api_admin_bounties",
  adminsavebounty: "api_admin_save_bounty",
  adminclosebounty: "api_admin_close_bounty",
  admincontentlist: "api_admin_content_list",
  admincontentsave: "api_admin_content_save",
  admincontentdelete: "api_admin_content_delete",
  adminworldstateget: "api_admin_world_state_get",
  adminworldstateset: "api_admin_world_state_set",
  adminstudentlist: "api_admin_student_list",
  adminstudentdetail: "api_admin_student_detail",
  adminstudentedit: "api_admin_student_edit",
  adminstudentaccount: "api_admin_student_account",
  adminstudentaudit: "api_admin_student_audit",
  adminteacheraccounts: "api_admin_teacher_accounts",
  adminsetteacher: "api_admin_set_teacher",
  adminissueworldcodes: "api_admin_issue_world_codes",
  adminworldcodestatus: "api_admin_world_code_status",
  adminupdatestudent: "api_admin_update_student",
  adminarchivestudent: "api_admin_archive_student",
  adminarchivedstudents: "api_admin_archived_students",
  adminrestorestudent: "api_admin_restore_student",
  admindeletearchivedstudent: "api_admin_delete_archived_student",
  adminabilitysnapshot: "api_admin_ability_snapshot",
  adminupdateabilities: "api_admin_update_abilities",
  adminadjustskill: "api_admin_adjust_skill",
  adminmovestudent: "api_admin_move_student",
  adminstoresnapshot: "api_admin_store_snapshot",
  adminupdatestore: "api_admin_update_store",
  adminsystemstatus: "api_admin_system_status",
  adminbalance: "api_admin_balance",
  adminsavebalance: "api_admin_save_balance",
  adminupdatecompanion: "api_admin_update_companion",
  // Live class raids (Lakeshore Legends World teacher console)
  raidsave: "api_raid_save",
  raidload: "api_raid_load",
  raidcommit: "api_raid_commit",
  raidroster: "api_raid_roster",
};
// RPCs that take no argument
const noArg = new Set(["api_admin_currency_snapshot", "api_admin_rollover_preview", "api_admin_migrate_player_state", "api_admin_inventory_snapshot",
  "api_admin_archived_students", "api_admin_store_snapshot", "api_admin_system_status"]);

async function runRpc(fn: string, args: Json) {
  return noArg.has(fn) ? await rpc(fn) : await rpc(fn, { p: args });
}

function withToken(result: unknown, token: string) {
  if (result && typeof result === "object" && !Array.isArray(result)) return { ...(result as Json), teacherToken: token };
  return { ok: true, result, teacherToken: token };
}

// ---------------------------------------------------------------------------
// Router
// ---------------------------------------------------------------------------
async function handle(request: Request): Promise<Response> {
  const url = new URL(request.url);
  const query: Json = Object.fromEntries(url.searchParams);
  const body = await parseBody(request);
  const args: Json = { ...body, ...query };
  const action = norm(args.action).toLowerCase();

  if (!action || action === "ping") return json({ ok: true, message: "Lakeshore Legends API is live", backend: "supabase", ts: now() });
  if (action === "options") return text("");

  // ---- reads ----
  if (action === "roster") {
    const rows = ((await rpc("api_roster_rows")) as Json[]) || [];
    const lines = [ROSTER_COLUMNS.map(csvCell).join(",")];
    for (const row of rows) lines.push(ROSTER_COLUMNS.map((c) => csvCell(row[c])).join(","));
    return text(lines.join("\r\n"), "text/csv; charset=utf-8");
  }
  if (publicGet[action] && request.method !== "POST") return json(await publicGet[action](args));
  if (publicGet[action] && !publicPost[action] && !teacherPost[action]) return json(await publicGet[action](args));

  // ---- student sign-in (world) ----
  // First sign-in or password reset: school email + new password + homeroom + one-time join code.
  // Every later sign-in: email + password. Passwords travel only in the POST body.
  if (action === "studentregister" || action === "studentlogin") {
    if (request.method !== "POST") throw new ApiError("Use POST for this action.");
    const token = randomToken();
    const base = { email: norm(body.email), password: typeof body.password === "string" ? body.password : "",
      tokenHash: await sha256Hex(token), ttlSeconds: STUDENT_TTL_SECONDS, client: clientKey(request) };
    const result = (action === "studentregister"
      ? await rpc("api_student_register", { p: { ...base, homeroom: norm(body.homeroom), code: norm(body.code) } })
      : await rpc("api_student_login", { p: base })) as Json;
    return json(result && result.ok === true ? { ...result, studentToken: token } : result);
  }
  if (action === "studentsignout") {
    const token = norm(args.studentToken);
    if (token) await rpc("api_student_sign_out", { p_hash: await sha256Hex(token) });
    return json({ ok: true });
  }
  // ---- relay admission (the presence/raid relay calls these; every answer but ok:true is a refusal) ----
  if (action === "relayverify") {
    if (request.method !== "POST") return json({ ok: false });
    const token = norm(body.token);
    if (!token) return json({ ok: false });
    const r = (await rpc("api_relay_verify", { p_hash: await sha256Hex(token), p_id: norm(body.id), p_room: norm(body.room) })) as Json;
    return json({ ok: r?.ok === true });
  }
  if (action === "relayverifyhost") {
    if (request.method !== "POST") return json({ ok: false });
    const token = norm(body.token);
    return json({ ok: !!token && (await rpc("api_teacher_session_valid", { p_hash: await sha256Hex(token) })) === true });
  }
  if (studentPost[action]) {
    if (request.method !== "POST") throw new ApiError("Use POST for this action.");
    const studentId = await verifyStudent(args);
    return json(await runRpc(studentPost[action], { ...stripAuth(args), studentId }));
  }

  // ---- teacher login ----
  if (action === "battleteacherlogin") {
    const verified = await verifyTeacher(request, args);
    return json({ ok: true, teacherToken: verified.token, expiresInSeconds: TOKEN_TTL_SECONDS, now: now() });
  }
  // Teacher accounts: school email + password. "teachersetup" sets the first password (or resets a
  // forgotten one) and needs the shared teacher passcode, which proves the person is a teacher
  // without sending any email. Both return the same teacherToken as battleteacherlogin.
  if (action === "teacherlogin" || action === "teachersetup") {
    if (request.method !== "POST") throw new ApiError("Use POST for this action.");
    const client = clientKey(request);
    if (action === "teachersetup") {
      const configured = (Deno.env.get("TEACHER_PASSCODE_SHA256") || "").trim().toLowerCase();
      if ((await rpc("api_teacher_login_blocked", { p_client: client })) === true) {
        throw new ApiError("Too many failed teacher logins. Wait a few minutes and try again.");
      }
      if (!configured || (await sha256Hex(norm(body.passcode))) !== configured) {
        await rpc("api_teacher_login_failed", { p_client: client });
        throw new ApiError("The teacher passcode was not right.");
      }
    }
    const token = randomToken();
    const payload = { email: norm(body.email), password: typeof body.password === "string" ? body.password : "",
      tokenHash: await sha256Hex(token), ttlSeconds: TOKEN_TTL_SECONDS, client };
    // A teacher can sign in with the shared teacher password (same secret as the passcode) or, once they
    // have set one up, their own password. Either way the email must be on the teacher allowlist.
    const configuredHash = (Deno.env.get("TEACHER_PASSCODE_SHA256") || "").trim().toLowerCase();
    const shared = action === "teacherlogin" && !!configuredHash && !!payload.password && (await sha256Hex(payload.password)) === configuredHash;
    const fn = action === "teachersetup" ? "api_teacher_account_set_password" : shared ? "api_teacher_shared_login" : "api_teacher_account_login";
    const result = (await rpc(fn, { p: payload })) as Json;
    return json(result && result.ok === true ? { ...result, teacherToken: token, now: now() } : result);
  }
  if (action === "battleteachersync") {
    const verified = await verifyTeacher(request, args);
    return json(withToken(await rpc("api_battle_sync"), verified.token));
  }

  // ---- final examiner start: open for first start, teacher required to restart ----
  if (action === "finalexaminerstart" || action === "startfinalexaminerraid") {
    const raid = norm(args.raidId) || "final_examiner_2026";
    let token = "";
    if ((await rpc("api_final_examiner_exists", { p_raid: raid })) === true) token = (await verifyTeacher(request, args)).token;
    const result = await rpc("api_final_examiner_start", { p: stripAuth(args) });
    return json(token ? withToken(result, token) : result);
  }

  // ---- student writes ----
  if (publicPost[action]) {
    if (request.method !== "POST") throw new ApiError("Use POST for this action.");
    const payload = stripAuth(args);
    if (action === "guildaction") {
      // The URL's action routes the request; the guild's own action (ATTACK/HEAL/...) travels as guildAction.
      payload.action = norm(body.guildAction) || (query.action ? norm(body.action) : "");
    }
    return json(await runRpc(publicPost[action], payload));
  }

  // ---- teacher / admin writes ----
  if (teacherPost[action]) {
    if (request.method !== "POST") throw new ApiError("Use POST for this action.");
    const verified = await verifyTeacher(request, args);
    // `actor` (the signed-in teacher's email) is always set by the server, never by the request.
    const actor = (await rpc("ll_teacher_actor", { p_hash: await sha256Hex(verified.token) })) as string;
    let result = await runRpc(teacherPost[action], { ...stripAuth(args), actor });
    if (teacherPost[action] === "api_admin_system_status" || teacherPost[action] === "api_admin_migrate_player_state") {
      // The admin page also expects its API version (must equal ADMIN_API_VERSION) and the image storage status.
      const { mediaStatus } = await import("./media.ts");
      result = { ...(result as Json), adminApiVersion: "2026-09-18.2", ...(await mediaStatus(db)) };
    }
    return json(withToken(result, verified.token));
  }

  // ---- media (R2). Files stay in R2; only configuration/URLs live in Postgres. ----
  if (["adminconfiguremedia", "adminupdatemediapublicurl", "adminuploadmedia"].includes(action)) {
    const verified = await verifyTeacher(request, args);
    const { handleMedia } = await import("./media.ts");
    return json(withToken(await handleMedia(action, stripAuth(args), db), verified.token));
  }
  if (action === "adminstartnewschoolyear") {
    const verified = await verifyTeacher(request, args);
    const result = (await rpc("api_admin_start_new_school_year", { p: stripAuth(args) })) as Json;
    return json(withToken(result, verified.token));
  }

  return json({ ok: false, error: `Unknown action: ${action}` });
}

const isolateStarted = Date.now();
let isolateRequests = 0;

Deno.serve(async (request: Request) => {
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: corsHeaders });
  const t0 = performance.now();
  const nth = ++isolateRequests;
  let response: Response;
  try {
    response = await handle(request);
  } catch (error) {
    // Application errors keep HTTP 200 + { ok:false, error } exactly like the Apps Script API.
    const message = error instanceof Error ? error.message : String(error);
    response = json({ ok: false, error: message });
  }
  // Timing so a slow request can be split into function time vs network time.
  const total = (performance.now() - t0).toFixed(1);
  const age = Math.round((Date.now() - isolateStarted) / 1000);
  response.headers.set("Server-Timing", `handler;dur=${total}, isolate;desc="req ${nth}, age ${age}s"`);
  response.headers.set("x-ll-region", Deno.env.get("SB_REGION") || Deno.env.get("DENO_REGION") || "unknown");
  return response;
});
