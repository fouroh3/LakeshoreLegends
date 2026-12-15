// src/world/hero.ts
// The player's character in the world, plus the raid rules taken from the
// Quest 1 deck (The Lake of Shadows) so the prototype boss fights like the
// real battle day does.
import type { Student } from "../types";
import { getGuildBenefit } from "../data/guildBenefits";

export type AttrKey = "str" | "dex" | "con" | "int" | "wis" | "cha";
export const ATTR_KEYS: AttrKey[] = ["str", "dex", "con", "int", "wis", "cha"];
export const ATTR_NAMES: Record<AttrKey, string> = {
  str: "Strength",
  dex: "Dexterity",
  con: "Constitution",
  int: "Intelligence",
  wis: "Wisdom",
  cha: "Charisma",
};

export const GUILDS = ["Blades", "Shadows", "Guardians", "Scholars", "Scouts", "Diplomats"] as const;

export type Hero = {
  name: string;
  guild: string;
  stats: Record<AttrKey, number>;
  skills: string[];
  maxHp: number;
  hp: number;
  xp: number;
  shells: number;
  herbs: number;
  items: string[];
  badges: string[];
};

export function heroFromChoice(name: string, guild: string): Hero {
  const stats: Record<AttrKey, number> = { str: 1, dex: 1, con: 1, int: 1, wis: 1, cha: 1 };
  const benefit = getGuildBenefit(guild);
  const skills: string[] = [];
  if (benefit) {
    stats[benefit.attribute.toLowerCase() as AttrKey] += benefit.amount;
    skills.push(benefit.skill);
  }
  return { name: name.trim() || "Adventurer", guild, stats, skills, maxHp: 20, hp: 20, xp: 0, shells: 0, herbs: 0, items: [], badges: [] };
}

export function heroFromStudent(s: Student): Hero {
  const skills = Array.isArray(s.skills)
    ? s.skills
    : String(s.skills ?? "")
        .split(/[;,|]/g)
        .map((v) => v.trim())
        .filter(Boolean);
  const maxHp = Number(s.baseHP) > 0 ? Number(s.baseHP) : 20;
  const hp = Number(s.currentHP) > 0 ? Math.min(Number(s.currentHP), maxHp) : maxHp;
  const guild = GUILDS.find((g) => g.toLowerCase() === String(s.guild ?? "").trim().toLowerCase()) ?? "Scouts";
  return {
    name: `${s.first ?? ""}`.trim() || "Adventurer",
    guild,
    stats: { str: +s.str || 0, dex: +s.dex || 0, con: +s.con || 0, int: +s.int || 0, wis: +s.wis || 0, cha: +s.cha || 0 },
    skills,
    maxHp,
    hp,
    xp: 0,
    shells: 0,
    herbs: 0,
    items: [],
    badges: [],
  };
}

export function isHighest(hero: Hero, key: AttrKey) {
  const max = Math.max(...ATTR_KEYS.map((k) => hero.stats[k]));
  return hero.stats[key] === max;
}

export function hasSkill(hero: Hero, skill: string) {
  return hero.skills.some((s) => s.trim().toLowerCase() === skill.toLowerCase());
}

export const d = (sides: number) => 1 + Math.floor(Math.random() * sides);

// "Your turn" rules, in deck order.
export type StrikeResult = { rolls: number[]; damage: number; note: string };
export type TurnRule = { text: string; strike: (hero: Hero) => StrikeResult };

const plain = (): StrikeResult => {
  const r = d(20);
  return { rolls: [r], damage: r, note: "" };
};

