// src/world/VillageScene.ts
// Lakeshore Village: the walkable hub. Movement, NPCs, pickups, chests, the
// lake, and the world boss raid that the teacher can trigger.
import Phaser from "phaser";
import { itemLibrary } from "../data/itemLibrary";
import { getGuildBenefit } from "../data/guildBenefits";
import {
  T,
  TILE,
  GUILD_COLORS,
  guildColor,
  makeCharacter,
  mulberry32,
  registerWalkAnims,
  buildAllTextures,
} from "./textures";
import {
  ATTR_NAMES,
  KEEPER_MAX_HP,
  KEEPER_MOVES,
  TURN_RULES,
  d,
  type AttrKey,
  type Hero,
} from "./hero";

const MAP_W = 64;
const MAP_H = 44;
const SPEED = 150;

type Facing = "down" | "up" | "side";

type Interactable = {
  id: string;
  name: string;
  sprite: Phaser.GameObjects.Sprite | Phaser.GameObjects.Image;
  talk: () => string[] | null;
  onDone?: () => void;
};

type Ally = { sprite: Phaser.GameObjects.Sprite; guild: string };

export type RaidView = {
  phase: "intro" | "player" | "resolving" | "boss" | "victory" | "defeat";
  bossHp: number;
  bossMax: number;
  round: number;
  rule: string;
  canShell: boolean;
};

export default class VillageScene extends Phaser.Scene {
  private hero!: Hero;
  private player!: Phaser.Physics.Arcade.Sprite;
  private facing: Facing = "down";
  private keys!: Record<"up" | "down" | "left" | "right" | "w" | "a" | "s" | "d" | "e" | "space" | "b", Phaser.Input.Keyboard.Key>;
  private moveTarget: Phaser.Math.Vector2 | null = null;
  private obstacles!: Phaser.Physics.Arcade.StaticGroup;
  private interactables: Interactable[] = [];
  private nearest: Interactable | null = null;
  private dialogueOpen = false;
  private ySorted: Phaser.GameObjects.Components.Depth[] = [];
  private lakeCenter = new Phaser.Math.Vector2(52.5 * TILE, 22 * TILE);
  private openedChests = new Set<string>();
  private fireflies!: Phaser.GameObjects.Particles.ParticleEmitter;
  private dayClock = 0;

  // raid state
  private raid: RaidView | null = null;
  private boss: Phaser.GameObjects.Image | null = null;
  private bossGlow: Phaser.GameObjects.Image | null = null;
  private allies: Ally[] = [];
  private returnPos = new Phaser.Math.Vector2();
  private skipBossTurn = false;
  private ruleIndex = 0;

  constructor() {
    super("village");
  }

  init(data: { hero: Hero }) {
    this.hero = data.hero;
  }

  create() {
    buildAllTextures(this);
    makeCharacter(this, "hero", { cloak: guildColor(this.hero.guild), hair: 0x5d3a1a, skin: 0xf1c27d });
    registerWalkAnims(this, "hero");

    const worldW = MAP_W * TILE;
    const worldH = MAP_H * TILE;
    this.physics.world.setBounds(0, 0, worldW, worldH);
    this.obstacles = this.physics.add.staticGroup();

    const { data, reserved } = this.buildMapData();
    const map = this.make.tilemap({ data, tileWidth: TILE, tileHeight: TILE });
    const tileset = map.addTilesetImage("tiles", "tiles", TILE, TILE, 0, 0)!;
    const layer = map.createLayer(0, tileset, 0, 0)!;
    layer.setCollision([T.WATER, T.DEEP]);
    layer.setDepth(-10);

    this.addLakeEffects();
    this.addTown(reserved);
    this.addForest(reserved);

    // Player
    this.player = this.physics.add.sprite(26 * TILE, 25.5 * TILE, "hero-down-0");
    this.player.setOrigin(0.5, 0.92);
    (this.player.body as Phaser.Physics.Arcade.Body).setSize(16, 10).setOffset(8, 34);
    this.player.setCollideWorldBounds(true);
    this.physics.add.collider(this.player, layer);
    this.physics.add.collider(this.player, this.obstacles);
    this.ySorted.push(this.player);
    this.addPickups();

    const nameTag = this.add
      .text(0, 0, this.hero.name, { fontFamily: "Georgia, serif", fontSize: "11px", color: "#ffffff", stroke: "#000000", strokeThickness: 3, resolution: 2 })
      .setOrigin(0.5, 1)
      .setDepth(100000);
    this.events.on("postupdate", () => nameTag.setPosition(this.player.x, this.player.y - 46));

    // Camera
    const cam = this.cameras.main;
    cam.setBounds(0, 0, worldW, worldH);
    cam.startFollow(this.player, true, 0.12, 0.12);
    cam.setBackgroundColor("#1e3d24");
    this.applyZoom();
    this.scale.on("resize", this.applyZoom, this);
    cam.fadeIn(800, 0, 0, 0);

    // Input
    const kb = this.input.keyboard!;
    this.keys = kb.addKeys({
      up: Phaser.Input.Keyboard.KeyCodes.UP,
      down: Phaser.Input.Keyboard.KeyCodes.DOWN,
      left: Phaser.Input.Keyboard.KeyCodes.LEFT,
      right: Phaser.Input.Keyboard.KeyCodes.RIGHT,
      w: Phaser.Input.Keyboard.KeyCodes.W,
      a: Phaser.Input.Keyboard.KeyCodes.A,
      s: Phaser.Input.Keyboard.KeyCodes.S,
      d: Phaser.Input.Keyboard.KeyCodes.D,
      e: Phaser.Input.Keyboard.KeyCodes.E,
      space: Phaser.Input.Keyboard.KeyCodes.SPACE,
      b: Phaser.Input.Keyboard.KeyCodes.B,
    }) as typeof this.keys;
    kb.addCapture("UP,DOWN,LEFT,RIGHT,SPACE");

    this.input.on("pointerdown", (p: Phaser.Input.Pointer) => this.onPointer(p));
    this.keys.e.on("down", () => this.tryInteract());
    this.keys.b.on("down", () => this.startRaid());

    // Bus with the UI scene
    const bus = this.game.events;
    bus.on("dialogue:closed", this.onDialogueClosed, this);
    bus.on("raid:summon", this.startRaid, this);
    bus.on("raid:action", this.onRaidAction, this);
    this.events.once("shutdown", () => {
      bus.off("dialogue:closed", this.onDialogueClosed, this);
      bus.off("raid:summon", this.startRaid, this);
      bus.off("raid:action", this.onRaidAction, this);
      this.scale.off("resize", this.applyZoom, this);
    });

    this.scene.launch("ui", { hero: this.hero });
    this.scene.bringToTop("ui");
    this.time.delayedCall(300, () => {
      this.pushHud();
      this.toast(`Welcome to Lakeshore, ${this.hero.name}. Find Ottis by the fountain.`);
    });
  }

