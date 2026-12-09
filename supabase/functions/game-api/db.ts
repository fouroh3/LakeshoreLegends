// Minimal PostgREST RPC client. Replaces @supabase/supabase-js so the function boots fast (no big npm
// import on every cold isolate) and every call is exactly one keep-alive HTTPS request to the database API.
export function createClient(url: string, serviceKey: string, _opts?: unknown) {
  const base = url.replace(/\/+$/, "") + "/rest/v1/rpc/";
  const headers = { apikey: serviceKey, Authorization: `Bearer ${serviceKey}`, "Content-Type": "application/json" };
  return {
    async rpc(fn: string, args?: Record<string, unknown>) {
      // A stalled connection must never hang a button press. Calls that carry a requestId are idempotent
      // on the database side, so one retry after a timeout/connection error is safe for them.
      const idempotent = !!((args as any)?.p?.requestId || (args as any)?.p?.request_id);
      const body0 = JSON.stringify(args ?? {});
      let res: Response | null = null, raw = "";
      for (let attempt = 0; attempt < (idempotent ? 2 : 1); attempt++) {
        try {
          res = await fetch(base + fn, { method: "POST", headers, body: body0, signal: AbortSignal.timeout(attempt === 0 ? 4000 : 8000) });
          raw = await res.text();
          break;
        } catch (e) {
          res = null;
          if (attempt === (idempotent ? 1 : 0)) return { data: null, error: { message: "Database timed out, please try again." } };
        }
      }
      if (!res) return { data: null, error: { message: "Database timed out, please try again." } };
      let body: any = null;
      if (raw) { try { body = JSON.parse(raw); } catch { body = raw; } }
      if (!res.ok) {
        const message = (body && typeof body === "object" && (body.message || body.error)) || `Database error (${res.status})`;
        return { data: null, error: { message: String(message) } };
      }
      return { data: body, error: null };
    },
  };
}
