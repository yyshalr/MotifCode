export function renderBadge(t, id, spec) {
  const bob = (Math.sin(t * 3.0 + (spec.x * 0.01)) * 10).toFixed(1);
  const tilt = spec.tilt ?? 0;
  return `<g id="${id}" data-character="${id}" transform="translate(${spec.x} ${spec.y + Number(bob)}) rotate(${tilt}) scale(${spec.scale})">
    <rect x="-110" y="-54" width="220" height="108" rx="24" fill="${spec.fill}" opacity="0.92"/>
    <text x="0" y="10" text-anchor="middle" font-size="28" font-weight="600" fill="#FFFFFF">${spec.label}</text>
  </g>`;
}
