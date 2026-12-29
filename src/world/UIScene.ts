// src/world/UIScene.ts
// Screen-space layer drawn over the world: HUD, dialogue, toasts, banners,
// night tint, and the raid controls. Talks to VillageScene through game.events.
import Phaser from "phaser";
import type { Hero } from "./hero";
import type { RaidView } from "./VillageScene";
import { guildColor } from "./textures";

const FONT = "Georgia, 'Times New Roman', serif";
const PARCHMENT = 0xf4ecd8;
const INK = "#2b1d0e";

type Button = {
  bg: Phaser.GameObjects.Rectangle;
  label: Phaser.GameObjects.Text;
  setVisible: (v: boolean) => void;
  setEnabled: (v: boolean) => void;
  setPosition: (x: number, y: number) => void;
};

export default class UIScene extends Phaser.Scene {
  private hero!: Hero;
  private night!: Phaser.GameObjects.Rectangle;
  private raidTint!: Phaser.GameObjects.Rectangle;

  private hudBg!: Phaser.GameObjects.Graphics;
  private hudName!: Phaser.GameObjects.Text;
  private hudHpBar!: Phaser.GameObjects.Graphics;
  private hudHpText!: Phaser.GameObjects.Text;
  private hudStats!: Phaser.GameObjects.Text;
  private hudBag!: Phaser.GameObjects.Text;

  private prompt!: Phaser.GameObjects.Text;
  private hint!: Phaser.GameObjects.Text;
  private summon!: Button;

  private dlgBg!: Phaser.GameObjects.Graphics;
  private dlgSpeaker!: Phaser.GameObjects.Text;
  private dlgText!: Phaser.GameObjects.Text;
  private dlgMore!: Phaser.GameObjects.Text;
  private dlgLines: string[] = [];
  private dlgIndex = 0;
  private dlgTyping: Phaser.Time.TimerEvent | null = null;
  private dlgFull = "";
  private dlgOpenedAt = 0;

  private toastText!: Phaser.GameObjects.Text;
  private toastTween: Phaser.Tweens.Tween | null = null;

  private bannerTitle!: Phaser.GameObjects.Text;
  private bannerSub!: Phaser.GameObjects.Text;
  private bannerReward!: Phaser.GameObjects.Text;

  // raid
  private raid: RaidView | null = null;
  private bossBar!: Phaser.GameObjects.Graphics;
  private bossName!: Phaser.GameObjects.Text;
  private rulePanel!: Phaser.GameObjects.Graphics;
  private ruleText!: Phaser.GameObjects.Text;
  private btnStrike!: Button;
  private btnHeal!: Button;
  private btnShell!: Button;
  private die!: Phaser.GameObjects.Image;
  private dieText!: Phaser.GameObjects.Text;
  private dieLabel!: Phaser.GameObjects.Text;
  private moveCard!: Phaser.GameObjects.Graphics;
  private moveTitle!: Phaser.GameObjects.Text;
  private moveBody!: Phaser.GameObjects.Text;

  constructor() {
    super("ui");
  }

  init(data: { hero: Hero }) {
    this.hero = data.hero;
  }