  // ---------------------------------------------------------------- map

  private buildMapData() {
    const rng = mulberry32(42);
    const data: number[][] = [];
    const reserved: boolean[][] = [];
    for (let y = 0; y < MAP_H; y++) {
      data.push([]);
      reserved.push([]);
      for (let x = 0; x < MAP_W; x++) {
        const r = rng();
        data[y].push(r < 0.06 ? T.GRASS2 : r < 0.28 ? T.GRASS1 : T.GRASS0);
        reserved[y].push(false);
      }
    }

    const cx = 52.5;
    const cy = 22;
    for (let y = 0; y < MAP_H; y++) {
      for (let x = 0; x < MAP_W; x++) {
        const dd = ((x - cx) / 9.5) ** 2 + ((y - cy) / 12.5) ** 2;
        if (dd < 0.42) data[y][x] = T.DEEP;
        else if (dd < 1) data[y][x] = T.WATER;
        else if (dd < 1.45) data[y][x] = T.SAND;
        if (dd < 1.6) reserved[y][x] = true;
      }
    }

    for (let x = 3; x < MAP_W; x++) {
      if (data[22][x] === T.SAND) break;
      for (const y of [21, 22, 23]) {
        data[y][x] = T.PATH;
        reserved[y][x] = true;
      }
    }
    for (let y = 3; y < MAP_H - 2; y++) {
      for (const x of [25, 26, 27]) {
        data[y][x] = T.PATH;
        reserved[y][x] = true;
      }
    }
    for (let y = 16; y < 29; y++) {
      for (let x = 19; x < 34; x++) {
        if (Math.hypot(x - 26, y - 22) <= 4.6) data[y][x] = T.COBBLE;
        if (Math.hypot(x - 26, y - 22) <= 6) reserved[y][x] = true;
      }
    }
    return { data, reserved };
  }

  private block(x: number, y: number, w: number, h: number) {
    const zone = this.add.zone(x, y, w, h);
    this.physics.add.existing(zone, true);
    this.obstacles.add(zone);
  }

  private reserve(reserved: boolean[][], tx: number, ty: number, w: number, h: number) {
    for (let y = ty; y < ty + h; y++) {
      for (let x = tx; x < tx + w; x++) {
        if (reserved[y] && x >= 0 && x < MAP_W) reserved[y][x] = true;
      }
    }
  }

  private sorted<Obj extends Phaser.GameObjects.Image | Phaser.GameObjects.Sprite>(obj: Obj): Obj {
    obj.setDepth(obj.y);
    return obj;
  }

