// Shared snapshot logic: normalise exported sheets, validate them, redact secrets, and build the
// rows that go into the private legacy_* staging tables. Pure functions: no network, no files.
import { createHash } from "node:crypto";

export const KNOWN_SHEETS = [
  "Player_State", "HP_State", "XP_State", "Skill_State", "Purchased_Skills", "HP_Log", "XP_Transactions",
  "Skill_Transactions", "Inventory_Transactions", "Ability_Transactions", "Roster_Transactions", "Media_Transactions",
  "Archived_Roster", "Boss_State", "Boss_Log", "Battle_Control", "Store_Control", "XP_Control",
  "FinalExaminer_Config", "FinalExaminer_Class_State", "FinalExaminer_Boss_State", "FinalExaminer_Log",
];
const CLASS_SHEET = /^8-\d+$/;
const STUDENT_ID = /^8-\d+-\d{3}$/;
const STATE_SHEETS = ["Player_State", "HP_State", "XP_State", "Skill_State"];

export const normalizeKey = (v) => String(v == null ? "" : v).trim().toLowerCase().replace(/[^a-z0-9]/g, "");
export const cell = (v) => (v == null ? "" : typeof v === "string" ? v : String(v));
export function normId(v) {
  return cell(v).replace(/^["'‘’“”]+|["'‘’“”]+$/g, "").replace(/\s+/g, "").toUpperCase();
}
/** Same normalisation as the database's ll_norm_pin, then sha256 (matches ll_sha256_hex). */
export function pinHash(pin) {
  const normalised = cell(pin).replace(/[^0-9A-Za-z]/g, "").toUpperCase();
  return createHash("sha256").update(normalised, "utf8").digest("hex");
}

export function field(row, ...aliases) {
  const indexed = new Map(Object.entries(row).map(([name, value]) => [normalizeKey(name), value]));
  for (const alias of aliases) {
    const value = indexed.get(normalizeKey(alias));
    if (value != null && cell(value).trim() !== "") return cell(value).trim();
  }
  return "";
}

/**
 * One sheet -> [{ sourceRow, data }]. A matrix keeps its REAL spreadsheet row numbers (row 1 is the
 * header), blank rows are skipped but never renumbered: class-sheet row N is roster slot N-1.
 * An array of objects (legacy format) has no row numbers, so rows count from 2.
 */
export function normalizeSheet(name, value, issues, warnings = []) {
  if (!Array.isArray(value) || value.length === 0) return [];
  if (!Array.isArray(value[0])) {
    return value.filter((r) => r && typeof r === "object" && !Array.isArray(r)).map((data, i) => ({ sourceRow: i + 2, data }));
  }
  const headers = value[0].map((h) => cell(h).trim());
  // Real sheets carry helper/legacy columns. Rule: the FIRST column with a given header is the data
  // column (the Apps Script writes its columns left to right); blank-header and repeated-header
  // columns are dropped, and each is reported as a warning so nothing is silently lost.
  const keep = [];
  const seen = new Map();
  headers.forEach((h, i) => {
    const key = normalizeKey(h);
    if (!key) {
      if (value.slice(1).some((row) => cell((row || [])[i]).trim() !== "")) warnings.push(`${name}: column ${i + 1} has data but no header; ignored.`);
      return;
    }
    if (seen.has(key)) {
      warnings.push(`${name}: repeated header "${h}" in column ${i + 1}; using column ${seen.get(key) + 1} and ignoring this one.`);
      return;
    }
    seen.set(key, i);
    keep.push([h, i]);
  });
  const rows = [];
  for (let r = 1; r < value.length; r += 1) {
    const raw = value[r] || [];
    const data = Object.fromEntries(keep.map(([h, i]) => [h, raw[i] == null ? "" : raw[i]]));
    if (Object.values(data).every((x) => cell(x).trim() === "")) continue;
    rows.push({ sourceRow: r + 1, data });
  }
  return rows;
}

/** Store_Control / XP_Control are key/value pairs: column A = key, column B = value. */
function toKeyValue(rows, issues, name) {
  return rows.map(({ sourceRow, data }) => {
    const entries = Object.values(data);
    const headers = Object.keys(data);
    const hasKV = headers.some((h) => normalizeKey(h) === "key") && headers.some((h) => normalizeKey(h) === "value");
    if (hasKV) return { sourceRow, data: { Key: field(data, "Key"), Value: cell(data[headers.find((h) => normalizeKey(h) === "value")]) } };
    if (headers.length < 2) { issues.push(`${name}: row ${sourceRow} needs a key and a value.`); return null; }
    return { sourceRow, data: { Key: cell(entries[0]).trim(), Value: cell(entries[1]) } };
  }).filter((r) => r && r.data.Key !== "");
}

export function prepareSnapshot(snapshot, { anonymize = false } = {}) {
  const issues = [];
  const warnings = [];
  const sheets = {};
  if (!snapshot || typeof snapshot.sheets !== "object" || Array.isArray(snapshot.sheets)) {
    throw new Error("Snapshot must contain a sheets object.");
  }
  for (const [name, value] of Object.entries(snapshot.sheets)) {
    if (!KNOWN_SHEETS.includes(name) && !CLASS_SHEET.test(name)) { warnings.push(`Ignoring unrecognised sheet "${name}".`); continue; }
    sheets[name] = normalizeSheet(name, value, issues, warnings);
  }
  for (const name of ["Store_Control", "XP_Control"]) if (sheets[name]) sheets[name] = toKeyValue(sheets[name], issues, name);

  // Redact the plaintext store PIN: only its hash is ever staged.
  for (const name of ["Store_Control", "XP_Control"]) {
    for (const row of sheets[name] || []) {
      if (normalizeKey(row.data.Key) === "storepin") {
        const v = cell(row.data.Value).trim();
        row.data.Value = /^sha256:[0-9a-f]{64}$/.test(v) ? v : v === "" ? "" : "sha256:" + pinHash(v);
      }
    }
  }

  const classSheets = Object.keys(sheets).filter((n) => CLASS_SHEET.test(n));
  if (!classSheets.length) issues.push("No class sheets (8-1 ... 8-10) found: they are the roster source of truth.");
  if (!(sheets.HP_State || []).length) issues.push("HP_State is missing or empty.");

  // Student IDs: normalise, validate format, no duplicates inside the state sheets.
  for (const name of [...STATE_SHEETS, "Archived_Roster", "Purchased_Skills"]) {
    const ids = new Set();
    for (const row of sheets[name] || []) {
      const raw = field(row.data, "StudentID", "ID", "Student Id");
      const id = normId(raw);
      if (!id) { if (STATE_SHEETS.includes(name)) issues.push(`${name} row ${row.sourceRow}: missing StudentID.`); continue; }
      if (!STUDENT_ID.test(id)) issues.push(`${name} row ${row.sourceRow}: malformed StudentID "${raw}".`);
      if (STATE_SHEETS.includes(name) || name === "Archived_Roster") {
        if (ids.has(id)) issues.push(`${name}: duplicate StudentID ${id}.`);
        ids.add(id);
      }
    }
  }
  for (const row of sheets.HP_State || []) {
    const id = normId(field(row.data, "StudentID", "ID"));
    const base = Number(field(row.data, "BaseHP") || 20);
    const current = Number(field(row.data, "CurrentHP") || base);
    if (!Number.isInteger(base) || base < 1 || base > 20 || !Number.isInteger(current) || current < 0 || current > base) {
      issues.push(`HP_State row ${row.sourceRow}: invalid HP for ${id || "(no id)"} (base ${base}, current ${current}).`);
    }
  }
  for (const row of sheets.XP_State || []) {
    const bal = Number(field(row.data, "Balance") || 0);
    if (!Number.isFinite(bal) || bal < 0) issues.push(`XP_State row ${row.sourceRow}: invalid Balance.`);
  }
  const bossIds = (sheets.Boss_State || []).map((r) => field(r.data, "BossInstanceId", "BossInstanceID")).filter(Boolean);
  if (bossIds.length !== new Set(bossIds).size) issues.push("Boss_State contains duplicate boss instance IDs.");

  // Class sheets: every named row must map to a roster slot id that is not duplicated.
  const classNames = new Map();
  for (const name of classSheets) {
    for (const row of sheets[name]) {
      const student = field(row.data, "Name", "StudentName", "Student Name");
      if (!student) continue;
      if (row.sourceRow < 2) issues.push(`${name}: a student sits in the header row.`);
      const id = `${name}-${String(row.sourceRow - 1).padStart(3, "0")}`;
      if (classNames.has(id)) issues.push(`${name}: duplicate roster slot ${id}.`);
      classNames.set(id, student);
    }
  }
  // Cross-sheet: state rows should belong to a known slot.
  const known = new Set([...classNames.keys(), ...(sheets.Archived_Roster || []).map((r) => normId(field(r.data, "StudentID")))]);
  for (const name of STATE_SHEETS) {
    const orphans = (sheets[name] || []).map((r) => normId(field(r.data, "StudentID", "ID"))).filter((id) => id && !known.has(id));
    if (orphans.length) warnings.push(`${name}: ${orphans.length} row(s) for IDs with no class-sheet or archive entry (e.g. ${orphans.slice(0, 3).join(", ")}).`);
  }

  // Firestore guild actions.
  const firestore = snapshot.firestore && typeof snapshot.firestore === "object" ? snapshot.firestore : {};
  const guildActions = Array.isArray(firestore.guildActions) ? firestore.guildActions : [];
  const GUILD_ACTIONS = new Set(["WAITING", "ATTACK", "HEAL", "STRIKE"]);
  const requestIds = new Set();
  for (const d of guildActions) {
    const id = cell(d && d.id).trim();
    const data = (d && d.data) || {};
    if (!id) { issues.push("A guildActions document has no ID."); continue; }
    if (!cell(data.sessionId).trim() || !cell(data.homeroom).trim() || !cell(data.guild).trim()) warnings.push(`guildActions ${id}: missing sessionId/homeroom/guild; it will be skipped.`);
    if (!Number.isInteger(Number(data.round)) || Number(data.round) < 1) warnings.push(`guildActions ${id}: invalid round; it will be skipped.`);
    if (!GUILD_ACTIONS.has(cell(data.action).trim().toUpperCase())) warnings.push(`guildActions ${id}: unknown action "${data.action}"; it will be skipped.`);
    for (const h of Array.isArray(data.history) ? data.history : []) {
      const key = `${cell(data.sessionId).trim()}|${cell(h && h.requestId)}`;
      if (h && h.requestId) { if (requestIds.has(key)) warnings.push(`guildActions ${id}: repeated requestId ${h.requestId}.`); requestIds.add(key); }
    }
  }

  if (anonymize) anonymizeSheets(sheets);

  const counts = Object.fromEntries(Object.entries(sheets).map(([n, rows]) => [n, rows.length]));
  return { sheets, firestore: { guildActions }, counts, firestoreCounts: { guildActions: guildActions.length }, issues, warnings };
}

/** Replace real student names and photo links, keep every number and ID. */
function anonymizeSheets(sheets) {
  for (const name of Object.keys(sheets)) {
    if (!CLASS_SHEET.test(name)) continue;
    for (const row of sheets[name]) {
      const key = Object.keys(row.data).find((k) => ["name", "studentname"].includes(normalizeKey(k)));
      if (key && cell(row.data[key]).trim()) row.data[key] = `Student${String(row.sourceRow - 1).padStart(3, "0")} ${name}`;
      for (const k of Object.keys(row.data)) if (/portrait|companionurl/i.test(k)) row.data[k] = "";
    }
  }
  for (const name of ["Archived_Roster", "Roster_Transactions", "Media_Transactions", "Inventory_Transactions", "XP_Transactions", "Skill_Transactions", "Ability_Transactions"]) {
    for (const row of sheets[name] || []) for (const k of Object.keys(row.data)) {
      if (/studentname|^name$|rosterjson|portrait|companionurl|publicurl/i.test(k)) row.data[k] = "";
    }
  }
}

export function snapshotSha256(snapshot) {
  return createHash("sha256").update(JSON.stringify(snapshot), "utf8").digest("hex");
}

export function buildStagingRows(snapshotId, prepared) {
  const sheetRows = [];
  for (const [sheetName, rows] of Object.entries(prepared.sheets)) {
    for (const row of rows) sheetRows.push({ snapshot_id: snapshotId, sheet_name: sheetName, source_row: row.sourceRow, row_data: row.data });
  }
  const firestoreRows = prepared.firestore.guildActions.map((d) => ({
    snapshot_id: snapshotId, collection_name: "guildActions", document_id: cell(d.id).trim(), row_data: d.data || {},
  }));
  return { sheetRows, firestoreRows };
}
