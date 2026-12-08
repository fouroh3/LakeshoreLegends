#!/usr/bin/env node
/**
 * Snapshot import pipeline for the Supabase migration. Nothing here touches Google Sheets, Apps Script,
 * Firebase or R2: it only reads a snapshot file you exported and writes to YOUR Supabase project.
 *
 *   node scripts/stage-sheets-snapshot.mjs validate  --input snapshot.json [--anonymize]
 *   node scripts/stage-sheets-snapshot.mjs stage     --input snapshot.json --project-ref REF [--anonymize] [--apply]
 *   node scripts/stage-sheets-snapshot.mjs review    --snapshot ID --reviewer "Name" --project-ref REF
 *   node scripts/stage-sheets-snapshot.mjs promote   --snapshot ID --project-ref REF [--replace] --apply
 *   node scripts/stage-sheets-snapshot.mjs reconcile --snapshot ID --project-ref REF
 *
 * stage and promote are dry-runs unless --apply is given. Environment (shell only, never committed):
 *   SUPABASE_URL                 https://<ref>.supabase.co
 *   SUPABASE_SERVICE_ROLE_KEY    the project's secret (service-role) key
 */
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import process from "node:process";
import { prepareSnapshot, buildStagingRows, snapshotSha256 } from "./lib/snapshot.mjs";

const [command, ...args] = process.argv.slice(2);
const option = (name) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : ""; };
const flag = (name) => args.includes(name);
const fail = (message, code = 2) => { console.error(message); process.exit(code); };

if (!["validate", "stage", "review", "promote", "reconcile"].includes(command)) {
  fail("Usage: node scripts/stage-sheets-snapshot.mjs <validate|stage|review|promote|reconcile> [options]  (see the header of this file)");
}

function connection() {
  const url = (process.env.SUPABASE_URL || "").replace(/\/+$/, "");
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY || "";
  const ref = option("--project-ref");
  if (!url || !key) fail("Set SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY in this shell. Never put the service-role key in the frontend or the repo.");
  if (!ref) fail("Pass --project-ref <your project ref>. It must match SUPABASE_URL, so the wrong project is never written to.");
  if (new URL(url).hostname !== `${ref}.supabase.co`) fail(`--project-ref ${ref} does not match SUPABASE_URL (${url}). Nothing was written.`);
  return { url, key };
}

async function rest(conn, path, init = {}) {
  const response = await fetch(`${conn.url}/rest/v1/${path}`, {
    ...init,
    // New-style sb_secret_ keys are not JWTs and go in apikey only; legacy service_role keys are JWTs and also go in Authorization.
    headers: { apikey: conn.key, ...(conn.key.startsWith("sb_") ? {} : { Authorization: `Bearer ${conn.key}` }), "Content-Type": "application/json", ...(init.headers || {}) },
  });
  const text = await response.text();
  if (!response.ok) throw new Error(`Supabase request failed (${response.status}) for ${path.split("?")[0]}: ${text.slice(0, 400)}`);
  return text ? JSON.parse(text) : null;
}
const rpc = (conn, fn, body) => rest(conn, `rpc/${fn}`, { method: "POST", body: JSON.stringify(body) });

async function loadSnapshot() {
  const inputPath = option("--input");
  if (!inputPath) fail("Pass --input <snapshot.json>.");
  const snapshot = JSON.parse(await readFile(resolve(inputPath), "utf8"));
  const prepared = prepareSnapshot(snapshot, { anonymize: flag("--anonymize") });
  return { snapshot, prepared, path: resolve(inputPath) };
}

function printCheck(report) {
  console.log(JSON.stringify(report, null, 2));
}