  private addTown(reserved: boolean[][]) {
    // Fountain
    const fx = 26 * TILE + 16;
    const fy = 22 * TILE + 34;
    this.sorted(this.add.image(fx, fy, "fountain").setOrigin(0.5, 1));
    this.block(fx, fy - 16, 64, 26);
    this.add
      .particles(fx, fy - 56, "dot", {
        speedY: { min: -60, max: -30 },
        speedX: { min: -18, max: 18 },
        gravityY: 120,
        lifespan: 700,
        scale: { start: 0.5, end: 0.1 },
        alpha: { start: 0.9, end: 0 },
        tint: 0x9fe3f5,
        frequency: 40,
      })
      .setDepth(fy + 1);

    // Guild halls
    const halls: Array<[string, number, number]> = [
      ["Blades", 12, 10],
      ["Shadows", 18, 10],
      ["Guardians", 31, 10],
      ["Scholars", 12, 29],
      ["Scouts", 18, 29],
      ["Diplomats", 31, 29],
    ];
    for (const [guild, tx, ty] of halls) {
      const x = (tx + 1.5) * TILE + 8;
      const y = (ty + 3) * TILE + 8;
      this.sorted(this.add.image(x, y, `hall-${guild}`).setOrigin(0.5, 1));
      this.block(x, y - 30, 96, 52);
      this.reserve(reserved, tx - 1, ty - 1, 6, 6);
      const color = `#${(GUILD_COLORS[guild] ?? 0xffffff).toString(16).padStart(6, "0")}`;
      this.add
        .text(x, y - 108, `${guild} Hall`, { fontFamily: "Georgia, serif", fontSize: "13px", color: "#fdf6e3", stroke: color, strokeThickness: 4, resolution: 2 })
        .setOrigin(0.5)
        .setDepth(y + 1);

      if (guild === this.hero.guild) {
        this.addGuildmaster(x + 50, y + 18, guild);
        const glow = this.add.image(x, y - 50, "glow").setScale(3).setTint(GUILD_COLORS[guild]).setAlpha(0.35).setDepth(y - 200);
        this.tweens.add({ targets: glow, alpha: 0.15, duration: 1600, yoyo: true, repeat: -1 });
      }
    }

    // Market stall and Mara
    const sx = 31 * TILE;
    const sy = 18 * TILE;
    this.sorted(this.add.image(sx, sy, "stall").setOrigin(0.5, 1));
    this.block(sx, sy - 12, 88, 20);
    this.reserve(reserved, 29, 15, 4, 4);
    makeCharacter(this, "mara", { cloak: 0x9c640c, hair: 0x2c1608, skin: 0xc68642, trim: 0xf5f5dc });
    this.addNpc("mara", "Mara the Merchant", sx, sy + 22, () => this.maraLines());

    // Ottis by the fountain
    makeCharacter(this, "ottis", { cloak: 0x34495e, hair: 0xdddddd, skin: 0xf1c27d, trim: 0xd4ac0d });
    this.addNpc("ottis", "Ottis the Lorekeeper", 23 * TILE, 22 * TILE + 20, () => [
      `Ah, ${this.hero.name} of the ${this.hero.guild}! Welcome to Lakeshore.`,
      "Long ago these waters ran clear. Then the Keeper of Shadows came, a servant of the Final Examiner.",
      "See the dark tower beyond the trees to the northeast? That is where the Examiner waits. Every henchman you defeat brings you closer.",
      "Explore, help the villagers, and train hard. The work you do in class is what makes you strong out here.",
    ]);

    // Quest board
    const bx = 21 * TILE;
    const by = 18 * TILE + 8;
    const board = this.sorted(this.add.image(bx, by, "board").setOrigin(0.5, 1));
    this.block(bx, by - 6, 40, 12);
    this.interactables.push({
      id: "board",
      name: "Quest Board",
      sprite: board,
      talk: () => [
        "QUEST: The Lake of Shadows. Defeat the Keeper of Shadows, henchman of the Final Examiner.",
        "TODAY'S TASKS (your teacher confirms them): finish your reading log for +2 XP. Submit home study for +1 Skill Token.",
        "In the full game, the work you hand in shows up here as rewards, ready to claim.",
      ],
    });

    // Fisher on the shore
    makeCharacter(this, "wren", { cloak: 0x5d6d7e, hair: 0x7b7d7d, skin: 0xe0ac69, hat: 0xb7950b });
    this.addNpc("wren", "Old Wren the Fisher", 41 * TILE, 15 * TILE, () => [
      "Shh. Hear that? The lake hums when she's near.",
      "The Keeper can't resist a pretty seashell. Odd, but true. Gather what you find along the shore.",
      "When the horn sounds, every adventurer is called to the water's edge. Keep shells in your pocket: throw one and she'll forget to attack.",
    ]);

    // Final Examiner's tower on the horizon
    const tower = this.add.image(60 * TILE, 5 * TILE, "tower").setOrigin(0.5, 1).setDepth(-5).setScale(0.9);
    const towerGlow = this.add.image(tower.x, tower.y - 120, "glow").setTint(0xe74c3c).setScale(2.2).setAlpha(0.4).setDepth(-4);
    this.tweens.add({ targets: towerGlow, alpha: 0.12, duration: 2200, yoyo: true, repeat: -1, ease: "Sine.easeInOut" });
    this.reserve(reserved, 56, 0, 8, 7);
  }

  private addGuildmaster(x: number, y: number, guild: string) {
    makeCharacter(this, "master", { cloak: guildColor(guild), hair: 0x95a5a6, skin: 0xd2a679, trim: 0xf5f5f5 });
    const benefit = getGuildBenefit(guild);
    const attrName = benefit ? ATTR_NAMES[benefit.attribute.toLowerCase() as AttrKey] : "";
    this.addNpc("master", `${guild} Guildmaster`, x, y, () => [
      `Welcome home, ${this.hero.name}. The ${guild} have waited for you.`,
      benefit ? `As one of us you carry +${benefit.amount} ${attrName} and the ${benefit.skill} skill.` : "Train well.",
      "In a raid, read the turn rule each round. Some rounds favour our guild. Strike hardest then.",
      "Bring me proof of your work and I will teach you new skills. In the full game, this is where your skill tree grows.",
    ]);
  }

  private addNpc(key: string, name: string, x: number, y: number, talk: () => string[] | null) {
    registerWalkAnims(this, key);
    const sprite = this.sorted(this.add.sprite(x, y, `${key}-down-0`).setOrigin(0.5, 0.92));
    this.block(x, y - 4, 18, 12);
    this.tweens.add({ targets: sprite, scaleY: 1.03, duration: 900 + Math.random() * 300, yoyo: true, repeat: -1, ease: "Sine.easeInOut" });
    this.add
      .text(x, y - 50, name, { fontFamily: "Georgia, serif", fontSize: "11px", color: "#fff6d5", stroke: "#000000", strokeThickness: 3, resolution: 2 })
      .setOrigin(0.5, 1)
      .setDepth(100000);
    this.interactables.push({ id: key, name, sprite, talk });
  }

