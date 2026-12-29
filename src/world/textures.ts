// src/world/textures.ts
// Procedural placeholder art for the world prototype. Every texture is drawn
// with Graphics at startup, so the prototype needs no asset files. A licensed
// art pack replaces these keys later without touching game logic.
import Phaser from "phaser";

export const TILE = 32;

export const T = {
  GRASS0: 0,
  GRASS1: 1,
  GRASS2: 2,
  SAND: 3,
  WATER: 4,
  DEEP: 5,
  COBBLE: 6,
  PATH: 7,
} as const;

const TILE_COUNT = 8;

export const GUILD_COLORS: Record<string, number> = {
  Blades: 0xc0392b,
  Shadows: 0x6a3d9a,
  Guardians: 0x2874a6,
  Scholars: 0x148f77,
  Scouts: 0xd68910,
  Diplomats: 0xd4ac0d,
};

export function guildColor(guild: string): number {
  return GUILD_COLORS[guild] ?? 0x7f8c8d;
}

export function mulberry32(seed: number) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function shade(color: number, amount: number): number {
  const c = Phaser.Display.Color.IntegerToColor(color);
  const f = (v: number) => Phaser.Math.Clamp(Math.round(v + 255 * amount), 0, 255);
  return Phaser.Display.Color.GetColor(f(c.red), f(c.green), f(c.blue));
}

function bake(scene: Phaser.Scene, key: string, w: number, h: number, draw: (g: Phaser.GameObjects.Graphics) => void) {
  if (scene.textures.exists(key)) return;
  const g = scene.make.graphics({ x: 0, y: 0 }, false);
  draw(g);
  g.generateTexture(key, w, h);
  g.destroy();
}

function drawTiles(scene: Phaser.Scene) {
  bake(scene, "tiles", TILE * TILE_COUNT, TILE, (g) => {
    const rng = mulberry32(7);
    const speckle = (ox: number, base: number, colors: number[], count: number, size = 2) => {
      g.fillStyle(base, 1).fillRect(ox, 0, TILE, TILE);
      for (let i = 0; i < count; i++) {
        g.fillStyle(colors[Math.floor(rng() * colors.length)], 1);
        g.fillRect(ox + Math.floor(rng() * (TILE - size)), Math.floor(rng() * (TILE - size)), size, size);
      }
    };

    speckle(T.GRASS0 * TILE, 0x4f8f3a, [0x5a9c42, 0x447f32, 0x63a84a], 26);
    speckle(T.GRASS1 * TILE, 0x4b8a37, [0x5a9c42, 0x3f7a2e, 0x6db352], 34);
    speckle(T.GRASS2 * TILE, 0x4f8f3a, [0x5a9c42, 0x447f32], 18);
    for (let i = 0; i < 4; i++) {
      const x = T.GRASS2 * TILE + 4 + rng() * 24;
      const y = 4 + rng() * 24;
      g.fillStyle(i % 2 ? 0xf7dc6f : 0xf5b7b1, 1).fillCircle(x, y, 2);
    }

    speckle(T.SAND * TILE, 0xd9c58b, [0xcbb57a, 0xe6d6a2, 0xbfa76c], 30);

    const wave = (ox: number, base: number, crest: number) => {
      g.fillStyle(base, 1).fillRect(ox, 0, TILE, TILE);
      g.lineStyle(2, crest, 0.55);
      for (let r = 0; r < 3; r++) {
        const y = 7 + r * 10;
        const x = ox + (r % 2 ? 4 : 14);
        g.beginPath();
        g.arc(x + 6, y, 6, Math.PI * 1.1, Math.PI * 1.9);
        g.strokePath();
      }
    };
    wave(T.WATER * TILE, 0x2f6f8f, 0x8fd3e8);
    wave(T.DEEP * TILE, 0x1d2546, 0x6a4c9c);

    g.fillStyle(0x7d796f, 1).fillRect(T.COBBLE * TILE, 0, TILE, TILE);
    for (let r = 0; r < 4; r++) {
      for (let c = 0; c < 4; c++) {
        const x = T.COBBLE * TILE + c * 8 + (r % 2 ? 4 : 0) - 2;
        g.fillStyle(rng() > 0.5 ? 0x9c978b : 0x8f8a7e, 1).fillRoundedRect(x + 1, r * 8 + 1, 7, 6, 2);
      }
    }

    speckle(T.PATH * TILE, 0xb08d57, [0xa07d4a, 0xc29d66, 0x977345], 28);
  });
}

