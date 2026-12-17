import { openingScene } from './scene-opening.js';
import { duetScene } from './scene-duet.js';

export const duration = 4;
export const shots = [
  { id: 'S01', mode: 'openingScene', name: 'S01 · Opening', start: 0, end: 2 },
  { id: 'S02', mode: 'duetScene',    name: 'S02 · Duet',    start: 2, end: 4 },
];

export function frameSVG(t) {
  const body = t < 2 ? openingScene(t) : duetScene(t - 2);
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080" width="1920" height="1080">${body}</svg>`;
}