  private maraLines(): string[] {
    if (this.hero.herbs >= 3) {
      this.hero.herbs -= 3;
      this.hero.hp = Math.min(this.hero.maxHp, this.hero.hp + 5);
      this.hero.items.push("Healing Draught");
      this.pushHud();
      return [
        "Three meadow herbs! Perfect. Give me a moment...",
        "Here: a Healing Draught, brewed fresh. (+5 HP, and one more in your pack.)",
        "In the full game, my shop replaces the store page. Spend XP and tokens right here.",
      ];
    }
    return [
      "Fresh wares! Well... they will be, once the caravans return from Fractionland.",
      `Bring me 3 herbs from the meadows and I'll brew you something special. You have ${this.hero.herbs}.`,
    ];
  }

  private addForest(reserved: boolean[][]) {
    const rng = mulberry32(99);
    const place = (tx: number, ty: number) => {
      const kind = rng() < 0.4 ? "pine" : "tree";
      const x = tx * TILE + 16 + (rng() - 0.5) * 10;
      const y = ty * TILE + 30;
      this.sorted(this.add.image(x, y, kind).setOrigin(0.5, 1));
      this.block(x, y - 6, 14, 10);
      reserved[ty][tx] = true;
    };

    for (let ty = 0; ty < MAP_H; ty++) {
      for (let tx = 0; tx < MAP_W; tx++) {
        const edge = tx < 3 || ty < 3 || tx > MAP_W - 4 || ty > MAP_H - 4;
        if (edge && !reserved[ty][tx] && (tx + ty) % 2 === 0 && rng() < 0.85) place(tx, ty);
      }
    }
    let placed = 0;
    let attempts = 0;
    while (placed < 85 && attempts < 3000) {
      attempts++;
      const tx = 3 + Math.floor(rng() * (MAP_W - 6));
      const ty = 3 + Math.floor(rng() * (MAP_H - 6));
      const free = [-1, 0, 1].every((oy) => [-1, 0, 1].every((ox) => !reserved[ty + oy]?.[tx + ox]));
      if (!free) continue;
      place(tx, ty);
      placed++;
    }
    for (let i = 0; i < 40; i++) {
      const tx = 3 + Math.floor(rng() * (MAP_W - 6));
      const ty = 3 + Math.floor(rng() * (MAP_H - 6));
      if (reserved[ty][tx]) continue;
      reserved[ty][tx] = true;
      this.sorted(this.add.image(tx * TILE + 16, ty * TILE + 26, rng() < 0.6 ? "bush" : "rock").setOrigin(0.5, 1));
    }

    this.fireflies = this.add
      .particles(0, 0, "dot", {
        emitZone: { type: "random", source: new Phaser.Geom.Rectangle(0, 0, MAP_W * TILE, MAP_H * TILE), quantity: 1 },
        lifespan: 4000,
        speed: { min: 4, max: 16 },
        scale: { start: 0.35, end: 0.1 },
        alpha: { start: 0, end: 1, ease: "Sine.easeInOut" },
        tint: 0xf9e79f,
        blendMode: "ADD",
        frequency: 70,
      })
      .setDepth(90000)
      .setAlpha(0);
  }

  private addLakeEffects() {
    const { x, y } = this.lakeCenter;
    this.add
      .particles(0, 0, "dot", {
        emitZone: { type: "random", source: new Phaser.Geom.Ellipse(x, y, 17 * TILE, 23 * TILE), quantity: 1 },
        lifespan: 1400,
        scale: { start: 0.45, end: 0 },
        alpha: { start: 0.8, end: 0 },
        tint: 0xd6f5ff,
        blendMode: "ADD",
        frequency: 45,
      })
      .setDepth(-9);
    this.add
      .particles(0, 0, "glow", {
        emitZone: { type: "random", source: new Phaser.Geom.Ellipse(x, y, 9 * TILE, 14 * TILE), quantity: 1 },
        lifespan: 5000,
        speed: { min: 3, max: 10 },
        scale: { start: 0.6, end: 1.6 },
        alpha: { start: 0.35, end: 0 },
        tint: 0x6a4c9c,
        frequency: 260,
      })
      .setDepth(-8);
  }