export const TURN_RULES: TurnRule[] = [
  {
    text: "If STRENGTH is your highest, double your damage.",
    strike: (h) => {
      const r = plain();
      return isHighest(h, "str") ? { ...r, damage: r.damage * 2, note: "Strength doubles it!" } : r;
    },
  },
  {
    text: "If PERSUASION is one of your skills, roll twice and add both.",
    strike: (h) => {
      if (!hasSkill(h, "Persuasion")) return plain();
      const a = d(20);
      const b = d(20);
      return { rolls: [a, b], damage: a + b, note: "Persuasion: two rolls!" };
    },
  },
  {
    text: "If SLEIGHT OF HAND is one of your skills, double your damage.",
    strike: (h) => {
      const r = plain();
      return hasSkill(h, "Sleight of Hand") ? { ...r, damage: r.damage * 2, note: "Sleight of Hand doubles it!" } : r;
    },
  },
  {
    text: "If DEXTERITY is your highest, roll a D20 and a D4 and multiply them.",
    strike: (h) => {
      if (!isHighest(h, "dex")) return plain();
      const a = d(20);
      const b = d(4);
      return { rolls: [a, b], damage: a * b, note: `Dexterity: ${a} x ${b}!` };
    },
  },
  {
    text: "If CHARISMA is your highest, you automatically roll 20.",
    strike: (h) => (isHighest(h, "cha") ? { rolls: [20], damage: 20, note: "Charisma: a natural 20!" } : plain()),
  },
  {
    text: "If WISDOM is your highest, roll a D20 and a D4 and multiply them.",
    strike: (h) => {
      if (!isHighest(h, "wis")) return plain();
      const a = d(20);
      const b = d(4);
      return { rolls: [a, b], damage: a * b, note: `Wisdom: ${a} x ${b}!` };
    },
  },
  {
    text: "If you are a GUARDIAN or a DIPLOMAT, double your damage.",
    strike: (h) => {
      const r = plain();
      return h.guild === "Guardians" || h.guild === "Diplomats" ? { ...r, damage: r.damage * 2, note: `${h.guild} double it!` } : r;
    },
  },
  {
    text: "If you are a BLADE, double your damage.",
    strike: (h) => {
      const r = plain();
      return h.guild === "Blades" ? { ...r, damage: r.damage * 2, note: "Blades double it!" } : r;
    },
  },
  {
    text: "If you are a SHADOW, double your damage.",
    strike: (h) => {
      const r = plain();
      return h.guild === "Shadows" ? { ...r, damage: r.damage * 2, note: "Shadows double it!" } : r;
    },
  },
];

// Boss moves from the deck: who may try to negate, the roll needed, and the damage.
export type BossMove = {
  name: string;
  flavour: string;
  rule: string;
  canNegate: (h: Hero) => boolean;
  target: number; // d20 roll needed; 0 = negated outright with no roll
  damage: number;
};

export const KEEPER_MOVES: BossMove[] = [
  {
    name: "Shadow Surge",
    flavour: "Dark energy waves sweep across the battlefield.",
    rule: "Wisdom 2+ may roll a D20: 8 or above avoids it. Others take 1.",
    canNegate: (h) => h.stats.wis >= 2,
    target: 8,
    damage: 1,
  },
  {
    name: "Abyssal Claw",
    flavour: "Shadowy claws slash with devastating force.",
    rule: "Dexterity 1+ may roll a D20: 10 or above dodges. Others take 2.",
    canNegate: (h) => h.stats.dex >= 1,
    target: 10,
    damage: 2,
  },
  {
    name: "Gloomy Embrace",
    flavour: "A shroud of darkness saps your strength.",
    rule: "Strength 2+ may roll a D20: 6 or above resists. Others take 2.",
    canNegate: (h) => h.stats.str >= 2,
    target: 6,
    damage: 2,
  },
  {
    name: "Nightmare Vision",
    flavour: "Nightmarish illusions assault your mind.",
    rule: "Intelligence 2+ may roll a D20: 5 or above clears it. Others take 2.",
    canNegate: (h) => h.stats.int >= 2,
    target: 5,
    damage: 2,
  },
  {
    name: "Dark Whirlwind",
    flavour: "A vortex of dark energy pulls you into a spin.",
    rule: "Constitution 1+ may roll a D20: 6 or above braces. Others take 2.",
    canNegate: (h) => h.stats.con >= 1,
    target: 6,
    damage: 2,
  },
  {
    name: "Fishy Friend",
    flavour: "A great white shark joins the attack!",
    rule: "Animal Handling tames the shark. Everyone else takes a 4 damage bite.",
    canNegate: (h) => hasSkill(h, "Animal Handling"),
    target: 0,
    damage: 4,
  },
  {
    name: "Phantom Lash",
    flavour: "Shadowy tendrils whip out from a distance.",
    rule: "Wisdom 1+ may roll a D20: 4 or above dodges. Others take 1.",
    canNegate: (h) => h.stats.wis >= 1,
    target: 4,
    damage: 1,
  },
];

export const KEEPER_MAX_HP = 2245;