type Palette = { cloak: number; hair: number; skin: number; trim?: number; hat?: number };

// Six frames per character: down/up/side, two walk poses each. Side faces right.
export function makeCharacter(scene: Phaser.Scene, key: string, p: Palette) {
  const W = 32;
  const H = 48;
  const dirs: Array<"down" | "up" | "side"> = ["down", "up", "side"];
  for (const dir of dirs) {
    for (const f of [0, 1]) {
      bake(scene, `${key}-${dir}-${f}`, W, H, (g) => {
        const step = f === 0 ? 0 : 2;
        g.fillStyle(0x000000, 0.25).fillEllipse(16, 45, 20, 6);

        // legs
        g.fillStyle(0x3b2f2f, 1);
        if (dir === "side") {
          g.fillRect(12 + step, 34, 5, 9);
          g.fillRect(16 - step, 34, 5, 9);
        } else {
          g.fillRect(11, 34 - step, 5, 9 + step);
          g.fillRect(16, 34 + step - 2, 5, 9 - step + 2);
        }

        // cloak and arms
        const dark = shade(p.cloak, -0.18);
        g.fillStyle(p.cloak, 1).fillRoundedRect(8, 20, 16, 17, 4);
        g.fillStyle(p.trim ?? shade(p.cloak, 0.25), 1).fillRect(8, 30, 16, 2);
        g.fillStyle(dark, 1);
        if (dir === "side") {
          g.fillRoundedRect(14 + (f ? -3 : 3), 22, 5, 11, 2);
        } else {
          g.fillRoundedRect(5, 21 + (f ? 2 : 0), 4, 11, 2);
          g.fillRoundedRect(23, 21 + (f ? 0 : 2), 4, 11, 2);
        }

        // head
        if (dir === "up") {
          g.fillStyle(p.hair, 1).fillCircle(16, 13, 8.5);
        } else if (dir === "down") {
          g.fillStyle(p.hair, 1).fillCircle(16, 12, 8.5);
          g.fillStyle(p.skin, 1).fillEllipse(16, 15.5, 13, 11);
          g.fillStyle(0x222222, 1).fillRect(12.5, 15, 2, 2).fillRect(17.5, 15, 2, 2);
        } else {
          g.fillStyle(p.hair, 1).fillCircle(15, 12.5, 8.5);
          g.fillStyle(p.skin, 1).fillEllipse(19, 15.5, 9, 10);
          g.fillStyle(0x222222, 1).fillRect(20, 15, 2, 2);
        }
        if (p.hat) {
          g.fillStyle(p.hat, 1).fillEllipse(16, 6, 22, 6).fillRoundedRect(10, 0, 12, 7, 3);
        }
      });
    }
  }
}

export function registerWalkAnims(scene: Phaser.Scene, key: string) {
  for (const dir of ["down", "up", "side"]) {
    const animKey = `${key}-walk-${dir}`;
    if (scene.anims.exists(animKey)) continue;
    scene.anims.create({
      key: animKey,
      frames: [{ key: `${key}-${dir}-0` }, { key: `${key}-${dir}-1` }],
      frameRate: 7,
      repeat: -1,
    });
  }
}