  private addPickups() {
    const rng = mulberry32(5);
    const pickups = this.physics.add.group({ allowGravity: false, immovable: true });
    const spawn = (key: "shell" | "herb", x: number, y: number) => {
      const glow = this.add.image(x, y, "glow").setScale(0.55).setAlpha(0.5).setTint(key === "shell" ? 0xffd1dc : 0xb4f8c8).setDepth(y - 1);
      const s = pickups.create(x, y, key) as Phaser.Physics.Arcade.Sprite;
      s.setDepth(y);
      s.setData("kind", key);
      s.setData("glow", glow);
      this.tweens.add({ targets: [s, glow], y: y - 4, duration: 900 + rng() * 400, yoyo: true, repeat: -1, ease: "Sine.easeInOut" });
    };

    const { x: lx, y: ly } = this.lakeCenter;
    for (let i = 0; i < 10; i++) {
      const a = Math.PI * (0.5 + (i / 9) * 1.0) + (rng() - 0.5) * 0.12;
      spawn("shell", lx + Math.cos(a) * 11.1 * TILE, ly + Math.sin(a) * 14.4 * TILE);
    }
    const herbSpots: Array<[number, number]> = [
      [7, 16],
      [9, 34],
      [21, 6],
      [36, 38],
      [40, 8],
      [5, 25],
      [33, 25],
      [44, 33],
    ];
    for (const [tx, ty] of herbSpots) spawn("herb", tx * TILE + 16, ty * TILE + 16);

    this.physics.add.overlap(this.player, pickups, (_p, obj) => {
      const s = obj as Phaser.Physics.Arcade.Sprite;
      if (!s.active) return;
      const kind = s.getData("kind") as "shell" | "herb";
      (s.getData("glow") as Phaser.GameObjects.Image).destroy();
      this.sparkle(s.x, s.y, kind === "shell" ? 0xffc0cb : 0x7dffa0);
      s.destroy();
      if (kind === "shell") this.hero.shells++;
      else this.hero.herbs++;
      this.toast(kind === "shell" ? `Seashell found (${this.hero.shells})` : `Meadow herb found (${this.hero.herbs})`);
      this.pushHud();
    });

    // Chests with real items from the item library
    const loot = itemLibrary.filter((it) => it.type === "item" || it.type === "potion");
    const chestSpots: Array<[number, number]> = [
      [6, 6],
      [45, 39],
      [16, 38],
    ];
    chestSpots.forEach(([tx, ty], i) => {
      const x = tx * TILE + 16;
      const y = ty * TILE + 22;
      const chest = this.sorted(this.add.image(x, y, "chest").setOrigin(0.5, 1));
      this.block(x, y - 6, 26, 12);
      const id = `chest-${i}`;
      const item = loot[Math.floor(rng() * loot.length)] ?? loot[0];
      this.interactables.push({
        id,
        name: "Old chest",
        sprite: chest,
        talk: () => {
          if (this.openedChests.has(id)) return ["The chest is empty."];
          this.openedChests.add(id);
          chest.setTexture("chest-open");
          this.sparkle(x, y - 10, 0xf7dc6f);
          if (item) this.hero.items.push(item.name);
          this.pushHud();
          return item
            ? [`You found: ${item.name}!`, item.effect, item.whisper ? `"${item.whisper}"` : ""].filter(Boolean)
            : ["You found a few coins."];
        },
      });
    });
  }

  // ---------------------------------------------------------------- loop

  update(_time: number, delta: number) {
    this.updateDayNight(delta);
    for (const obj of this.ySorted) obj.setDepth((obj as unknown as Phaser.GameObjects.Sprite).y);

    const body = this.player.body as Phaser.Physics.Arcade.Body;
    if (this.dialogueOpen || this.raid) {
      body.setVelocity(0, 0);
      this.idle();
      return;
    }

    let vx = 0;
    let vy = 0;
    const k = this.keys;
    if (k.left.isDown || k.a.isDown) vx -= 1;
    if (k.right.isDown || k.d.isDown) vx += 1;
    if (k.up.isDown || k.w.isDown) vy -= 1;
    if (k.down.isDown || k.s.isDown) vy += 1;

    if (vx || vy) {
      this.moveTarget = null;
    } else if (this.moveTarget) {
      const dx = this.moveTarget.x - this.player.x;
      const dy = this.moveTarget.y - this.player.y;
      if (Math.hypot(dx, dy) < 6 || (body.blocked.none === false && Math.hypot(dx, dy) < 24)) {
        this.moveTarget = null;
      } else {
        vx = dx;
        vy = dy;
      }
    }

    if (vx || vy) {
      const v = new Phaser.Math.Vector2(vx, vy).normalize().scale(SPEED);
      body.setVelocity(v.x, v.y);
      if (Math.abs(v.x) > Math.abs(v.y)) {
        this.facing = "side";
        this.player.setFlipX(v.x < 0);
      } else {
        this.facing = v.y < 0 ? "up" : "down";
        this.player.setFlipX(false);
      }
      this.player.anims.play(`hero-walk-${this.facing}`, true);
    } else {
      body.setVelocity(0, 0);
      this.idle();
    }

    this.updateNearest();
  }

  private idle() {
    if (this.player.anims.isPlaying) this.player.anims.stop();
    this.player.setTexture(`hero-${this.facing}-0`);
  }

  private updateDayNight(delta: number) {
    // One full day every 4 minutes so the prototype shows dusk and night.
    this.dayClock = (this.dayClock + delta / 240000) % 1;
    const night = Phaser.Math.Clamp((Math.cos(this.dayClock * Math.PI * 2) * -1 + 0.2) / 1.2, 0, 1);
    this.fireflies.setAlpha(night);
    this.registry.set("night", night);
  }

  private updateNearest() {
    let best: Interactable | null = null;
    let bestDist = 64;
    for (const it of this.interactables) {
      const dist = Phaser.Math.Distance.Between(this.player.x, this.player.y, it.sprite.x, it.sprite.y);
      if (dist < bestDist) {
        best = it;
        bestDist = dist;
      }
    }
    if (best !== this.nearest) {
      this.nearest = best;
      this.game.events.emit("prompt", best ? best.name : null);
    }
  }

