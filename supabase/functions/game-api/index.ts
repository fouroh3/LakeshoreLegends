import { createClient } from "npm:@supabase/supabase-js@2";

const projectUrl = Deno.env.get("SUPABASE_URL");
const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
if (!projectUrl || !serviceRoleKey) throw new Error("Missing Supabase server secrets.");

const db = createClient(projectUrl, serviceRoleKey, {
  auth: { persistSession: false, autoRefreshToken: false },
});
const corsHeaders = {
  "Access-Control-Allow-Origin": Deno.env.get("GAME_API_ALLOWED_ORIGIN") || "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "GET,POST,OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json; charset=utf-8" },
  });
}
function csvCell(value: unknown) {
  const text = String(value == null ? "" : value);
  return '"' + text.replace(/"/g, '""') + '"';
}
function asNumber(value: unknown, fallback = 0) {
  const number = Number(value);
  return Number.isFinite(number) ? number : fallback;
}
function normalizeId(value: unknown) {
  return String(value == null ? "" : value).trim().replace(/\s+/g, "").toUpperCase();
}
async function parseBody(request: Request) {
  const raw = await request.text();
  if (!raw) return {};
  if (raw.trim().startsWith("{")) return JSON.parse(raw);
  return Object.fromEntries(new URLSearchParams(raw));
}
async function oneRow(query: any) {
  const { data, error } = await query;
  if (error) throw error;
  return Array.isArray(data) ? (data[0] || null) : data;
}
function camelBattleControl(row: any) {
  const turn = String(row.turn || "BOSS").toUpperCase();
  return {
    homeroom: row.homeroom || "",
    status: row.status || "",
    quest: row.quest || "",
    round: row.round || 1,
    turn,
    pairTo: row.pair_to || "",
    leaderHomeroom: row.leader_homeroom || "",
    activeBattleSessionId: row.active_battle_session_id || "",
    sessionId: row.active_battle_session_id || "",
    bossKey: row.boss_key || "",
    bossInstanceId: row.boss_instance_id || "",
    currentStateSummary: row.current_state_summary || "",
    lastUpdated: row.last_updated || "",
    guildAttacks: turn === "GUILD" ? "OPEN" : "CLOSED",
  };
}
async function requireActiveBattle(homeroom: string, sessionId: string) {
  const row = await oneRow(
    db.from("battle_controls")
      .select("*")
      .eq("homeroom", homeroom)
      .eq("active_battle_session_id", sessionId)
      .maybeSingle()
  );
  if (!row || String(row.status).toUpperCase() !== "ACTIVE") {
    throw new Error("No active battle is available for this homeroom.");
  }
  return row;
}
async function assertBossAttackAllowed(body: any) {
  const homeroom = String(body.homeroom || "").trim();
  const bossInstanceId = String(body.bossInstanceId || "").trim();
  const round = Math.floor(asNumber(body.round));
  if (!homeroom || !bossInstanceId) throw new Error("Missing battle context.");
  const control = await oneRow(
    db.from("battle_controls").select("*").eq("homeroom", homeroom).limit(1)
  );
  if (!control || String(control.status).toUpperCase() !== "ACTIVE") {
    throw new Error("No active battle is available for this homeroom.");
  }
  if (String(control.turn).toUpperCase() !== "GUILD") throw new Error("Boss attacks are closed during Boss Turn.");
  if (round !== Number(control.round)) throw new Error("This attack belongs to a different round.");
  if (String(control.boss_instance_id || "") !== bossInstanceId) throw new Error("Boss does not match the active battle.");
  return control;
}

async function getRosterCsv() {
  const { data: students, error: studentError } = await db.from("students")
    .select("student_id,first_name,last_name,display_name,homeroom,guild,portrait_url,roster_status");
  if (studentError) throw studentError;
  const { data: states, error: stateError } = await db.from("player_state")
    .select("student_id,base_attributes,bonus_attributes,roster_skills,purchased_skills,inventory,companion_url,companion_status");
  if (stateError) throw stateError;
  const stateById = new Map((states || []).map((row: any) => [row.student_id, row]));
  const header = ["StudentID","First Name","Last Name","Homeroom","Guild","STR","DEX","CON","INT","WIS","CHA","STR_Bonus","DEX_Bonus","CON_Bonus","INT_Bonus","WIS_Bonus","CHA_Bonus","Skills","Inventory","PortraitURL","CompanionURL","CompanionStatus"];
  const rows = (students || [])
    .filter((student: any) => String(student.roster_status).toUpperCase() === "ACTIVE")
    .map((student: any) => {
      const state: any = stateById.get(student.student_id) || {};
      const base = state.base_attributes || {};
      const bonus = state.bonus_attributes || {};
      const attrs = ["STR","DEX","CON","INT","WIS","CHA"];
      const values = [
        student.student_id,
        student.first_name,
        student.last_name,
        student.homeroom,
        student.guild,
        ...attrs.map((key) => asNumber(base[key] ?? base[key.toLowerCase()])),
        ...attrs.map((key) => asNumber(bonus[key] ?? bonus[key.toLowerCase()])),
        [...(state.roster_skills || []), ...(state.purchased_skills || [])].join(";"),
        Array.isArray(state.inventory) ? state.inventory.join(";") : state.inventory,
        student.portrait_url,
        state.companion_url,
        state.companion_status,
      ];
      return values.map(csvCell).join(",");
    });
  return [header.map(csvCell).join(","), ...rows].join("\r\n");
}

async function routeGet(action: string, url: URL) {
  if (!action || action === "ping") return json({ ok: true, message: "Lakeshore Legends Supabase API is live", now: new Date().toISOString() });
  if (action === "roster") {
    return new Response(await getRosterCsv(), {
      headers: { ...corsHeaders, "Content-Type": "text/csv; charset=utf-8" },
    });
  }
  if (action === "hp") {
    const { data, error } = await db.from("player_state").select("student_id,base_hp,current_hp").order("student_id");
    if (error) throw error;
    return json({ ok: true, hp: (data || []).map((row: any) => ({ studentId: row.student_id, baseHP: row.base_hp, currentHP: row.current_hp })), now: new Date().toISOString() });
  }
  if (action === "bossstate") {
    const instanceId = url.searchParams.get("bossInstanceId") || "";
    const bossKey = url.searchParams.get("bossKey") || "";
    if (!instanceId) throw new Error("Missing bossInstanceId.");
    let boss = await oneRow(db.from("boss_instances").select("*").eq("boss_instance_id", instanceId).maybeSingle());
    if (!boss && bossKey) {
      const { error } = await db.from("boss_instances").insert({
        boss_instance_id: instanceId,
        boss_key: bossKey,
        boss_name: bossKey.replace(/_/g, " ").toLowerCase().replace(/\b\w/g, (letter: string) => letter.toUpperCase()),
        max_hp: 2000,
        current_hp: 2000,
      });
      if (error) throw error;
      boss = await oneRow(db.from("boss_instances").select("*").eq("boss_instance_id", instanceId).maybeSingle());
    }
    if (!boss) throw new Error("Boss instance not found.");
    return json({ ok: true, boss: { bossInstanceId: boss.boss_instance_id, bossKey: boss.boss_key, bossName: boss.boss_name, maxHP: boss.max_hp, currentHP: boss.current_hp, updatedAt: boss.updated_at } });
  }
  if (action === "battlecontrol") {
    const { data, error } = await db.from("battle_controls").select("*").order("homeroom");
    if (error) throw error;
    return json({ ok: true, rows: (data || []).map(camelBattleControl), now: new Date().toISOString() });
  }
  if (action === "battlecontext") {
    const homeroom = url.searchParams.get("homeroom") || "";
    const row = await oneRow(db.from("battle_controls").select("*").eq("homeroom", homeroom).maybeSingle());
    if (!row) throw new Error("Homeroom not found in Battle_Control: " + homeroom);
    const leader = row.leader_homeroom || row.homeroom;
    const leaderRow = leader === row.homeroom ? row : await oneRow(db.from("battle_controls").select("*").eq("homeroom", leader).maybeSingle());
    return json({ ok: true, homeroom: row.homeroom, leaderHomeroom: leader, activeBattleSessionId: leaderRow?.active_battle_session_id || "", bossKey: leaderRow?.boss_key || "", bossInstanceId: leaderRow?.boss_instance_id || "", round: leaderRow?.round || 1, turn: leaderRow?.turn || "BOSS", quest: leaderRow?.quest || "", status: leaderRow?.status || "", now: new Date().toISOString() });
  }
  if (action === "versions") {
    return json({ ok: true, adminApiVersion: "supabase-v1", hpLastWriteIso: "", xpLastWriteIso: "", now: new Date().toISOString() });
  }
  if (action === "guildtotals") {
    const homeroom = url.searchParams.get("homeroom") || "";
    let query = db.from("students").select("homeroom,guild,player_state(base_hp,current_hp)").eq("roster_status", "ACTIVE");
    if (homeroom) query = query.eq("homeroom", homeroom);
    const { data, error } = await query;
    if (error) throw error;
    const totals = new Map<string, any>();
    for (const row of data || []) {
      const state = Array.isArray((row as any).player_state) ? (row as any).player_state[0] : (row as any).player_state;
      if (!state) continue;
      const key = row.homeroom + "|" + (row.guild || "Unguilded");
      const total = totals.get(key) || { UpdatedAt: new Date().toISOString(), Homeroom: row.homeroom, Guild: row.guild || "Unguilded", Members: 0, TotalBaseHP: 0, TotalCurrentHP: 0 };
      total.Members += 1;
      total.TotalBaseHP += state.base_hp;
      total.TotalCurrentHP += state.current_hp;
      totals.set(key, total);
    }
    const rows = [...totals.values()].map((row) => ({ ...row, PctHP: row.TotalBaseHP ? row.TotalCurrentHP / row.TotalBaseHP : 0 }));
    return json({ ok: true, rows, updatedAt: new Date().toISOString() });
  }
  if (action === "xpstate") {
    const row = await oneRow(db.from("store_settings").select("*").eq("id", true).maybeSingle());
    if (!row) throw new Error("Store settings are not configured.");
    return json({ ok: true, storeLocked: row.store_locked, windowLabel: row.window_label, xpPerPoint: row.xp_per_point, skillTokenCost: row.skill_token_cost, maxPointsPerOpen: row.max_points_per_open, openNonce: row.open_nonce, now: new Date().toISOString(), xpLastWriteIso: row.updated_at });
  }
  if (action === "finalexaminerstate") {
    const raidId = url.searchParams.get("raidId") || "final_examiner_2026";
    const [classes, bosses, events] = await Promise.all([
      db.from("final_examiner_classes").select("*").eq("raid_id", raidId).order("class_key"),
      db.from("final_examiner_bosses").select("*").eq("raid_id", raidId).order("boss_key"),
      db.from("final_examiner_events").select("*").eq("raid_id", raidId).order("created_at", { ascending: false }).limit(80),
    ]);
    if (classes.error) throw classes.error;
    if (bosses.error) throw bosses.error;
    if (events.error) throw events.error;
    const mapClass = (row: any) => ({ classKey: row.class_key, label: row.label, startingHP: row.starting_hp, currentHP: row.current_hp, updatedAt: row.updated_at });
    const mapBoss = (row: any) => ({ bossKey: row.boss_key, bossName: row.boss_name, maxHP: row.max_hp, currentHP: row.current_hp, locked: row.locked, defeated: row.defeated, updatedAt: row.updated_at });
    const mapEvent = (row: any) => ({ timestamp: row.created_at, classKey: row.class_key, classLabel: (classes.data || []).find((entry: any) => entry.class_key === row.class_key)?.label || "", action: row.action, targetBossKey: row.target_boss_key, targetBossName: (bosses.data || []).find((entry: any) => entry.boss_key === row.target_boss_key)?.boss_name || "", requestedAmount: row.requested_amount, appliedAmount: row.applied_amount, overkillLost: row.overkill_lost, classHPAfter: row.class_hp_after, bossHPAfter: row.boss_hp_after });
    const classRows = classes.data || [];
    const bossRows = bosses.data || [];
    const eventRows = events.data || [];
    const minions = bossRows.filter((boss: any) => boss.boss_key !== "FINAL_EXAMINER");
    const finalBoss = bossRows.find((boss: any) => boss.boss_key === "FINAL_EXAMINER");
    const allMinionsDefeated = minions.length > 0 && minions.every((boss: any) => boss.defeated || boss.current_hp <= 0);
    const phase = finalBoss && finalBoss.defeated ? "VICTORY" : allMinionsDefeated ? "FINAL_EXAMINER" : "MINIONS";
    return json({ ok: true, raidId, active: classRows.length > 0 && bossRows.length > 0, phase, classes: classRows.map(mapClass), bosses: bossRows.map(mapBoss), events: eventRows.map(mapEvent), latestEvent: eventRows.length ? mapEvent(eventRows[0]) : null, updatedAt: new Date().toISOString() });
  }
  return json({ ok: false, error: "API action not migrated yet: " + action }, 501);
}

async function routePost(action: string, body: any) {
  if (action === "bossdelta") {
    await assertBossAttackAllowed(body);
    const { data, error } = await db.rpc("apply_boss_delta", {
      p_request_id: String(body.requestId || ""),
      p_boss_instance_id: String(body.bossInstanceId || ""),
      p_boss_key: String(body.bossKey || ""),
      p_delta: Math.trunc(asNumber(body.delta)),
      p_action_type: String(body.actionType || "ATTACK"),
      p_round: Math.floor(asNumber(body.round)) || null,
      p_homeroom: String(body.homeroom || ""),
      p_guild: String(body.guild || ""),
      p_source: String(body.source || ""),
    });
    if (error) throw error;
    return json(data);
  }
  if (action === "log" || action === "logbatch") {
    const sessionId = String(body.sessionId || "");
    const entries = action === "log"
      ? [{ studentId: body.studentId, delta: body.delta, note: body.note }]
      : body.entries;
    if (!sessionId) throw new Error("Missing sessionId.");
    const { data: controls, error: controlsError } = await db.from("battle_controls")
      .select("homeroom,active_battle_session_id,status")
      .eq("active_battle_session_id", sessionId)
      .eq("status", "ACTIVE");
    if (controlsError) throw controlsError;
    if (!controls?.length) throw new Error("No active battle is available for this session.");
    const allowedHomerooms = new Set(controls.map((row: any) => row.homeroom));
    const ids = (entries || []).map((entry: any) => normalizeId(entry.studentId));
    const { data: owners, error: ownerError } = await db.from("students")
      .select("student_id,homeroom")
      .in("student_id", ids);
    if (ownerError) throw ownerError;
    if ((owners || []).length !== ids.length || owners.some((row: any) => !allowedHomerooms.has(row.homeroom))) {
      throw new Error("HP entries do not match the active battle roster.");
    }
    const { data, error } = await db.rpc("apply_hp_batch", {
      p_request_id: String(body.requestId || ""),
      p_session_id: sessionId,
      p_entries: entries,
      p_note: String(body.note || ""),
    });
    if (error) throw error;
    return json(data);
  }
  return json({ ok: false, error: "API action not migrated yet: " + action }, 501);
}

Deno.serve(async (request: Request) => {
  if (request.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  try {
    const url = new URL(request.url);
    const action = String(url.searchParams.get("action") || "").toLowerCase();
    if (request.method === "GET") return await routeGet(action, url);
    if (request.method === "POST") return await routePost(action, await parseBody(request));
    return json({ ok: false, error: "Method not allowed." }, 405);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    return json({ ok: false, error: message }, 400);
  }
});

