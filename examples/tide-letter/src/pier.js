// Distances are in the 1280 × 720 picture plane. Faster movement is
// reserved for the rail in front of the water and the operator.
export const skyPaint = `
  <linearGradient id="apricot" x2="0" y2="1">
    <stop stop-color="#40699b"/><stop offset=".34" stop-color="#9babbf"/>
    <stop offset=".65" stop-color="#f9bf9b"/><stop offset="1" stop-color="#fff0bc"/>
  </linearGradient>
  <linearGradient id="twilight" x2="0" y2="1">
    <stop stop-color="#182647"/><stop offset=".42" stop-color="#4c558d"/>
    <stop offset=".78" stop-color="#a179aa"/><stop offset="1" stop-color="#f0a886"/>
  </linearGradient>
  <linearGradient id="sea" x2=".06" y2="1">
    <stop stop-color="#82b1bc"/><stop offset=".36" stop-color="#377e9c"/>
    <stop offset="1" stop-color="#123956"/>
  </linearGradient>
  <linearGradient id="deep" x2=".06" y2="1">
    <stop stop-color="#625986"/><stop offset=".43" stop-color="#273f77"/><stop offset="1" stop-color="#111e43"/>
  </linearGradient>
  <radialGradient id="glare">
    <stop stop-color="#fff6b5" stop-opacity=".96"/><stop offset=".36" stop-color="#ffd09b" stop-opacity=".6"/>
    <stop offset="1" stop-color="#ff947e" stop-opacity="0"/>
  </radialGradient>
  <linearGradient id="foam" x2="0" y2="1"><stop stop-color="#fffeed"/><stop offset="1" stop-color="#ffbb8d"/></linearGradient>
  <path id="gull" d="M-21-4Q-8-5 0 3Q7-6 17-8Q8-4 0 6Q-12-2-21-4" fill="#fff8e6"/>
  <g id="beacon">
    <path d="M-13 0L-7-62H7L13 0Z" fill="#e9d0ac"/><path d="M-11-22L-9-39H9L11-22Z" fill="#c5685d"/>
    <path d="M2 0V-62H7L13 0Z" fill="#564e69" opacity=".58"/>
    <path d="M-12-60H12V-65H-12ZM-10-76L0-84L10-76ZM-8-65V-76H8V-65" fill="#433e5d"/>
    <path d="M-5-67V-74H5V-67" fill="#fff5c8"/><path d="M0-80V-93M-12-68V-60M12-68V-60" stroke="#433e5d" stroke-width="1.6"/>
  </g>`;

function waves(u, night) {
  return Array.from({length: 36}, (_, i) => {
    const x = (i * 401 + 27 * u) % 1420 - 90;
    const y = 468 + i * i * .18;
    const width = 23 + 34 * (1 + Math.sin(i * 753 + u)) + i;
    return `<path d="M${x} ${y}l${width} -1.5 -16 ${1 + i / 12}z" fill="${night ? '#9f9cd4' : '#a9d8df'}" opacity=".57"/>`;
  }).join('');
}

function reflection(u, sun) {
  return Array.from({length: 23}, (_, i) => {
    const w = 32 + 28 * Math.sin(i * 19 + u * 3.5) + i * 1.37;
    const j = 15 * Math.cos(u * 3 + i) + 2.6 * i * Math.sin(i * 252);
    return `<path d="M${sun+j-w} ${464+i*i*.49}h${2*w}l-14 ${.8+i*.28}h${9-w}l-8 -2Z"/>`;
  }).join('');
}

