export const calls: any[] = [];
const sessions = new Set<string>();
export function createClient() {
  return { rpc: async (fn: string, args: any) => {
    calls.push([fn, args]);
    if (fn === "api_teacher_session_create") { sessions.add(args.p_hash); return { data: null, error: null }; }
    if (fn === "api_teacher_session_valid") return { data: sessions.has(args.p_hash), error: null };
    if (fn === "api_student_login" || fn === "api_student_register") { if (args.p.password !== "goodpass1" || (fn === "api_student_register" && args.p.code !== "GOODCD")) return { data: { ok: false, error: "no match" }, error: null }; sessions.add("student:" + args.p.tokenHash); return { data: { ok: true, studentId: "8-1-001" }, error: null }; }
    if (fn === "api_student_session_resolve") return { data: sessions.has("student:" + args.p_hash) ? "8-1-001" : null, error: null };
    if (fn === "api_teacher_shared_login" || fn === "api_teacher_account_login" || fn === "api_teacher_account_set_password") {
      if (args.p.email !== "t@cbe.ab.ca") return { data: { ok: false, error: "not allowed" }, error: null };
      sessions.add(args.p.tokenHash); return { data: { ok: true, email: args.p.email }, error: null };
    }
    if (fn === "api_teacher_login_blocked") return { data: false, error: null };
    if (fn === "api_roster_rows") return { data: [{ StudentID: "8-1-001", Name: 'Ada "A" L', Homeroom: "8-1" }], error: null };
    if (fn === "api_final_examiner_exists") return { data: false, error: null };
    if (fn === "api_boss_delta") return { data: { ok: true, currentHP: 1 }, error: null };
    if (fn === "api_battle_start") return { data: { ok: true, sessionId: "s" }, error: null };
    return { data: { ok: true }, error: null };
  } };
}
