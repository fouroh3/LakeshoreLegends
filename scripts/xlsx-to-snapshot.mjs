#!/usr/bin/env node
/**
 * Turn a downloaded copy of the game spreadsheet (Google Sheets: File > Download > Microsoft Excel)
 * into a snapshot JSON for stage-sheets-snapshot.mjs. Read-only: it only reads the .xlsx you give it.
 *
 *   node scripts/xlsx-to-snapshot.mjs --input LakeshoreLegends.xlsx --output snapshot.json [--guild-actions guildActions.json]
 *
 * Row numbers are preserved exactly (row 1 is the header), because a class-sheet row number IS the
 * student's roster slot. Dates become ISO text; everything else keeps its raw value.
 */
import { readFileSync, writeFileSync, existsSync } from "node:fs";
import { resolve } from "node:path";
import process from "node:process";
import XLSX from "xlsx";

const args = process.argv.slice(2);
const option = (name) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : ""; };
const input = option("--input"), output = option("--output") || "snapshot.json";
if (!input) { console.error("Usage: node scripts/xlsx-to-snapshot.mjs --input <file.xlsx> --output <snapshot.json> [--guild-actions <guildActions.json>]"); process.exit(2); }

const workbook = XLSX.read(readFileSync(resolve(input)), { cellDates: true });
const sheets = {};
for (const name of workbook.SheetNames) {
  const ws = workbook.Sheets[name];
  const range = ws["!ref"] ? XLSX.utils.decode_range(ws["!ref"]) : null;
  // Keep row 1 at index 0 even when the used range starts lower.
  const matrix = XLSX.utils.sheet_to_json(ws, { header: 1, raw: true, defval: "", blankrows: true, range: range ? { s: { r: 0, c: 0 }, e: range.e } : undefined });
  sheets[name] = matrix.map((row) => row.map((v) => (v instanceof Date ? v.toISOString() : typeof v === "boolean" ? (v ? "TRUE" : "FALSE") : v == null ? "" : v)));
}
const snapshot = { label: `xlsx export of ${input}`, exportedAt: new Date().toISOString(), sheets, firestore: {} };
const ga = option("--guild-actions");
if (ga) {
  if (!existsSync(resolve(ga))) { console.error(`Guild actions file not found: ${ga}`); process.exit(2); }
  snapshot.firestore.guildActions = JSON.parse(readFileSync(resolve(ga), "utf8"));
}
writeFileSync(resolve(output), JSON.stringify(snapshot));
console.log(JSON.stringify({ output: resolve(output), sheets: Object.fromEntries(Object.entries(sheets).map(([n, m]) => [n, Math.max(0, m.length - 1)])), guildActions: (snapshot.firestore.guildActions || []).length }, null, 2));