function drawScenery(scene: Phaser.Scene) {
  bake(scene, "tree", 48, 64, (g) => {
    g.fillStyle(0x000000, 0.22).fillEllipse(24, 60, 30, 8);
    g.fillStyle(0x6e4b2a, 1).fillRect(20, 38, 8, 22);
    g.fillStyle(0x2d6a2f, 1).fillCircle(24, 26, 18);
    g.fillStyle(0x358a3a, 1).fillCircle(15, 30, 11).fillCircle(33, 30, 11).fillCircle(24, 17, 12);
    g.fillStyle(0x4caf50, 0.55).fillCircle(19, 15, 6).fillCircle(29, 24, 4);
  });

  bake(scene, "pine", 48, 72, (g) => {
    g.fillStyle(0x000000, 0.22).fillEllipse(24, 68, 26, 7);
    g.fillStyle(0x5d4027, 1).fillRect(21, 54, 6, 14);
    const greens = [0x1e5631, 0x24693b, 0x2c7a45];
    for (let i = 0; i < 3; i++) {
      const y = 12 + i * 14;
      g.fillStyle(greens[i], 1).fillTriangle(24, y - 12, 6 + i * -2, y + 18, 42 + i * 2, y + 18);
    }
  });

  bake(scene, "bush", 32, 24, (g) => {
    g.fillStyle(0x000000, 0.2).fillEllipse(16, 21, 26, 6);
    g.fillStyle(0x3d7d34, 1).fillCircle(10, 13, 8).fillCircle(22, 13, 8).fillCircle(16, 9, 8);
    g.fillStyle(0xe74c3c, 1).fillCircle(11, 10, 1.5).fillCircle(20, 8, 1.5).fillCircle(17, 15, 1.5);
  });

  bake(scene, "rock", 28, 20, (g) => {
    g.fillStyle(0x000000, 0.2).fillEllipse(14, 17, 24, 6);
    g.fillStyle(0x7f8c8d, 1).fillEllipse(14, 11, 24, 15);
    g.fillStyle(0x95a5a6, 1).fillEllipse(11, 8, 12, 7);
  });

  bake(scene, "fountain", 72, 64, (g) => {
    g.fillStyle(0x000000, 0.2).fillEllipse(36, 54, 70, 18);
    g.fillStyle(0x8f8a7e, 1).fillEllipse(36, 44, 68, 30);
    g.fillStyle(0x2f6f8f, 1).fillEllipse(36, 42, 56, 21);
    g.fillStyle(0x8fd3e8, 0.6).fillEllipse(30, 40, 20, 6);
    g.fillStyle(0xa5a094, 1).fillRect(31, 12, 10, 30);
    g.fillStyle(0xb5b0a4, 1).fillEllipse(36, 14, 26, 9);
    g.fillStyle(0x8fd3e8, 0.9).fillCircle(36, 8, 4);
  });

  bake(scene, "stall", 96, 80, (g) => {
    g.fillStyle(0x000000, 0.22).fillEllipse(48, 76, 92, 10);
    g.fillStyle(0x6e4b2a, 1).fillRect(10, 28, 6, 46).fillRect(80, 28, 6, 46);
    for (let i = 0; i < 6; i++) {
      g.fillStyle(i % 2 ? 0xf5f5f5 : 0xc0392b, 1).fillRect(4 + i * 15, 14, 15, 18);
    }
    g.fillStyle(0xa93226, 1).fillTriangle(4, 14, 92, 14, 48, 2);
    g.fillStyle(0x8b5a2b, 1).fillRect(6, 52, 84, 22);
    g.fillStyle(0xa0522d, 1).fillRect(6, 50, 84, 5);
    g.fillStyle(0xe67e22, 1).fillCircle(24, 46, 5).fillCircle(34, 47, 4);
    g.fillStyle(0x27ae60, 1).fillCircle(62, 46, 5);
    g.fillStyle(0x8e44ad, 1).fillRoundedRect(70, 40, 8, 10, 2);
  });

  bake(scene, "board", 48, 56, (g) => {
    g.fillStyle(0x000000, 0.2).fillEllipse(24, 53, 40, 7);
    g.fillStyle(0x5d4027, 1).fillRect(8, 20, 5, 34).fillRect(35, 20, 5, 34);
    g.fillStyle(0x8b5a2b, 1).fillRect(2, 4, 44, 30);
    g.fillStyle(0xf4ecd8, 1).fillRect(7, 8, 15, 18).fillRect(25, 10, 16, 14);
    g.fillStyle(0xc0392b, 1).fillCircle(14, 9, 2).fillCircle(33, 11, 2);
  });

  bake(scene, "tower", 140, 220, (g) => {
    g.fillStyle(0x1b1230, 1).fillRect(40, 40, 60, 180);
    g.fillStyle(0x24173f, 1).fillRect(10, 110, 30, 110).fillRect(100, 110, 30, 110);
    g.fillStyle(0x1b1230, 1).fillTriangle(30, 44, 110, 44, 70, 0);
    g.fillTriangle(4, 114, 46, 114, 25, 80).fillTriangle(94, 114, 136, 114, 115, 80);
    g.fillStyle(0xe74c3c, 0.9).fillRect(64, 70, 12, 18).fillRect(20, 140, 8, 12).fillRect(112, 140, 8, 12);
    g.fillStyle(0xe74c3c, 0.35).fillCircle(70, 79, 16);
  });
}