  create() {
    const res = Math.min(window.devicePixelRatio || 1, 2);
    const text = (size: number, color = "#ffffff", extra: Phaser.Types.GameObjects.Text.TextStyle = {}) =>
      this.add.text(0, 0, "", { fontFamily: FONT, fontSize: `${size}px`, color, resolution: res, ...extra });

    this.night = this.add.rectangle(0, 0, 10, 10, 0x0b1033, 0).setOrigin(0);
    this.raidTint = this.add.rectangle(0, 0, 10, 10, 0x2a0d3d, 0).setOrigin(0);

    this.hudBg = this.add.graphics();
    this.hudName = text(16, "#fdf6e3", { fontStyle: "bold" });
    this.hudHpBar = this.add.graphics();
    this.hudHpText = text(12, "#ffffff", { fontStyle: "bold" });
    this.hudStats = text(12, "#e8dcc0");
    this.hudBag = text(12, "#e8dcc0", { wordWrap: { width: 236 } });

    this.prompt = text(15, "#ffffff", { backgroundColor: "#000000aa", padding: { x: 10, y: 6 } }).setOrigin(0.5, 1).setVisible(false);
    this.hint = text(12, "#ffffffcc", { stroke: "#000000", strokeThickness: 3 });
    this.summon = this.makeButton("Summon world boss (teacher)", 0x5b2c83, () => this.game.events.emit("raid:summon"), 13);

    this.dlgBg = this.add.graphics().setVisible(false);
    this.dlgSpeaker = text(15, "#7a3e00", { fontStyle: "bold" }).setVisible(false);
    this.dlgText = text(17, INK, { lineSpacing: 4 }).setVisible(false);
    this.dlgMore = text(12, "#7a5a3a").setOrigin(1, 1).setVisible(false);

    this.toastText = text(15, "#fff6d5", { backgroundColor: "#1d1a2ccc", padding: { x: 14, y: 8 } }).setOrigin(0.5, 0).setAlpha(0);

    this.bannerTitle = text(44, "#ffe9a8", { fontStyle: "bold", stroke: "#2a0d3d", strokeThickness: 8, align: "center" }).setOrigin(0.5).setAlpha(0);
    this.bannerSub = text(19, "#ffffff", { stroke: "#000000", strokeThickness: 5, align: "center" }).setOrigin(0.5, 0).setAlpha(0);
    this.bannerReward = text(17, "#ffe066", { stroke: "#000000", strokeThickness: 4, align: "center", fontStyle: "bold" }).setOrigin(0.5, 0).setAlpha(0);

    this.bossBar = this.add.graphics().setVisible(false);
    this.bossName = text(18, "#d6f5ff", { fontStyle: "bold", stroke: "#000000", strokeThickness: 5 }).setOrigin(0.5, 1).setVisible(false);
    this.rulePanel = this.add.graphics().setVisible(false);
    this.ruleText = text(15, INK, { align: "center", wordWrap: { width: 460 } }).setOrigin(0.5, 0).setVisible(false);
    this.btnStrike = this.makeButton("Strike (D20)", 0xa93226, () => this.act("strike"));
    this.btnHeal = this.makeButton("Heal (D4)", 0x1e8449, () => this.act("heal"));
    this.btnShell = this.makeButton("Throw seashell", 0xb03a6e, () => this.act("shell"));
    [this.btnStrike, this.btnHeal, this.btnShell].forEach((b) => b.setVisible(false));

    this.die = this.add.image(0, 0, "d20").setVisible(false);
    this.dieText = text(30, INK, { fontStyle: "bold" }).setOrigin(0.5).setVisible(false);
    this.dieLabel = text(18, "#ffe066", { fontStyle: "bold", stroke: "#000000", strokeThickness: 5 }).setOrigin(0.5, 0).setVisible(false);

    this.moveCard = this.add.graphics().setVisible(false);
    this.moveTitle = text(20, "#d7bde2", { fontStyle: "bold" }).setOrigin(0.5, 0).setVisible(false);
    this.moveBody = text(14, "#f4ecd8", { align: "center", wordWrap: { width: 380 }, lineSpacing: 3 }).setOrigin(0.5, 0).setVisible(false);

    // keyboard and pointer for dialogue
    const kb = this.input.keyboard!;
    kb.on("keydown-SPACE", () => this.advanceDialogue());
    kb.on("keydown-E", () => this.advanceDialogue());
    kb.on("keydown-ENTER", () => this.advanceDialogue());
    kb.on("keydown-ONE", () => this.act("strike"));
    kb.on("keydown-TWO", () => this.act("heal"));
    kb.on("keydown-THREE", () => this.act("shell"));
    this.input.on("pointerdown", () => this.advanceDialogue());

    const bus = this.game.events;
    const handlers: Array<[string, (...a: any[]) => void]> = [
      ["hud", (h: Hero) => this.renderHud(h)],
      ["prompt", (name: string | null) => this.showPrompt(name)],
      ["dialogue", (d: { speaker: string; lines: string[] }) => this.openDialogue(d.speaker, d.lines)],
      ["toast", (t: string) => this.showToast(t)],
      ["banner", (b: { title: string; sub?: string; reward?: string; hold?: number }) => this.showBanner(b)],
      ["raid:begin", () => this.raidBegin()],
      ["raid:state", (r: RaidView) => this.raidState(r)],
      ["raid:end", () => this.raidEnd()],
      ["dice", (d: { rolls: number[]; label: string; sides?: number }) => this.rollDice(d)],
      ["bossmove", (m: { name: string; flavour: string; rule: string; outcome: string }) => this.showMove(m)],
    ];
    handlers.forEach(([ev, fn]) => bus.on(ev, fn, this));
    this.events.once("shutdown", () => handlers.forEach(([ev, fn]) => bus.off(ev, fn, this)));

    this.scale.on("resize", this.layout, this);
    this.events.once("shutdown", () => this.scale.off("resize", this.layout, this));
    this.layout();
    this.renderHud(this.hero);
  }

