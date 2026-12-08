#!/usr/bin/env node
/**
 * READ-ONLY export of the Firestore `guildActions` collection to a JSON file. It only calls getDocs();
 * it never writes, updates or deletes anything in Firebase.
 *
 *   node scripts/export-firestore-guildactions.mjs --output guildActions.json
 */
import { writeFileSync } from "node:fs";
import { resolve } from "node:path";
import process from "node:process";
import { initializeApp } from "firebase/app";
import { collection, getDocs, getFirestore } from "firebase/firestore";

const out = process.argv.includes("--output") ? process.argv[process.argv.indexOf("--output") + 1] : "guildActions.json";
const app = initializeApp({ projectId: "lakeshorelegends-d4c1b", apiKey: "AIzaSyA7m-ekyU4nDT4bUjsxDHaL6e00782USb8" });
const snapshot = await getDocs(collection(getFirestore(app), "guildActions"));
const docs = snapshot.docs.map((d) => {
  const data = d.data();
  for (const [k, v] of Object.entries(data)) if (v && typeof v.toDate === "function") data[k] = v.toDate().toISOString(); // Timestamp -> ISO
  return { id: d.id, data };
});
writeFileSync(resolve(out), JSON.stringify(docs));
console.log(`Exported ${docs.length} guildActions documents to ${resolve(out)} (read-only).`);
process.exit(0);