if (command === "validate" || command === "stage") {
  const { snapshot, prepared, path } = await loadSnapshot();
  const report = {
    source: path, anonymized: flag("--anonymize"), exportedAt: snapshot.exportedAt || null,
    sheets: prepared.counts, firestore: prepared.firestoreCounts, warnings: prepared.warnings, issues: prepared.issues,
  };
  if (prepared.issues.length) { printCheck(report); fail("Snapshot has blocking issues. Nothing was staged.", 1); }
  if (command === "validate" || !flag("--apply")) {
    printCheck({ ...report, dryRun: true });
    process.exit(0);
  }
  const conn = connection();
  const sha = snapshotSha256(snapshot) + (flag("--anonymize") ? "-anon" : "");
  const existing = await rest(conn, `legacy_import_batches?select=snapshot_id,status&source_sha256=eq.${sha}&status=neq.rejected`);
  if (existing.length) fail(`This exact snapshot is already staged (${existing[0].snapshot_id}, status ${existing[0].status}). Export a fresh one or use that ID.`, 1);
  const batch = await rest(conn, "legacy_import_batches?select=snapshot_id", {
    method: "POST", headers: { Prefer: "return=representation" },
    body: JSON.stringify({
      source_label: snapshot.label || option("--label") || "snapshot", sheet_counts: { sheets: prepared.counts, firestore: prepared.firestoreCounts },
      status: "loading", source_sha256: sha, exported_at: snapshot.exportedAt || null,
    }),
  });
  const snapshotId = batch && batch[0] && batch[0].snapshot_id;
  if (!snapshotId) fail("Supabase did not return a staging snapshot ID.", 1);
  try {
    const { sheetRows, firestoreRows } = buildStagingRows(snapshotId, prepared);
    for (const [table, rows, conflict] of [["legacy_sheet_rows", sheetRows, "snapshot_id,sheet_name,source_row"], ["legacy_firestore_rows", firestoreRows, "snapshot_id,collection_name,document_id"]]) {
      for (let start = 0; start < rows.length; start += 400) {
        await rest(conn, `${table}?on_conflict=${conflict}`, { method: "POST", headers: { Prefer: "resolution=merge-duplicates,return=minimal" }, body: JSON.stringify(rows.slice(start, start + 400)) });
      }
    }
    await rest(conn, `legacy_import_batches?snapshot_id=eq.${snapshotId}`, { method: "PATCH", headers: { Prefer: "return=minimal" }, body: JSON.stringify({ status: "validated" }) });
    printCheck({ ...report, dryRun: false, snapshotId, stagedSheetRows: sheetRows.length, stagedFirestoreRows: firestoreRows.length,
      next: `Reconcile preview: node scripts/stage-sheets-snapshot.mjs review --snapshot ${snapshotId} ...` });
  } catch (error) {
    await rest(conn, `legacy_import_batches?snapshot_id=eq.${snapshotId}`, { method: "PATCH", headers: { Prefer: "return=minimal" }, body: JSON.stringify({ status: "rejected" }) }).catch(() => {});
    fail(`Staging failed and the batch was marked rejected (nothing was promoted): ${error.message}`, 1);
  }
}

if (command === "review") {
  const conn = connection();
  const id = option("--snapshot"), reviewer = option("--reviewer");
  if (!id || !reviewer) fail("Pass --snapshot <id> and --reviewer <name>.");
  printCheck(await rpc(conn, "api_import_mark_reviewed", { p_snapshot: id, p_reviewer: reviewer }));
}

if (command === "promote") {
  const conn = connection();
  const id = option("--snapshot");
  if (!id) fail("Pass --snapshot <id>.");
  if (!flag("--apply")) { console.log(`Dry run. Would promote snapshot ${id}${flag("--replace") ? " REPLACING all live Supabase data" : ""}. Add --apply to run it (one transaction).`); process.exit(0); }
  printCheck(await rpc(conn, "api_import_promote", { p_snapshot: id, p_replace: flag("--replace") }));
}

if (command === "reconcile") {
  const conn = connection();
  const id = option("--snapshot");
  if (!id) fail("Pass --snapshot <id>.");
  const report = await rpc(conn, "api_import_reconcile", { p_snapshot: id });
  await rest(conn, `legacy_import_batches?snapshot_id=eq.${id}`, { method: "PATCH", headers: { Prefer: "return=minimal" }, body: JSON.stringify({ reconcile_report: report }) }).catch(() => {});
  const bad = (report.checks || []).filter((c) => !c.ok);
  printCheck(bad.length ? { ok: false, mismatches: bad, checks: report.checks.length } : { ok: true, checks: report.checks.length });
  process.exit(bad.length ? 1 : 0);
}