  private onPointer(p: Pointer) {
    if (this.dialogueOpen || this.raid) return;
    const wp = this.cameras.main.getWorldPoint(p.x, p.y);
    const tapped = this.interactables.find((it) => Phaser.Math.Distance.Between(wp.x, wp.y, it.sprite.x, it.sprite.y - 20) < 30);
    if (tapped && Phaser.Math.Distance.Between(this.player.x, this.player.y, tapped.sprite.x, tapped.sprite.y) < 80) {
      this.openDialogue(tapped);
      return;
    }
    this.moveTarget = new Phaser.Math.Vector2(wp.x, wp.y);
    const ring = this.add.circle(wp.x, wp.y, 10).setStrokeStyle(2, 0xffffff, 0.9).setDepth(99999);
    this.tweens.add({ targets: ring, scale: 0.2, alpha: 0, duration: 450, onComplete: () => ring.destroy() });
  }

  private tryInteract() {
    if (this.dialogueOpen || this.raid || !this.nearest) return;
    this.openDialogue(this.nearest);
  }

  private openDialogue(it: Interactable) {
    const lines = it.talk();
    if (!lines || lines.length === 0) return;
    this.dialogueOpen = true;
    this.moveTarget = null;
    if (it.sprite instanceof Phaser.GameObjects.Sprite && it.sprite !== this.player) {
      const dx = this.player.x - it.sprite.x;
      const dy = this.player.y - it.sprite.y;
      const key = it.id;
      if (this.textures.exists(`${key}-side-0`)) {
        if (Math.abs(dx) > Math.abs(dy)) it.sprite.setTexture(`${key}-side-0`).setFlipX(dx < 0);
        else it.sprite.setTexture(`${key}-${dy < 0 ? "up" : "down"}-0`).setFlipX(false);
      }
    }
    this.game.events.emit("dialogue", { speaker: it.name, lines });
  }

  private onDialogueClosed() {
    this.time.delayedCall(120, () => {
      this.dialogueOpen = false;
    });
  }

  private applyZoom() {
    if (this.raid) return;
    const w = this.scale.width;
    this.cameras.main.setZoom(w < 700 ? 1.25 : w < 1200 ? 1.6 : 1.9);
  }

  private sparkle(x: number, y: number, tint: number) {
    const burst = this.add.particles(x, y, "dot", {
      speed: { min: 40, max: 120 },
      lifespan: 600,
      scale: { start: 0.6, end: 0 },
      tint,
      blendMode: "ADD",
      emitting: false,
    });
    burst.setDepth(99999);
    burst.explode(18);
    this.time.delayedCall(800, () => burst.destroy());
  }

  private toast(text: string) {
    this.game.events.emit("toast", text);
  }

  private pushHud() {
    this.game.events.emit("hud", { ...this.hero });
  }

  // ---------------------------------------------------------------- raid

  private emitRaid() {
    if (this.raid) this.game.events.emit("raid:state", { ...this.raid });
  }

  private startRaid() {
    if (this.raid || this.dialogueOpen) return;
    this.raid = { phase: "intro", bossHp: KEEPER_MAX_HP, bossMax: KEEPER_MAX_HP, round: 1, rule: "", canShell: false };
    this.moveTarget = null;
    this.returnPos.set(this.player.x, this.player.y);
    this.ruleIndex = 0;
    this.skipBossTurn = false;

    const cam = this.cameras.main;
    cam.shake(900, 0.006);
    cam.flash(500, 120, 60, 180);
    this.game.events.emit("banner", { title: "A horn sounds across Lakeshore", sub: "The Keeper of Shadows rises. All guilds, to the lake!" });
    this.game.events.emit("raid:begin");

    this.time.delayedCall(2200, () => {
      cam.fadeOut(400, 20, 10, 40);
      cam.once("camerafadeoutcomplete", () => {
        this.player.setPosition(38.5 * TILE, 22.6 * TILE);
        this.facing = "side";
        this.player.setFlipX(false);
        this.idle();
        this.spawnAllies();
        this.spawnBoss();
        cam.stopFollow();
        cam.centerOn(43.2 * TILE, 21.6 * TILE);
        cam.setZoom(Math.min(cam.zoom, this.scale.width / 720));
        cam.fadeIn(500, 20, 10, 40);
        this.time.delayedCall(1600, () => this.beginPlayerTurn());
      });
    });
  }

  private spawnAllies() {
    const guilds = Object.keys(GUILD_COLORS);
    const spots: Array<[number, number]> = [
      [37.2, 17.6],
      [38.6, 18.9],
      [36.4, 20.3],
      [39.6, 20.5],
      [37.4, 21.6],
      [36.2, 23.7],
      [39.7, 24.6],
      [37.3, 25.3],
      [38.9, 26.7],
      [36.6, 27.4],
      [35.4, 22.2],
    ];
    spots.forEach(([tx, ty], i) => {
      const guild = guilds[i % guilds.length];
      const key = `ally-${guild}`;
      makeCharacter(this, key, { cloak: guildColor(guild), hair: [0x2c1608, 0x5d3a1a, 0xb9770e, 0x111111][i % 4], skin: [0xf1c27d, 0xc68642, 0x8d5524, 0xe0ac69][i % 4] });
      registerWalkAnims(this, key);
      const s = this.add.sprite(tx * TILE, ty * TILE, `${key}-side-0`).setOrigin(0.5, 0.92).setAlpha(0);
      s.setDepth(s.y);
      this.tweens.add({ targets: s, alpha: 1, duration: 400, delay: i * 90 });
      this.allies.push({ sprite: s, guild });
    });
  }

