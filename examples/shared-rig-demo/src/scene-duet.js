import { actor } from './character.js';

// Per-instance parameter specs: shared generator, independent transform parameters.
const duetSpecs = [
  { id: 'hero',    x: 700,  y: 580, scale: 1.0,  tilt: 6,  accent: '#7966e9', pose: 'cheer', hopAmp: 28 },
  { id: 'partner', x: 1220, y: 580, scale: 0.95, tilt: -6, accent: '#e0933b', pose: 'wave',  hopAmp: 12 },
];

export function duetScene(t) {
  const pulse = Math.abs(Math.sin(t * Math.PI * 2));
  const performers = duetSpecs.map(spec =>
    actor(spec.id, {
      ...spec,
      y: spec.y - pulse * spec.hopAmp,
    })
  ).join('');

  return `<g data-shot="S02" data-camera="stage">
    <rect id="bg-duet" x="0" y="0" width="1920" height="1080" fill="#efebfd"/>
    <g id="duet-emblem" data-group="duet-emblem" transform="translate(960 220)">
      <circle id="duet-emblem-ring" cx="0" cy="0" r="112" fill="none" stroke="#c5baf5" stroke-width="4"/>
      <text id="duet-title" x="0" y="14" text-anchor="middle" font-size="42" font-weight="700" fill="#52436f">DUET STAGE</text>
    </g>
    ${performers}
  </g>`;
}
