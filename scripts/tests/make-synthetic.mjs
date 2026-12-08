// Builds a SYNTHETIC workbook (no real students) and prints SQL that stages it, exactly as the CLI would.
import { writeFileSync, readFileSync, mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { execFileSync } from "node:child_process";
import XLSX from "xlsx";
import { prepareSnapshot, buildStagingRows } from "../lib/snapshot.mjs";

const dir = mkdtempSync(join(tmpdir(), "ll-"));
const wb = XLSX.utils.book_new();
const add = (name, rows) => XLSX.utils.book_append_sheet(wb, XLSX.utils.aoa_to_sheet(rows), name);
// Class sheet with a BLANK row 3: Bo Chen is row 4 => slot 3 => 8-1-003 (renumbering would wrongly give 8-1-002).
add("8-1", [["Name", "Guild", "Strength", "Dexterity", "Constitution", "Intelligence", "Wisdom", "Charisma", "Skills"],
  ["Ada Lovelace", "Blades", 10, 11, 12, 13, 9, 8, ""], [], ["Bo Chen", "Scouts", 8, 8, 8, 8, 8, 8, ""]]);
add("Player_State", [["StudentID", "RosterStatus", "STR_Bonus", "Inventory"], ["8-1-001", "ACTIVE", 1, "card-a;card-b"], ["8-1-003", "ACTIVE", 0, ""]]);
add("HP_State", [["StudentID", "BaseHP", "CurrentHP"], ["8-1-001", 20, 15], ["8-1-003", 20, 20]]);
add("XP_State", [["StudentID", "Balance"], ["8-1-001", 40], ["8-1-003", 5]]);
add("Skill_State", [["StudentID", "SkillTokens"], ["8-1-001", 2]]);
add("Store_Control", [["Key", "Value"], ["StorePIN", "12-34"], ["XPPerPoint", 6], ["StoreLocked", "TRUE"]]);
// Real HP_Log has helper columns to the right that repeat header names: the FIRST column must win.
add("HP_Log", [["Timestamp", "SessionID", "StudentID", "Delta", "Before", "After", "Note", "", "SessionID"],
  ["2026-12-08T17:00:00.000Z", "s1", "8-1-001", -5, 20, 15, "hit", "", "WRONG"]]);
const xlsx = join(dir, "t.xlsx");
XLSX.writeFile(wb, xlsx);
const ga = join(dir, "ga.json");
writeFileSync(ga, JSON.stringify([{ id: "sess_1_1_8-1_Blades", data: { sessionId: "sess_1", round: 1, homeroom: "8-1", guild: "Blades", action: "STRIKE", updatedAt: "2026-12-08T17:49:44.000Z",
  history: [{ action: "ATTACK", amount: 3, at: 1796751922904, requestId: "r-1", round: 1, targets: [] }] } }]));
const snap = join(dir, "snap.json");
execFileSync("node", [new URL("../xlsx-to-snapshot.mjs", import.meta.url).pathname, "--input", xlsx, "--output", snap, "--guild-actions", ga], { stdio: "ignore" });
const prepared = prepareSnapshot(JSON.parse(readFileSync(snap, "utf8")));
if (prepared.issues.length) { console.error(prepared.issues); process.exit(1); }
const pin = prepared.sheets.Store_Control.find((r) => r.data.Key === "StorePIN").data.Value;
if (!/^sha256:[0-9a-f]{64}$/.test(pin)) { console.error("PIN not redacted", pin); process.exit(1); }
const id = "00000000-0000-0000-0000-0000000000b1";
const { sheetRows, firestoreRows } = buildStagingRows(id, prepared);
const q = (v) => "'" + JSON.stringify(v).replace(/'/g, "''") + "'::jsonb";
let sql = `insert into public.legacy_import_batches(snapshot_id, source_label, status) values ('${id}','synthetic','validated');\n`;
for (const r of sheetRows) sql += `insert into public.legacy_sheet_rows values ('${id}','${r.sheet_name}',${r.source_row},${q(r.row_data)});\n`;
for (const r of firestoreRows) sql += `insert into public.legacy_firestore_rows values ('${id}','guildActions','${r.document_id}',${q(r.row_data)});\n`;
process.stdout.write(sql);
