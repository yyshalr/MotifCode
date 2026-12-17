import { actor } from './character.js';

export function animateSway(t, amp = 18) {
  return Math.sin(t * Math.PI * 2) * amp;
}

export function openingScene(t) {
  const stars = Array.from({ length: 6 }, (_, i) => {
    const sx = 240 + i * 280;
    const sy = 160 + Math.sin(t * 2 + i) * 18;
    return `<circle class="star-dot" cx="${sx}" cy="${sy.toFixed(1)}" r="10" fill="#a897f4"/>`;
  }).join('');
  return `<g data-shot="S01" data-camera="stage">
    <rect id="bg-sky" x="0" y="0" width="1920" height="1080" fill="#f7f7fc"/>
    <path id="ribbon" d="M 180 840 L 960 760 L 1740 840" fill="none" stroke="#d5cdf7" stroke-width="14"/>
    <g id="star-field">${stars}</g>
    ${actor('hero', { x: 640 + animateSway(t, 24), y: 560, scale: 1.1, tilt: -4, pose: 'wave' })}
  </g>`;
}
