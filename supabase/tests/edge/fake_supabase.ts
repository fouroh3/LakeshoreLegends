export const calls: any[] = [];
const sessions = new Set<string>();
export function createClient() {
  return { rpc: async (fn: string, args: any) => {
    calls.push([fn, args]);
    if (fn === "api_teacher_session_create") { sessions.add(args.p_hash); return { data: null, error: null }; }
    if (fn === "api_teacher_session_valid") return { data: sessions.has(args.p_hash), error: null };
    if (fn === "api_teacher_login_blocked") return { data: false, error: null };
    if (fn === "api_roster_rows") return { data: [{ StudentID: "8-1-001", Name: 'Ada "A" L', Homeroom: "8-1" }], error: null };
    if (fn === "api_final_examiner_exists") return { data: false, error: null };
    if (fn === "api_boss_delta") return { data: { ok: true, currentHP: 1 }, error: null };
    if (fn === "api_battle_start") return { data: { ok: true, sessionId: "s" }, error: null };
    return { data: { ok: true }, error: null };
  } };
}