  private spawnBoss() {
    const x = 47.5 * TILE;
    const y = 23.5 * TILE;
    this.bossGlow = this.add.image(x, y - 110, "glow").setTint(0x7fffd4).setScale(4).setAlpha(0).setDepth(y - 1);
    this.boss = this.add.image(x, y + 90, "keeper").setOrigin(0.5, 1).setAlpha(0).setDepth(y);
    this.tweens.add({ targets: this.boss, y, alpha: 1, duration: 1400, ease: "Cubic.easeOut" });
    this.tweens.add({ targets: this.bossGlow, alpha: 0.35, duration: 1400 });
    this.time.delayedCall(1500, () => {
      if (!this.boss) return;
      this.tweens.add({ targets: this.boss, y: y - 8, duration: 1800, yoyo: true, repeat: -1, ease: "Sine.easeInOut" });
    });
  }

  private beginPlayerTurn() {
    if (!this.raid) return;
    const rule = TURN_RULES[this.ruleIndex % TURN_RULES.length];
    this.raid.phase = "player";
    this.raid.rule = rule.text;
    this.raid.canShell = this.hero.shells > 0;
    this.emitRaid();
  }

  private onRaidAction(action: "strike" | "heal" | "shell") {
    if (!this.raid || this.raid.phase !== "player") return;
    this.raid.phase = "resolving";
    this.emitRaid();

    if (action === "strike") {
      const rule = TURN_RULES[this.ruleIndex % TURN_RULES.length];
      const res = rule.strike(this.hero);
      this.game.events.emit("dice", { rolls: res.rolls, label: res.note || "Strike!" });
      this.time.delayedCall(1300, () => {
        this.lunge(this.player);
        this.hitBoss(res.damage, this.player.x, this.player.y - 40, true);
        this.time.delayedCall(500, () => this.alliesAttack());
      });
    } else if (action === "heal") {
      const r = d(4);
      this.game.events.emit("dice", { rolls: [r], label: "Rest and heal (D4)", sides: 4 });
      this.time.delayedCall(1300, () => {
        this.hero.hp = Math.min(this.hero.maxHp, this.hero.hp + r);
        this.floatText(this.player.x, this.player.y - 50, `+${r} HP`, "#7dffa0");
        this.sparkle(this.player.x, this.player.y - 20, 0x7dffa0);
        this.pushHud();
        this.time.delayedCall(400, () => this.alliesAttack());
      });
    } else {
      this.hero.shells--;
      this.skipBossTurn = true;
      this.pushHud();
      const shell = this.add.image(this.player.x, this.player.y - 30, "shell").setScale(1.5).setDepth(99999);
      this.tweens.add({
        targets: shell,
        x: this.boss?.x ?? this.player.x + 200,
        y: (this.boss?.y ?? this.player.y) - 120,
        angle: 540,
        duration: 700,
        ease: "Quad.easeOut",
        onComplete: () => {
          this.sparkle(shell.x, shell.y, 0xffc0cb);
          shell.destroy();
          this.game.events.emit("toast", "The Keeper stares at the seashell, entranced...");
          this.time.delayedCall(500, () => this.alliesAttack());
        },
      });
    }
  }

  private alliesAttack() {
    if (!this.raid) return;
    let i = 0;
    for (const ally of this.allies) {
      const dmg = 12 + Math.floor(Math.random() * 26);
      this.time.delayedCall(i * 110, () => {
        if (!this.raid || this.raid.bossHp <= 0) return;
        this.lunge(ally.sprite);
        this.hitBoss(dmg, ally.sprite.x, ally.sprite.y - 40, false);
      });
      i++;
    }
    this.time.delayedCall(i * 110 + 900, () => {
      if (!this.raid) return;
      if (this.raid.bossHp <= 0) this.victory();
      else this.bossTurn();
    });
  }

  private lunge(s: Phaser.GameObjects.Sprite) {
    this.tweens.add({ targets: s, x: s.x + 14, duration: 90, yoyo: true, ease: "Quad.easeOut" });
  }

  private hitBoss(dmg: number, fromX: number, fromY: number, mine: boolean) {
    if (!this.raid || !this.boss) return;
    this.raid.bossHp = Math.max(0, this.raid.bossHp - dmg);
    const bolt = this.add.image(fromX, fromY, "dot").setScale(mine ? 1.4 : 0.8).setTint(mine ? 0xfff3b0 : 0xffffff).setBlendMode("ADD").setDepth(99999);
    this.tweens.add({
      targets: bolt,
      x: this.boss.x + (Math.random() - 0.5) * 60,
      y: this.boss.y - 110 + (Math.random() - 0.5) * 60,
      duration: 260,
      onComplete: () => {
        bolt.destroy();
        if (!this.boss) return;
        this.boss.setTint(0xff9999);
        this.time.delayedCall(80, () => this.boss?.clearTint());
        this.floatText(this.boss.x + (Math.random() - 0.5) * 90, this.boss.y - 150, `-${dmg}`, mine ? "#ffe066" : "#ffffff", mine ? 30 : 18);
        if (mine) this.cameras.main.shake(180, 0.005);
        this.emitRaid();
      },
    });
  }