  update() {
    const night = (this.registry.get("night") as number) ?? 0;
    this.night.setAlpha(night * 0.42);
  }

  // ------------------------------------------------------------ helpers

  private makeButton(label: string, color: number, onClick: () => void, size = 16): Button {
    const res = Math.min(window.devicePixelRatio || 1, 2);
    const txt = this.add.text(0, 0, label, { fontFamily: FONT, fontSize: `${size}px`, color: "#ffffff", fontStyle: "bold", resolution: res }).setOrigin(0.5);
    const bg = this.add
      .rectangle(0, 0, txt.width + 32, txt.height + 18, color, 1)
      .setStrokeStyle(2, 0xf4ecd8, 0.8)
      .setInteractive({ useHandCursor: true });
    txt.setDepth(1);
    let enabled = true;
    bg.on("pointerover", () => enabled && bg.setFillStyle(Phaser.Display.Color.IntegerToColor(color).brighten(15).color));
    bg.on("pointerout", () => bg.setFillStyle(color));
    bg.on("pointerdown", (_p: Phaser.Input.Pointer, _x: number, _y: number, ev: Phaser.Types.Input.EventData) => {
      ev.stopPropagation();
      if (enabled) onClick();
    });
    return {
      bg,
      label: txt,
      setVisible: (v) => {
        bg.setVisible(v);
        txt.setVisible(v);
      },
      setEnabled: (v) => {
        enabled = v;
        bg.setAlpha(v ? 1 : 0.4);
        txt.setAlpha(v ? 1 : 0.5);
      },
      setPosition: (x, y) => {
        bg.setPosition(x, y);
        txt.setPosition(x, y);
      },
    };
  }

