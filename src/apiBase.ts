// Runtime backend selection. Which backend the site talks to is decided when the page loads,
// from a tiny settings file (see bootstrap.ts), so switching between Apps Script and Supabase
// never needs a rebuild or a Netlify deploy.
//
//   { "backend": "supabase", "apiUrl": "https://<ref>.supabase.co/functions/v1/game-api" }
//   { "backend": "appsscript" }
//
// With no settings file configured the site behaves exactly as before (Apps Script + Firestore).

export type RuntimeBackend = { backend: "supabase" | "appsscript"; apiUrl: string };

declare global {
  interface Window {
    __LL_BACKEND__?: RuntimeBackend;
  }
}

/** Supabase game-api URL when the runtime settings (or the legacy build flag) select it, else "". */
export function runtimeApiUrl(): string {
  const runtime = typeof window !== "undefined" ? window.__LL_BACKEND__ : undefined;
  if (runtime) return runtime.backend === "supabase" ? runtime.apiUrl.replace(/\/+$/, "") : "";
  return String((import.meta as any).env?.VITE_GAME_API_URL || "").replace(/\/+$/, "");
}

export function usingSupabaseBackend(): boolean {
  return runtimeApiUrl() !== "";
}
