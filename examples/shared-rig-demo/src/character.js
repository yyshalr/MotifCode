// Shared character definition: single source of truth for base geometry & appearance.
// Extend via optional parameters rather than redrawing the character in each shot.
export function actor(id, opts = {}) {
  const {
    x = 960,
    y = 540,
    scale = 1,
    tilt = 0,
    accent = '#7966e9',
    opacity = 1,
    pose = 'idle',
  } = opts;
  const armLift = pose === 'wave' ? -28 : pose === 'cheer' ? -44 : 0;
  return `<g id="${id}" data-character="${id}" opacity="${opacity}" transform="translate(${x} ${y}) rotate(${tilt}) scale(${scale})">
    <circle class="body" cx="0" cy="0" r="68" fill="${accent}" stroke="#292738" stroke-width="6"/>
    <path class="scarf" d="M -52 38 L 0 58 L 52 38" fill="none" stroke="#ffffff" stroke-width="10" stroke-linecap="round"/>
    <path class="arm" d="M 56 6 L 106 ${-8 + armLift}" fill="none" stroke="#292738" stroke-width="8" stroke-linecap="round"/>
    <circle cx="-22" cy="-12" r="7" fill="#ffffff"/>
    <circle cx="22" cy="-12" r="7" fill="#ffffff"/>
  </g>`;
}