  private layout() {
    const w = this.scale.width;
    const h = this.scale.height;
    this.night.setSize(w, h);
    this.raidTint.setSize(w, h);

    this.prompt.setPosition(w / 2, h - 24);
    this.hint.setPosition(14, h - 26).setText("Move: WASD / arrows or tap   Talk: E or tap   Teacher demo: B");
    this.summon.setPosition(w - 16 - this.summon.bg.width / 2, h - 16 - this.summon.bg.height / 2);
    this.toastText.setPosition(w / 2, 16);

    this.bannerTitle.setPosition(w / 2, h * 0.32);
    this.bannerSub.setPosition(w / 2, h * 0.32 + 40).setWordWrapWidth(Math.min(720, w - 40));
    this.bannerReward.setPosition(w / 2, h * 0.32 + 120);

    const dw = Math.min(760, w - 24);
    const dh = 150;
    const dx = (w - dw) / 2;
    const dy = h - dh - 16;
    this.dlgBg.clear();
    this.dlgBg.fillStyle(0x000000, 0.35).fillRoundedRect(dx + 4, dy + 6, dw, dh, 14);
    this.dlgBg.fillStyle(PARCHMENT, 1).fillRoundedRect(dx, dy, dw, dh, 14);
    this.dlgBg.lineStyle(3, 0x8b5a2b, 1).strokeRoundedRect(dx, dy, dw, dh, 14);
    this.dlgSpeaker.setPosition(dx + 20, dy + 14);
    this.dlgText.setPosition(dx + 20, dy + 42).setWordWrapWidth(dw - 40);
    this.dlgMore.setPosition(dx + dw - 16, dy + dh - 10);

    // raid layout
    const barW = Math.min(560, w - 40);
    this.bossName.setPosition(w / 2, 46);
    this.drawBossBar(barW);

    const pw = Math.min(520, w - 24);
    const ph = 132;
    const py = h - ph - 14;
    this.rulePanel.clear();
    this.rulePanel.fillStyle(0x000000, 0.35).fillRoundedRect((w - pw) / 2 + 4, py + 6, pw, ph, 14);
    this.rulePanel.fillStyle(PARCHMENT, 0.97).fillRoundedRect((w - pw) / 2, py, pw, ph, 14);
    this.rulePanel.lineStyle(3, 0x6a4c9c, 1).strokeRoundedRect((w - pw) / 2, py, pw, ph, 14);
    this.ruleText.setPosition(w / 2, py + 12).setWordWrapWidth(pw - 32);
    const by = py + ph - 32;
    const gap = Math.min(170, (pw - 20) / 3);
    this.btnStrike.setPosition(w / 2 - gap, by);
    this.btnHeal.setPosition(w / 2, by);
    this.btnShell.setPosition(w / 2 + gap, by);

    this.die.setPosition(w / 2, h * 0.42);
    this.dieText.setPosition(w / 2, h * 0.42 + 2);
    this.dieLabel.setPosition(w / 2, h * 0.42 + 44);

    this.moveTitle.setPosition(w / 2, 92);
    this.moveBody.setPosition(w / 2, 122);
    this.moveCard.clear();
    this.moveCard.fillStyle(0x1a1030, 0.94).fillRoundedRect(w / 2 - 210, 80, 420, 150, 14);
    this.moveCard.lineStyle(2, 0x7fffd4, 0.8).strokeRoundedRect(w / 2 - 210, 80, 420, 150, 14);

    this.renderHud(this.hero);
  }

  // ------------------------------------------------------------ HUD

  private renderHud(h: Hero) {
    this.hero = h;
    const x = 12;
    const y = 12;
    const pw = 260;
    const ph = 150;
    const color = guildColor(h.guild);
    this.hudBg.clear();
    this.hudBg.fillStyle(0x14101f, 0.82).fillRoundedRect(x, y, pw, ph, 12);
    this.hudBg.lineStyle(2, color, 1).strokeRoundedRect(x, y, pw, ph, 12);
    this.hudBg.fillStyle(color, 1).fillRoundedRect(x, y, 8, ph, { tl: 12, bl: 12, tr: 0, br: 0 });

    this.hudName.setPosition(x + 18, y + 10).setText(`${h.name}  ·  ${h.guild}`);
    const barX = x + 18;
    const barY = y + 38;
    const barW = pw - 36;
    const frac = Phaser.Math.Clamp(h.hp / h.maxHp, 0, 1);
    this.hudHpBar.clear();
    this.hudHpBar.fillStyle(0x3b0d0d, 1).fillRoundedRect(barX, barY, barW, 14, 7);
    this.hudHpBar.fillStyle(frac > 0.5 ? 0x2ecc71 : frac > 0.25 ? 0xf39c12 : 0xe74c3c, 1).fillRoundedRect(barX, barY, Math.max(8, barW * frac), 14, 7);
    this.hudHpText.setPosition(barX + 8, barY).setText(`HP ${h.hp} / ${h.maxHp}`);

    const s = h.stats;
    this.hudStats
      .setPosition(barX, barY + 22)
      .setText(`STR ${s.str}  DEX ${s.dex}  CON ${s.con}\nINT ${s.int}  WIS ${s.wis}  CHA ${s.cha}    XP ${h.xp}`);
    const bag = [`Shells ${h.shells}`, `Herbs ${h.herbs}`];
    if (h.items.length) bag.push(`Pack: ${h.items.slice(-2).join(", ")}${h.items.length > 2 ? ` +${h.items.length - 2}` : ""}`);
    if (h.badges.length) bag.push(`Badges: ${h.badges.join(", ")}`);
    this.hudBag.setPosition(barX, barY + 62).setText(bag.join("   "));
  }

