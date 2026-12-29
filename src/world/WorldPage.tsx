// src/world/WorldPage.tsx
// Entry page for the world prototype at /world: pick (or look up) a character,
// then mount the Phaser game full screen.
import { useEffect, useRef, useState } from "react";
import type Phaser from "phaser";
import { loadCachedStudents, loadStudents } from "../data";
import { GUILDS, heroFromChoice, heroFromStudent, type Hero } from "./hero";

const GUILD_BLURB: Record<string, string> = {
  Blades: "+2 STR · Spontaneous",
  Shadows: "+2 DEX · Stealthy",
  Guardians: "+2 CON · Endurance",
  Scholars: "+2 INT · History",
  Scouts: "+2 WIS · Perception",
  Diplomats: "+2 CHA · Team Player",
};

const GUILD_HEX: Record<string, string> = {
  Blades: "#c0392b",
  Shadows: "#6a3d9a",
  Guardians: "#2874a6",
  Scholars: "#148f77",
  Scouts: "#d68910",
  Diplomats: "#d4ac0d",
};

function normId(v: string) {
  return v.replace(/\s+/g, "").trim().toUpperCase();
}

export default function WorldPage() {
  const [hero, setHero] = useState<Hero | null>(null);
  const [name, setName] = useState("");
  const [guild, setGuild] = useState<string>("Scouts");
  const [studentId, setStudentId] = useState("");
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const holder = useRef<HTMLDivElement>(null);

  useEffect(() => {
    document.title = "Lakeshore Legends World";
  }, []);

  useEffect(() => {
    if (!hero || !holder.current) return;
    let game: Phaser.Game | null = null;
    let cancelled = false;
    import("./game").then(({ createWorldGame }) => {
      if (cancelled || !holder.current) return;
      game = createWorldGame(holder.current, hero);
    });
    return () => {
      cancelled = true;
      game?.destroy(true);
    };
  }, [hero]);

  async function start() {
    setErr(null);
    const id = normId(studentId);
    if (!id) {
      setHero(heroFromChoice(name, guild));
      return;
    }
    setBusy(true);
    try {
      const roster = loadCachedStudents() ?? (await loadStudents());
      const s = roster.find((r) => normId(String(r.id ?? "")) === id);
      if (!s) throw new Error("No student with that ID. Leave it blank to play with a new character.");
      setHero(heroFromStudent(s));
    } catch (e: any) {
      setErr(e?.message || "Could not load the roster.");
    } finally {
      setBusy(false);
    }
  }

  if (hero) {
    return <div ref={holder} style={{ position: "fixed", inset: 0, background: "#10131f", touchAction: "none" }} />;
  }

  return (
    <div className="min-h-screen bg-gradient-to-b from-[#0f1a2e] via-[#1d2546] to-[#2a0d3d] text-amber-50 flex items-center justify-center p-6">
      <div className="w-full max-w-xl rounded-2xl border border-amber-200/30 bg-black/40 p-8 shadow-2xl backdrop-blur">
        <p className="text-xs uppercase tracking-[0.3em] text-amber-200/70">Prototype</p>
        <h1 className="mt-1 font-serif text-4xl font-bold text-amber-100">Lakeshore Legends World</h1>
        <p className="mt-2 text-sm text-amber-50/80">
          Walk Lakeshore Village, talk to its people, gather shells and herbs, and face the Keeper of Shadows with your class.
        </p>

        <label className="mt-6 block text-sm font-semibold">Your name</label>
        <input
          value={name}
          onChange={(e) => setName(e.target.value)}
          placeholder="Adventurer"
          className="mt-1 w-full rounded-lg border border-amber-200/30 bg-black/40 px-3 py-2 text-amber-50 outline-none focus:border-amber-300"
        />

        <p className="mt-5 text-sm font-semibold">Your guild</p>
        <div className="mt-2 grid grid-cols-2 gap-2 sm:grid-cols-3">
          {GUILDS.map((g) => (
            <button
              key={g}
              onClick={() => setGuild(g)}
              className={`rounded-lg border px-3 py-2 text-left transition ${guild === g ? "border-amber-200 bg-white/15" : "border-white/10 bg-white/5 hover:bg-white/10"}`}
              style={{ boxShadow: guild === g ? `inset 4px 0 0 ${GUILD_HEX[g]}` : undefined }}
            >
              <span className="block font-serif font-bold">{g}</span>
              <span className="block text-xs text-amber-50/70">{GUILD_BLURB[g]}</span>
            </button>
          ))}
        </div>

        <label className="mt-5 block text-sm font-semibold">
          Or play as your real character <span className="font-normal text-amber-50/60">(student ID, optional)</span>
        </label>
        <input
          value={studentId}
          onChange={(e) => setStudentId(e.target.value)}
          placeholder="Student ID"
          className="mt-1 w-full rounded-lg border border-amber-200/30 bg-black/40 px-3 py-2 text-amber-50 outline-none focus:border-amber-300"
        />

        {err && <p className="mt-3 text-sm text-red-300">{err}</p>}

        <button
          onClick={start}
          disabled={busy}
          className="mt-6 w-full rounded-xl bg-amber-500 px-4 py-3 font-serif text-lg font-bold text-[#2b1d0e] shadow-lg transition hover:bg-amber-400 disabled:opacity-60"
        >
          {busy ? "Finding your character..." : "Enter Lakeshore"}
        </button>
        <p className="mt-4 text-xs text-amber-50/50">
          Nothing here changes the live game. Progress in this prototype is not saved.
        </p>
      </div>
    </div>
  );
}