  private bossTurn() {
    if (!this.raid) return;
    this.raid.phase = "boss";
    this.emitRaid();

    if (this.skipBossTurn) {
      this.skipBossTurn = false;
      this.game.events.emit("bossmove", {
        name: "Whispers of the Deep",
        flavour: "The Keeper hesitates, distracted by the seashell's shimmer.",
        rule: "The boss misses its turn.",
        outcome: "No damage this round.",
      });
      this.time.delayedCall(2600, () => this.nextRound());
      return;
    }

    const move = KEEPER_MOVES[Math.floor(Math.random() * KEEPER_MOVES.length)];
    let outcome: string;
    let damage = move.damage;
    let roll: number | null = null;
    if (move.canNegate(this.hero)) {
      if (move.target === 0) {
        damage = 0;
        outcome = "Your skill protects you. No damage!";
      } else {
        roll = d(20);
        if (roll >= move.target) {
          damage = 0;
          outcome = `You rolled ${roll}: avoided!`;
        } else {
          outcome = `You rolled ${roll}: not enough. You take ${damage}.`;
        }
      }
    } else {
      outcome = `You can't negate this one. You take ${damage}.`;
    }

    this.game.events.emit("bossmove", { name: move.name, flavour: move.flavour, rule: move.rule, outcome, roll });

    this.time.delayedCall(800, () => {
      if (!this.boss) return;
      this.tweens.add({ targets: this.boss, scale: 1.08, duration: 160, yoyo: true });
      const wave = this.add.circle(this.boss.x, this.boss.y - 60, 30, 0x6a4c9c, 0.35).setDepth(99990);
      this.tweens.add({ targets: wave, scale: 9, alpha: 0, duration: 700, onComplete: () => wave.destroy() });
    });

    this.time.delayedCall(1500, () => {
      if (!this.raid) return;
      if (damage > 0) {
        this.hero.hp = Math.max(0, this.hero.hp - damage);
        this.cameras.main.shake(260, 0.01);
        this.cameras.main.flash(180, 160, 0, 0);
        this.player.setTint(0xff6666);
        this.time.delayedCall(160, () => this.player.clearTint());
        this.floatText(this.player.x, this.player.y - 50, `-${damage}`, "#ff6b6b", 24);
      } else {
        this.floatText(this.player.x, this.player.y - 50, "Dodged!", "#9fe3f5", 18);
      }
      this.allies.forEach((a) => {
        if (Math.random() < 0.5) {
          a.sprite.setTint(0xff8888);
          this.time.delayedCall(150, () => a.sprite.clearTint());
        }
      });
      this.pushHud();
      this.time.delayedCall(1700, () => (this.hero.hp <= 0 ? this.defeat() : this.nextRound()));
    });
  }

  private nextRound() {
    if (!this.raid) return;
    this.raid.round++;
    this.ruleIndex++;
    this.beginPlayerTurn();
  }

  private victory() {
    if (!this.raid) return;
    this.raid.phase = "victory";
    this.emitRaid();
    const boss = this.boss;
    if (boss) {
      this.tweens.killTweensOf(boss);
      this.tweens.add({ targets: boss, y: boss.y + 120, alpha: 0, duration: 2600, ease: "Cubic.easeIn" });
    }
    if (this.bossGlow) this.tweens.add({ targets: this.bossGlow, alpha: 0, duration: 2000 });
    this.hero.xp += 5;
    if (!this.hero.badges.includes("Keeper of Shadows")) this.hero.badges.push("Keeper of Shadows");
    this.pushHud();
    this.game.events.emit("banner", {
      title: "Victory!",
      sub: "\"The battle may be won, but the war has only begun. I will return... to The Final Examiner.\"",
      reward: "Rewards: +5 XP, Quest badge, 1 new skill (your teacher confirms)",
      hold: 6500,
    });
    this.time.delayedCall(7000, () => this.endRaid());
  }

  private defeat() {
    if (!this.raid) return;
    this.raid.phase = "defeat";
    this.emitRaid();
    this.game.events.emit("banner", {
      title: "You have fallen",
      sub: "Death penalty: no quest badge, no XP or boss reward, and you start the next quest at half health.",
      hold: 5500,
    });
    this.time.delayedCall(6000, () => {
      this.hero.hp = Math.ceil(this.hero.maxHp / 2);
      this.endRaid();
    });
  }

  private endRaid() {
    const cam = this.cameras.main;
    cam.fadeOut(500, 0, 0, 0);
    cam.once("camerafadeoutcomplete", () => {
      this.allies.forEach((a) => a.sprite.destroy());
      this.allies = [];
      this.boss?.destroy();
      this.bossGlow?.destroy();
      this.boss = null;
      this.bossGlow = null;
      this.player.setPosition(this.returnPos.x, this.returnPos.y);
      this.applyZoom();
      cam.startFollow(this.player, true, 0.12, 0.12);
      this.raid = null;
      this.game.events.emit("raid:end");
      this.pushHud();
      cam.fadeIn(600, 0, 0, 0);
    });
  }

  private floatText(x: number, y: number, text: string, color: string, size = 18) {
    const t = this.add
      .text(x, y, text, { fontFamily: "Georgia, serif", fontSize: `${size}px`, fontStyle: "bold", color, stroke: "#000000", strokeThickness: 4, resolution: 2 })
      .setOrigin(0.5)
      .setDepth(100001);
    this.tweens.add({ targets: t, y: y - 40, alpha: 0, duration: 1100, ease: "Cubic.easeOut", onComplete: () => t.destroy() });
  }
}

type Pointer = Phaser.Input.Pointer;
