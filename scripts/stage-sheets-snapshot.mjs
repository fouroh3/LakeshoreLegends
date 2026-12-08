#!/usr/bin/env node
/**
 * Stage exported Sheets/Firestore data into Supabase private staging tables.
 * Dry-run is the default. This never writes to Google Sheets, Apps Script,
 * Firebase, or the current game.
 *
 * Input JSON: { "label": "...", "sheets": { "Master": [{...}] },
 *               "firestore": { "guildActions": [{ "id": "...", "data": {...} }] } }
 * Matrix exports are accepted too: arrays whose first row contains headers.
 */
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import process from "node:process";

const args = process.argv.slice(2);
function option(name) {
  const index = args.indexOf(name);
  return index >= 0 ? args[index + 1] : "";
}
const inputPath = option("--input");
const apply = args.includes("--apply");
const label = option("--label") || "manual staging snapshot";
if (!inputPath) {
  console.error("Usage: node scripts/stage-sheets-snapshot.mjs --input <snapshot.json> [--label <text>] [--apply]");
  process.exit(2);
}

function normalizeKey(value) {
  return String(value == null ? "" : value).trim().toLowerCase().replace(/[^a-z0-9]/g, "");
}
function rowsFrom(value) {
  if (!Array.isArray(value) || value.length === 0) return [];
  if (Array.isArray(value[0])) {
    const headers = value[0].map((item) => String(item == null ? "" : item).trim());
    return value.slice(1).map((row) => Object.fromEntries(
      headers.map((header, index) => [header, row[index] == null ? "" : row[index]])
    )).filter((row) => Object.values(row).some((cell) => String(cell == null ? "" : cell).trim() !== ""));
  }
  return value.filter((row) => row && typeof row === "object" && !Array.isArray(row));
}
function field(row, ...aliases) {
  const indexed = new Map(Object.entries(row).map(([name, value]) => [normalizeKey(name), value]));
  for (const alias of aliases) {
    const value = indexed.get(normalizeKey(alias));
    if (value != null && String(value).trim() !== "") return String(value).trim();
  }
  return "";
}
function validateSnapshot(snapshot) {
  const issues = [];
  const sheets = snapshot && snapshot.sheets;
  if (!sheets || typeof sheets !== "object" || Array.isArray(sheets)) {
    throw new Error("Snapshot must contain a sheets object.");
  }
  const normalized = Object.fromEntries(Object.entries(sheets).map(([name, rows]) => [name, rowsFrom(rows)]));
  if (!normalized.Master || !normalized.Master.length) issues.push("Master sheet is missing or empty.");
  if (!normalized.HP_State || !normalized.HP_State.length) issues.push("HP_State is missing or empty.");

  const masterIds = (normalized.Master || []).map((row) => field(row, "StudentID", "ID", "Student Id")).filter(Boolean);
  if (masterIds.length !== new Set(masterIds).size) issues.push("Master contains duplicate student IDs.");
  if ((normalized.Master || []).length && !masterIds.length) issues.push("Master has no StudentID/ID column values.");

  for (const row of normalized.HP_State || []) {
    const id = field(row, "StudentID", "ID", "Student Id");
    const base = Number(field(row, "BaseHP") || 20);
    const current = Number(field(row, "CurrentHP") || base);
    if (!id) issues.push("HP_State contains a row without a student ID.");
    if (!Number.isInteger(base) || base < 1 || base > 20 || !Number.isInteger(current) || current < 0 || current > base) {
      issues.push("HP_State has invalid HP values for " + (id || "(missing ID)") + ".");
    }
  }
  const bossIds = (normalized.Boss_State || []).map((row) => field(row, "BossInstanceId", "BossInstanceID")).filter(Boolean);
  if (bossIds.length !== new Set(bossIds).size) issues.push("Boss_State contains duplicate boss instance IDs.");

  const firestore = snapshot.firestore && typeof snapshot.firestore === "object" ? snapshot.firestore : {};
  for (const [collectionName, documents] of Object.entries(firestore)) {
    if (!Array.isArray(documents)) issues.push("Firestore collection " + collectionName + " must be an array.");
    else if (documents.some((document) => !document || !String(document.id || "").trim())) {
      issues.push("Firestore collection " + collectionName + " contains a document without an ID.");
    }
  }
  const counts = Object.fromEntries(Object.entries(normalized).map(([name, rows]) => [name, rows.length]));
  const firestoreCounts = Object.fromEntries(Object.entries(firestore).map(([name, rows]) => [name, Array.isArray(rows) ? rows.length : 0]));
  return { normalized, firestore, counts, firestoreCounts, issues };
}