function harbor(u, night) {
  const sun = 617 + 4 * u;
  const coast = night ? '#473b67' : '#817a91';
  return `<rect width="1280" height="465" fill="url(#${night ? 'twilight' : 'apricot'})"/>
    <path d="M39 133h3M137 120h4M270 26h2M466 80h3M567 55h2M624 176h3M695 125h3M1158 76h4M1180 182h3M1059 130h3"
          stroke="#fffbe9" stroke-width="3" opacity="${night ? .61 : 0}"/>
    <ellipse cx="${sun}" cy="418" rx="415" ry="322" fill="url(#glare)" opacity="${night ? .29 : 1}"/>
    <circle cx="${sun}" cy="${night ? 235 : 389 + 4*u}" r="${night ? 47 : 89}" fill="#fff9c8"/>
    <g transform="translate(${-8*u} 0)" fill="#fff1cb" opacity="${night ? .21 : .59}">
      <path d="M-40 166L170 152 292 129 399 134 449 141 261 143 251 155 608 151 311 165 215 162Z"/>
      <path d="M367 108L472 94 585 97 550 106 670 104 489 119 454 108Z"/>
      <path d="M475 320L538 303 633 303 604 312 795 301 690 315Z"/>
      <path d="M-80 369L51 342 143 337 115 348 419 349 468 358 281 355 119 370Z"/>
      <path d="M408 381L765 362 852 363 657 375Z"/>
    </g>
    <g transform="translate(${-4*u} 0)" fill="${coast}">
      <path opacity=".5" d="M0 415L85 366 252 411 324 386 446 427 560 458H1350V471H0Z"/>
      <path opacity=".72" d="M-20 387L50 405 94 381 182 409 207 398 280 421 392 451 525 455V464H-20Z"/>
      <path d="M-32 431H24V409H70V422L95 415 118 424V406H129V418H158V430H176V415H205V434H222V424H283V443H336V436H360V444H397V453H474L499 461H-32Z"/>
      <path d="M297 443V382H300V443M273 393H327L315 397H273Z"/>
      <path d="M298 382L276 395M298 382L324 394V421M310 445V398H312V432" stroke="${coast}" fill="none" stroke-width="1.5"/>
      <use href="#beacon" x="465" y="459"/>
      <circle cx="465" cy="389" r="${21+12*Math.cos(u*3)}" fill="url(#glare)"/>
      <path d="M393 460L423 448 448 452 477 451 510 458H590V464H393Z"/>
    </g>
    <rect y="461" width="1280" height="259" fill="url(#${night ? 'deep' : 'sea'})"/>
    <path d="M0 462H1280" stroke="#fff2c6" stroke-width="2" opacity=".9"/>
    ${waves(u,night)}
    <g fill="url(#foam)" opacity="${night ? .46 : .92}">${reflection(u,sun)}</g>
    <g transform="translate(${198+16*u} ${481+1.7*Math.sin(u*2)})" fill="#354360">
      <path d="M-34-8H42L32 0H-24ZM-24-9V-14H2V-22H16V-9ZM-6-14V-40H-5V-14Z"/>
      <path d="M3-18H11" stroke="#ffdd97" stroke-width="3"/>
      <path d="M-29 4H35L-3 8ZM-20 11H9L-4 14Z" opacity=".55"/>
    </g>
    <g transform="translate(${666-29*u} ${201+9*Math.sin(u)})" opacity=".9">
      <use href="#gull"/><use href="#gull" transform="translate(47 -23) scale(.72)"/>
      <use href="#gull" transform="translate(79 12) scale(.48)"/>
    </g>`;
}

export function afternoon(u) {
  return `<g id="jetty">${harbor(u,false)}</g>`;
}

export function evening(u) {
  const x = Math.min(1560, -100 + u * 1720);
  return `<g id="last-ferry">
    <defs><clipPath id="horizon-wipe"><path d="M0 0H${x}L${x-268} 720H0Z"/></clipPath></defs>
    <g clip-path="url(#horizon-wipe)">${harbor(u,true)}</g>
    <path d="M${x} 0l-268 720" stroke="#fff7dc" stroke-width="3"/>
  </g>`;
}

export function railing(u) {
  const shift = -35*u;
  return `<g id="rail" transform="translate(${shift} 0)" fill="#162c48">
    <path d="M0 596L1640 668V680L0 611ZM0 663L1640 709V713L0 667Z"/>
    <path d="M0 596L1640 668" stroke="#f5c395" stroke-width="3"/>
    <path d="M23 599H43V720H23ZM449 618H469V720H449ZM866 636H885V720H866ZM1248 654H1267V720H1248Z"/>
    <path d="M0 652L1640 702" stroke="#14243b" stroke-width="1.6"/>
  </g>`;
}