  private showPrompt(name: string | null) {
    if (!name || this.dlgBg.visible || this.raid) {
      this.prompt.setVisible(false);
      return;
    }
    const touch = this.sys.game.device.input.touch;
    this.prompt.setText(touch ? `Tap ${name}` : `Press E: ${name}`).setVisible(true);
  }

  private showToast(t: string) {
    this.toastTween?.stop();
    this.toastText.setText(t).setAlpha(1);
    this.toastTween = this.tweens.add({ targets: this.toastText, alpha: 0, delay: 2600, duration: 600 });
  }

  private showBanner(b: { title: string; sub?: string; reward?: string; hold?: number }) {
    const hold = b.hold ?? 2400;
    const items: Array<[Phaser.GameObjects.Text, string]> = [
      [this.bannerTitle, b.title],
      [this.bannerSub, b.sub ?? ""],
      [this.bannerReward, b.reward ?? ""],
    ];
    items.forEach(([t, s], i) => {
      this.tweens.killTweensOf(t);
      t.setText(s).setAlpha(0).setScale(0.85);
      this.tweens.add({ targets: t, alpha: 1, scale: 1, duration: 450, delay: i * 250, ease: "Back.easeOut" });
      this.tweens.add({ targets: t, alpha: 0, duration: 500, delay: hold + i * 100 });
    });
  }

  // ------------------------------------------------------------ dialogue

  private openDialogue(speaker: string, lines: string[]) {
    this.dlgLines = lines;
    this.dlgIndex = 0;
    this.dlgOpenedAt = this.time.now;
    [this.dlgBg, this.dlgSpeaker, this.dlgText, this.dlgMore].forEach((o) => o.setVisible(true));
    this.prompt.setVisible(false);
    this.summon.setVisible(false);
    this.dlgSpeaker.setText(speaker);
    this.typeLine();
  }

  private typeLine() {
    this.dlgFull = this.dlgLines[this.dlgIndex] ?? "";
    this.dlgText.setText("");
    this.dlgTyping?.remove();
    let n = 0;
    this.dlgTyping = this.time.addEvent({
      delay: 18,
      repeat: this.dlgFull.length - 1,
      callback: () => {
        n++;
        this.dlgText.setText(this.dlgFull.slice(0, n));
        if (n >= this.dlgFull.length) this.dlgTyping = null;
      },
    });
    const last = this.dlgIndex >= this.dlgLines.length - 1;
    this.dlgMore.setText(last ? "Close  [space / tap]" : "Next  [space / tap]");
  }

  private advanceDialogue() {
    if (!this.dlgBg.visible) return;
    if (this.time.now - this.dlgOpenedAt < 200) return;
    if (this.dlgTyping) {
      this.dlgTyping.remove();
      this.dlgTyping = null;
      this.dlgText.setText(this.dlgFull);
      return;
    }
    this.dlgIndex++;
    if (this.dlgIndex < this.dlgLines.length) {
      this.typeLine();
      return;
    }
    [this.dlgBg, this.dlgSpeaker, this.dlgText, this.dlgMore].forEach((o) => o.setVisible(false));
    if (!this.raid) this.summon.setVisible(true);
    this.game.events.emit("dialogue:closed");
  }

  // ------------------------------------------------------------ raid

  private act(action: "strike" | "heal" | "shell") {
    if (!this.raid || this.raid.phase !== "player") return;
    if (action === "shell" && !this.raid.canShell) return;
    this.game.events.emit("raid:action", action);
  }

  private raidBegin() {
    this.summon.setVisible(false);
    this.prompt.setVisible(false);
    this.hint.setVisible(false);
    this.tweens.addCounter({
      from: 0,
      to: 0.32,
      duration: 1200,
      onUpdate: (tw) => this.raidTint.setFillStyle(0x2a0d3d, tw.getValue() ?? 0),
    });
  }