async function supabaseRequest(url, serviceKey, path, init) {
  const response = await fetch(url.replace(/\/+$/, "") + "/rest/v1/" + path, {
    ...(init || {}),
    headers: {
      apikey: serviceKey,
      Authorization: "Bearer " + serviceKey,
      "Content-Type": "application/json",
      ...((init && init.headers) || {}),
    },
  });
  const text = await response.text();
  if (!response.ok) {
    throw new Error("Supabase staging request failed (" + response.status + "): " + text.slice(0, 500));
  }
  return text ? JSON.parse(text) : null;
}

const snapshotPath = resolve(inputPath);
const snapshot = JSON.parse(await readFile(snapshotPath, "utf8"));
const checked = validateSnapshot(snapshot);
const report = {
  label: snapshot.label || label,
  source: snapshotPath,
  dryRun: !apply,
  sheets: checked.counts,
  firestore: checked.firestoreCounts,
  issues: checked.issues,
};
if (checked.issues.length) {
  console.error(JSON.stringify(report, null, 2));
  process.exit(1);
}
if (!apply) {
  console.log(JSON.stringify(report, null, 2));
  process.exit(0);
}
const supabaseUrl = process.env.SUPABASE_URL;
const serviceKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
if (!supabaseUrl || !serviceKey) {
  console.error("Set SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY in the shell for --apply. Never put the service-role key in the frontend.");
  process.exit(2);
}

const batch = await supabaseRequest(supabaseUrl, serviceKey, "legacy_import_batches?select=snapshot_id", {
  method: "POST",
  headers: { Prefer: "return=representation" },
  body: JSON.stringify({
    source_label: snapshot.label || label,
    sheet_counts: { sheets: checked.counts, firestore: checked.firestoreCounts },
    status: "staged",
  }),
});
const snapshotId = batch && batch[0] && batch[0].snapshot_id;
if (!snapshotId) throw new Error("Supabase did not return a staging snapshot ID.");

async function insertChunks(table, rows, conflict) {
  for (let start = 0; start < rows.length; start += 500) {
    await supabaseRequest(supabaseUrl, serviceKey, table + "?on_conflict=" + conflict, {
      method: "POST",
      headers: { Prefer: "resolution=merge-duplicates,return=minimal" },
      body: JSON.stringify(rows.slice(start, start + 500)),
    });
  }
}
const sheetRows = [];
for (const [sheetName, rows] of Object.entries(checked.normalized)) {
  rows.forEach((row, index) => sheetRows.push({
    snapshot_id: snapshotId,
    sheet_name: sheetName,
    source_row: index + 2,
    row_data: row,
  }));
}
const firestoreRows = [];
for (const [collectionName, documents] of Object.entries(checked.firestore)) {
  if (!Array.isArray(documents)) continue;
  for (const document of documents) {
    firestoreRows.push({
      snapshot_id: snapshotId,
      collection_name: collectionName,
      document_id: String(document.id),
      row_data: document.data && typeof document.data === "object" ? document.data : document,
    });
  }
}
await insertChunks("legacy_sheet_rows", sheetRows, "snapshot_id,sheet_name,source_row");
await insertChunks("legacy_firestore_rows", firestoreRows, "snapshot_id,collection_name,document_id");
await supabaseRequest(supabaseUrl, serviceKey, "legacy_import_batches?snapshot_id=eq." + encodeURIComponent(snapshotId), {
  method: "PATCH",
  headers: { Prefer: "return=minimal" },
  body: JSON.stringify({ status: "validated" }),
});
console.log(JSON.stringify({
  ...report,
  dryRun: false,
  snapshotId,
  stagedSheetRows: sheetRows.length,
  stagedFirestoreRows: firestoreRows.length,
}, null, 2));

