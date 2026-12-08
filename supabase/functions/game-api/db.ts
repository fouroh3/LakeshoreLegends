// Minimal PostgREST RPC client. Replaces @supabase/supabase-js so the function boots fast (no big npm
// import on every cold isolate) and every call is exactly one keep-alive HTTPS request to the database API.
export function createClient(url: string, serviceKey: string, _opts?: unknown) {
  const base = url.replace(/\/+$/, "") + "/rest/v1/rpc/";
  const headers = { apikey: serviceKey, Authorization: `Bearer ${serviceKey}`, "Content-Type": "application/json" };
  return {
    async rpc(fn: string, args?: Record<string, unknown>) {
      const res = await fetch(base + fn, { method: "POST", headers, body: JSON.stringify(args ?? {}) });
      const raw = await res.text();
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