  private raidState(r: RaidView) {
    const first = !this.raid;
    this.raid = r;
    if (first || !this.bossBar.visible) {
      this.bossBar.setVisible(true);
      this.bossName.setVisible(true).setText("The Keeper of Shadows");
    }
    this.drawBossBar(Math.min(560, this.scale.width - 40));

    const choosing = r.phase === "player";
    const showPanel = choosing || r.phase === "resolving" || r.phase === "boss";
    [this.rulePanel, this.ruleText].forEach((o) => o.setVisible(showPanel));
    [this.btnStrike, this.btnHeal, this.btnShell].forEach((b) => {
      b.setVisible(showPanel);
      b.setEnabled(choosing);
    });
    this.btnShell.setEnabled(choosing && r.canShell);
    this.btnShell.label.setText(r.canShell ? `Throw seashell (${this.hero.shells})` : "No seashells");
    this.ruleText.setText(
      r.phase === "boss"
        ? `Round ${r.round}: the Keeper's turn...`
        : `Round ${r.round}: your turn. Choose an action.\nThis round: ${r.rule}`,
    );
    if (choosing) this.hideMove();
    if (r.phase === "victory" || r.phase === "defeat") {
      [this.btnStrike, this.btnHeal, this.btnShell].forEach((b) => b.setVisible(false));
      [this.rulePanel, this.ruleText].forEach((o) => o.setVisible(false));
      this.hideMove();
    }
  }

  private drawBossBar(barW: number) {
    if (!this.raid) return;
    const w = this.scale.width;
    const x = (w - barW) / 2;
    const y = 52;
    const frac = this.raid.bossHp / this.raid.bossMax;
    this.bossBar.clear();
    this.bossBar.fillStyle(0x000000, 0.6).fillRoundedRect(x - 4, y - 4, barW + 8, 26, 10);
    this.bossBar.fillStyle(0x24173f, 1).fillRoundedRect(x, y, barW, 18, 8);
    if (frac > 0) this.bossBar.fillStyle(0x7fffd4, 1).fillRoundedRect(x, y, Math.max(16, barW * frac), 18, 8);
    this.bossName.setText(`The Keeper of Shadows   ${this.raid.bossHp} / ${this.raid.bossMax}`);
  }

  private rollDice(d: { rolls: number[]; label: string; sides?: number }) {
    const sides = d.sides ?? 20;
    [this.die, this.dieText].forEach((o) => o.setVisible(true).setAlpha(1));
    this.dieLabel.setVisible(false);
    this.die.setScale(sides === 4 ? 0.8 : 1.1);
    this.tweens.add({ targets: this.die, angle: 720, duration: 900, ease: "Cubic.easeOut", onComplete: () => this.die.setAngle(0) });
    const spin = this.time.addEvent({
      delay: 60,
      repeat: 13,
      callback: () => this.dieText.setText(String(1 + Math.floor(Math.random() * sides))),
    });
    this.time.delayedCall(950, () => {
      spin.remove();
      this.dieText.setText(d.rolls.join(" · "));
      this.dieLabel.setText(d.label).setVisible(true).setAlpha(1);
      this.tweens.add({ targets: this.dieText, scale: 1.4, duration: 140, yoyo: true });
      this.tweens.add({ targets: [this.die, this.dieText, this.dieLabel], alpha: 0, delay: 1400, duration: 400 });
    });
  }

  private showMove(m: { name: string; flavour: string; rule: string; outcome: string }) {
    [this.moveCard, this.moveTitle, this.moveBody].forEach((o) => o.setVisible(true).setAlpha(0));
    this.moveTitle.setText(m.name);
    this.moveBody.setText(`${m.flavour}\n${m.rule}\n\n${m.outcome}`);
    this.tweens.add({ targets: [this.moveCard, this.moveTitle, this.moveBody], alpha: 1, duration: 300 });
  }

  private hideMove() {
    [this.moveCard, this.moveTitle, this.moveBody].forEach((o) => o.setVisible(false));
  }

  private raidEnd() {
    this.raid = null;
    this.bossBar.setVisible(false);
    this.bossName.setVisible(false);
    [this.rulePanel, this.ruleText].forEach((o) => o.setVisible(false));
    [this.btnStrike, this.btnHeal, this.btnShell].forEach((b) => b.setVisible(false));
    this.hideMove();
    this.tweens.addCounter({
      from: 0.32,
      to: 0,
      duration: 900,
      onUpdate: (tw) => this.raidTint.setFillStyle(0x2a0d3d, tw.getValue() ?? 0),
    });
    this.summon.setVisible(true);
    this.hint.setVisible(true);
  }
}
