// Motif Code Standard Layer Demo — canonical Stage 1 reference project
// Conforms to motif-code Skill: independent layers, expandable groups, shared definition with per-instance specs,
// dynamic collection, and source-backed opacity / mix-blend-mode / clip-path / mask compositing.

import { renderBadge } from './badge-def.js';

export const duration = 8.0;
export const cuts = [
  { id: 'S01', mode: 'intro', start: 0.0, end: 4.0, label: 'S01 · 图层与编组展示' },
  { id: 'S02', mode: 'blend', start: 4.0, end: 8.0, label: 'S02 · 合成混合与蒙版' }
];

const badgeSpecs = [
  { id: 'badge-left', x: 540, y: 680, scale: 1.0, tilt: 0, fill: '#7966E9', label: 'Left' },
  { id: 'badge-right', x: 1380, y: 680, scale: 1.0, tilt: 0, fill: '#E0933B', label: 'Right' }
];

const bgColor = '#F7F7FC';
const accentPurple = '#7966E9';
const accentAmber = '#E0933B';

function renderSparkles(t) {
  const items = [];
  for (let i = 0; i < 6; i++) {
    const a = (i / 6) * Math.PI * 2 + t * 0.6;
    const cx = (960 + Math.cos(a) * 320).toFixed(1);
    const cy = (420 + Math.sin(a) * 180).toFixed(1);
    items.push(`<circle cx="${cx}" cy="${cy}" r="10" fill="${accentAmber}" opacity="0.72"/>`);
  }
  return `<g id="sparkle-ring" data-group="sparkle-ring" data-dynamic="6">${items.join('')}</g>`;
}

export function frameSVG(t) {
  const pulse = (1 + Math.sin(t * 2.4) * 0.06).toFixed(3);
  const floatY = (Math.sin(t * 1.8) * 18).toFixed(1);
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080" width="1920" height="1080" data-shot="${t < 4 ? 'S01' : 'S02'}">
  <defs>
    <clipPath id="stage-clip"><rect x="140" y="90" width="1640" height="900" rx="36"/></clipPath>
    <mask id="fade-mask">
      <rect width="1920" height="1080" fill="#FFFFFF"/>
      <circle cx="960" cy="420" r="240" fill="#888888"/>
    </mask>
  </defs>
  <rect id="stage-bg" data-layer="stage-bg" width="1920" height="1080" fill="${bgColor}"/>
  <g id="hero-emblem" data-group="hero-emblem" transform="translate(960 420) scale(${pulse})" opacity="1">
    <circle id="emblem-halo" data-layer="emblem-halo" cx="0" cy="0" r="190" fill="${accentPurple}" opacity="0.16" style="mix-blend-mode: multiply;"/>
    <circle id="emblem-ring" data-layer="emblem-ring" cx="0" cy="0" r="142" fill="none" stroke="${accentPurple}" stroke-width="10"/>
    <rect id="emblem-core" data-layer="emblem-core" x="-64" y="-64" width="128" height="128" rx="28" fill="${accentAmber}" opacity="0.88" style="mix-blend-mode: screen;"/>
  </g>
  <rect id="accent-ribbon" data-layer="accent-ribbon" x="320" y="${490 + Number(floatY)}" width="1280" height="36" rx="18" fill="${accentPurple}" opacity="0.32" style="mix-blend-mode: multiply;"/>
  ${badgeSpecs.map(spec => renderBadge(t, spec.id, spec)).join('\n  ')}
  ${renderSparkles(t)}
  <text id="stage-title" data-layer="stage-title" x="960" y="160" text-anchor="middle" font-size="44" font-weight="700" fill="#21212E">Motif Code · Stage 1 Layer Demo</text>
</svg>`;
}
