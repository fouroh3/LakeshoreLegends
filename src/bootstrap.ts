// Entry point: resolve which backend to use, then load the app. Everything that reads API URLs
// (hpApi, bossApi, data, ...) is imported only after window.__LL_BACKEND__ is set.
import type { RuntimeBackend } from "./apiBase";

const CONFIG_URL = String((import.meta as any).env?.VITE_BACKEND_CONFIG_URL || "").trim();
const CACHE_KEY = "ll:backend:v1";
const CACHE_MAX_AGE_MS = 7 * 24 * 60 * 60 * 1000;
const FETCH_TIMEOUT_MS = 2500;

function parse(raw: any): RuntimeBackend | null {
  if (!raw || typeof raw !== "object") return null;
  if (raw.backend === "appsscript") return { backend: "appsscript", apiUrl: "" };
  if (raw.backend === "supabase" && /^https:\/\//i.test(String(raw.apiUrl || ""))) {
    return { backend: "supabase", apiUrl: String(raw.apiUrl), region: String(raw.region || "ca-central-1") };
  }
  return null;
}

async function resolveBackend(): Promise<RuntimeBackend | null> {
  if (!CONFIG_URL) return null;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FETCH_TIMEOUT_MS);
  try {
    const res = await fetch(`${CONFIG_URL}${CONFIG_URL.includes("?") ? "&" : "?"}_=${Date.now()}`, {
      cache: "no-store",
      signal: controller.signal,
    });
    if (!res.ok) throw new Error(String(res.status));
    const parsed = parse(await res.json());
    if (!parsed) throw new Error("bad settings");
    try {
      localStorage.setItem(CACHE_KEY, JSON.stringify({ at: Date.now(), value: parsed }));
    } catch (_) {
      /* private mode: no cache */
    }
    return parsed;
  } catch (_) {
    // Settings unreachable: keep the last known good choice so a device never flips backends by accident.
    try {
      const cached = JSON.parse(localStorage.getItem(CACHE_KEY) || "null");
      if (cached && Date.now() - Number(cached.at) < CACHE_MAX_AGE_MS) return parse(cached.value);
    } catch (_) {
      /* ignore */
    }
    return null;
  } finally {
    clearTimeout(timer);
  }
}

// Pin game-api calls to the region next to the database (query parameter: no CORS preflight, no extra header).
function pinRegion(backend: RuntimeBackend) {
  if (backend.backend !== "supabase" || !backend.region || typeof window.fetch !== "function") return;
  const base = backend.apiUrl.replace(/\/+$/, "");
  const region = encodeURIComponent(backend.region);
  const original = window.fetch.bind(window);
  window.fetch = ((input: RequestInfo | URL, init?: RequestInit) => {
    if (typeof input === "string" && input.startsWith(base) && !input.includes("forceFunctionRegion=")) {
      input += (input.includes("?") ? "&" : "?") + `forceFunctionRegion=${region}`;
    }
    return original(input as any, init);
  }) as typeof window.fetch;
}

resolveBackend()
  .then((backend) => {
    if (backend) {
      window.__LL_BACKEND__ = backend;
      pinRegion(backend);
    }
  })
  .finally(() => {
    void import("./main");
  });