export function makeHall(scene: Phaser.Scene, key: string, roof: number) {
  bake(scene, key, 112, 104, (g) => {
    g.fillStyle(0x000000, 0.22).fillEllipse(56, 100, 108, 12);
    g.fillStyle(0xe3d3b0, 1).fillRect(10, 46, 92, 54);
    g.fillStyle(0x6e4b2a, 1).fillRect(10, 46, 92, 4).fillRect(10, 46, 4, 54).fillRect(98, 46, 4, 54).fillRect(54, 50, 4, 20);
    g.fillStyle(shade(roof, -0.25), 1).fillTriangle(0, 50, 112, 50, 56, 4);
    g.fillStyle(roof, 1).fillTriangle(8, 46, 104, 46, 56, 10);
    g.fillStyle(shade(roof, 0.2), 1).fillTriangle(56, 10, 70, 22, 56, 22);
    g.fillStyle(0x5d4027, 1).fillRoundedRect(46, 70, 20, 30, 4);
    g.fillStyle(0xf1c40f, 1).fillCircle(61, 86, 1.5);
    g.fillStyle(0xffd27f, 1).fillRect(22, 62, 16, 14).fillRect(74, 62, 16, 14);
    g.fillStyle(0x6e4b2a, 1).fillRect(29, 62, 2, 14).fillRect(81, 62, 2, 14);
    g.fillStyle(roof, 1).fillRect(52, 26, 8, 14);
    g.fillStyle(0xf5f5f5, 1).fillCircle(56, 31, 2);
  });
}

