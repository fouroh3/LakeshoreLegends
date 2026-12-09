#!/usr/bin/env node
/**
 * Read-only comparison of the LIVE Apps Script API against the NEW Supabase game-api.
 * It only sends GET requests (the same ones the website sends) and diffs the answers, so any
 * difference between "what the Sheet says" and "what Supabase says" is listed exactly.
 * Run it right after promoting a fresh snapshot, while the live game is idle.
 *
 *   node scripts/compare-backends.mjs --old <apps script /exec url> --new https://<ref>.supabase.co/functions/v1/game-api
 */
import process from "node:process";

const args = process.argv.slice(2);
const opt = (n) => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : ""; };
const oldUrl = opt("--old"), newUrl = opt("--new").replace(/\/+$/, "");
if (!oldUrl || !newUrl) { console.error("Usage: node scripts/compare-backends.mjs --old <apps-script-url> --new <game-api-url>"); process.exit(2); }

const VOLATILE = new Set(["now", "ts", "lastUpdated", "updatedAt", "hpLastWriteIso", "xpLastWriteIso", "openNonce", "generatedAt", "adminApiVersion", "message", "backend"]);
const KEY_FIELDS = ["studentId", "StudentID", "homeroom", "bossInstanceId", "guild", "id", "key", "skillId"];

function parseCsv(text) {
  const rows = []; let row = [], cur = "", q = false;
  for (let i = 0; i < text.length; i += 1) {
    const c = text[i];
    if (q) { if (c === '"') { if (text[i + 1] === '"') { cur += '"'; i += 1; } else q = false; } else cur += c; }
    else if (c === '"') q = true; else if (c === ",") { row.push(cur); cur = ""; }
    else if (c === "\n" || c === "\r") { if (c === "\r" && text[i + 1] === "\n") i += 1; row.push(cur); rows.push(row); row = []; cur = ""; }
    else cur += c;
  }
  if (cur || row.length) { row.push(cur); rows.push(row); }
  const [head, ...body] = rows.filter((r) => r.some((x) => x !== ""));
  return body.map((r) => Object.fromEntries(head.map((h, i) => [h.trim(), (r[i] || "").trim()])));
}
function canon(v) {
  if (Array.isArray(v)) {
    const items = v.map(canon);
    const keyed = items.every((x) => x && typeof x === "object" && KEY_FIELDS.some((k) => k in x));
    return keyed ? items.sort((a, b) => JSON.stringify(KEY_FIELDS.map((k) => a[k])).localeCompare(JSON.stringify(KEY_FIELDS.map((k) => b[k])))) : items;
  }
  if (v && typeof v === "object") return Object.fromEntries(Object.keys(v).filter((k) => !VOLATILE.has(k) && !/(updatedat|lastupdated|timestamp)$/i.test(k)).sort().map((k) => [k, canon(v[k])]));
  if (typeof v === "string" && v.trim() !== "" && !Number.isNaN(Number(v))) return Number(v);
  return v;
}
function diff(a, b, path, out) {
  if (out.length >= 25) return;
  if (JSON.stringify(a) === JSON.stringify(b)) return;
  if (Array.isArray(a) && Array.isArray(b)) {
    if (a.length !== b.length) out.push(`${path}: ${a.length} items live vs ${b.length} in Supabase`);
    for (let i = 0; i < Math.min(a.length, b.length); i += 1) diff(a[i], b[i], `${path}[${i}]`, out);
  } else if (a && b && typeof a === "object" && typeof b === "object") {
    for (const k of new Set([...Object.keys(a), ...Object.keys(b)])) {
      if (!(k in a)) out.push(`${path}.${k}: only in Supabase (${JSON.stringify(b[k]).slice(0, 60)})`);
      else if (!(k in b)) out.push(`${path}.${k}: only in live (${JSON.stringify(a[k]).slice(0, 60)})`);
      else diff(a[k], b[k], `${path}.${k}`, out);
    }
  } else out.push(`${path}: live ${JSON.stringify(a)} vs Supabase ${JSON.stringify(b)}`);
}
async function get(base, action, csv) {
  const res = await fetch(`${base}${base.includes("?") ? "&" : "?"}action=${action}&_=${Date.now()}`, { redirect: "follow" });
  const text = await res.text();
  return csv ? parseCsv(text) : JSON.parse(text);
}

const checks = [["roster", true], ["hp", false], ["xpstate", false], ["skillsnapshot", false], ["battlecontrol", false], ["guildtotals", false]];
let bad = 0;
for (const [action, csv] of checks) {
  try {
    const [a, b] = await Promise.all([get(oldUrl, action, csv), get(newUrl, action, csv)]);
    const out = [];
    diff(canon(a), canon(b), action, out);
    if (out.length) { bad += 1; console.log(`DIFFERENT  ${action}`); out.forEach((l) => console.log("    " + l)); }
    else console.log(`same       ${action}`);
  } catch (error) { bad += 1; console.log(`ERROR      ${action}: ${error.message}`); }
}
console.log(bad ? `\n${bad} endpoint(s) differ. Paste this output back so the differences can be explained.` : "\nAll compared endpoints match.");
process.exit(bad ? 1 : 0);
