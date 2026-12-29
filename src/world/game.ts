// src/world/game.ts
import Phaser from "phaser";
import VillageScene from "./VillageScene";
import UIScene from "./UIScene";
import type { Hero } from "./hero";

export function createWorldGame(parent: HTMLElement, hero: Hero): Phaser.Game {
  const game = new Phaser.Game({
    type: Phaser.AUTO,
    parent,
    backgroundColor: "#10131f",
    pixelArt: false,
    antialias: true,
    scale: { mode: Phaser.Scale.RESIZE, width: parent.clientWidth || 960, height: parent.clientHeight || 600 },
    physics: { default: "arcade", arcade: { gravity: { x: 0, y: 0 }, debug: false } },
    input: { activePointers: 2 },
    scene: [],
  });
  game.scene.add("ui", UIScene, false);
  game.scene.add("village", VillageScene, true, { hero });
  return game;
}