function drawItems(scene: Phaser.Scene) {
  bake(scene, "shell", 20, 18, (g) => {
    g.fillStyle(0xf5b7b1, 1).slice(10, 16, 10, Phaser.Math.DegToRad(200), Phaser.Math.DegToRad(340), false).fillPath();
    g.lineStyle(1, 0xd98880, 1);
    for (let i = 0; i < 5; i++) {
      const a = Phaser.Math.DegToRad(210 + i * 30);
      g.lineBetween(10, 16, 10 + Math.cos(a) * 9, 16 + Math.sin(a) * 9);
    }
    g.fillStyle(0xfadbd8, 1).fillRect(8, 15, 4, 3);
  });

  bake(scene, "herb", 18, 20, (g) => {
    g.fillStyle(0x27ae60, 1).fillEllipse(6, 13, 6, 11).fillEllipse(12, 13, 6, 11).fillEllipse(9, 9, 5, 12);
    g.fillStyle(0x9b59b6, 1).fillCircle(9, 4, 3);
    g.fillStyle(0xd7bde2, 1).fillCircle(8, 3, 1);
  });

  bake(scene, "chest", 30, 24, (g) => {
    g.fillStyle(0x000000, 0.2).fillEllipse(15, 22, 28, 5);
    g.fillStyle(0x8b5a2b, 1).fillRoundedRect(2, 6, 26, 16, 3);
    g.fillStyle(0xa0522d, 1).fillRoundedRect(2, 2, 26, 9, 4);
    g.fillStyle(0xf1c40f, 1).fillRect(2, 10, 26, 2).fillRect(13, 8, 4, 7);
  });

  bake(scene, "chest-open", 30, 24, (g) => {
    g.fillStyle(0x000000, 0.2).fillEllipse(15, 22, 28, 5);
    g.fillStyle(0x8b5a2b, 1).fillRoundedRect(2, 8, 26, 14, 3);
    g.fillStyle(0x3b2412, 1).fillRect(4, 8, 22, 4);
    g.fillStyle(0xa0522d, 1).fillRoundedRect(2, 0, 26, 6, 3);
    g.fillStyle(0xf1c40f, 1).fillRect(2, 12, 26, 2);
  });

  bake(scene, "dot", 8, 8, (g) => {
    g.fillStyle(0xffffff, 1).fillCircle(4, 4, 4);
  });

  bake(scene, "glow", 64, 64, (g) => {
    for (let r = 32; r > 0; r -= 2) {
      g.fillStyle(0xffffff, 0.035).fillCircle(32, 32, r);
    }
  });

  bake(scene, "keeper", 200, 240, (g) => {
    g.fillStyle(0x3d1f5c, 0.35).fillEllipse(100, 214, 200, 50);
    g.lineStyle(10, 0x24173f, 0.9);
    for (let i = 0; i < 5; i++) {
      const x = 30 + i * 35;
      g.beginPath();
      g.moveTo(x, 225);
      g.lineTo(x + (i % 2 ? 14 : -14), 190);
      g.lineTo(x + (i % 2 ? -6 : 8), 150);
      g.strokePath();
    }
    g.fillStyle(0x1a1030, 1).fillTriangle(100, 40, 30, 215, 170, 215);
    g.fillStyle(0x24173f, 1).fillEllipse(100, 70, 76, 86);
    g.fillStyle(0x0d0818, 1).fillEllipse(100, 82, 48, 52);
    g.fillStyle(0x7fffd4, 1).fillEllipse(88, 80, 10, 5).fillEllipse(112, 80, 10, 5);
    g.fillStyle(0x7fffd4, 0.25).fillCircle(88, 80, 10).fillCircle(112, 80, 10);
    g.fillStyle(0x24173f, 1).fillTriangle(40, 120, 10, 175, 55, 150).fillTriangle(160, 120, 190, 175, 145, 150);
    g.fillStyle(0x6a4c9c, 0.6).fillRect(96, 112, 8, 70);
  });

  bake(scene, "d20", 72, 72, (g) => {
    const pts = [
      new Phaser.Math.Vector2(36, 2),
      new Phaser.Math.Vector2(68, 20),
      new Phaser.Math.Vector2(68, 52),
      new Phaser.Math.Vector2(36, 70),
      new Phaser.Math.Vector2(4, 52),
      new Phaser.Math.Vector2(4, 20),
    ];
    g.fillStyle(0xf4ecd8, 1).fillPoints(pts, true);
    g.lineStyle(3, 0x6e4b2a, 1).strokePoints(pts, true);
    g.lineStyle(1.5, 0xb8a98a, 1);
    g.strokeTriangle(36, 14, 60, 50, 12, 50);
  });
}

export function buildAllTextures(scene: Phaser.Scene) {
  drawTiles(scene);
  drawScenery(scene);
  drawItems(scene);
  for (const [guild, color] of Object.entries(GUILD_COLORS)) {
    makeHall(scene, `hall-${guild}`, color);
  }
}
