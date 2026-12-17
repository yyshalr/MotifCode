import {skyPaint, afternoon, evening, railing} from './pier.js';
import {portraitInk, operator} from './portrait.js';

export const title = '潮汐来信';
export const duration = 8;

const type = 'Songti SC,STSong,Hiragino Mincho ProN,serif';
const optics = `
  <radialGradient id="light"><stop stop-color="#fffacd"/><stop offset=".4" stop-color="#ffd898" stop-opacity=".65"/><stop offset="1" stop-color="#ff9153" stop-opacity="0"/></radialGradient>
  <linearGradient id="shade" x2="0" y2="1"><stop stop-color="#081430" stop-opacity="0"/><stop offset="1" stop-color="#071530" stop-opacity=".66"/></linearGradient>
  <linearGradient id="paper" x2=".75" y2="1"><stop stop-color="#fff7df"/><stop offset="1" stop-color="#fedcbb"/></linearGradient>
  <path id="glint" d="M0-18Q2-2 12 0Q2 2 0 18Q-2 2-12 0Q-2-2 0-18" fill="#fff9db"/>`;

function ramp(x) {
  const n = Math.min(1, Math.max(0,x));
  return n*n*(3-2*n);
}

function letter(u) {
  const reveal = ramp(1.86*u);
  const lean = -4.8 + 4*Math.exp(-2.2*u) + Math.cos(1.7*u)*.6;
  return `<g id="postcard" opacity="${Math.min(reveal,ramp((6.1-u)*1.9))}" transform="translate(${81-164*(1-reveal)} ${138+Math.sin(u*2)*6}) rotate(${lean} 238 133) scale(.935)">
    <defs>
      <mask id="unfold">
        <path fill="white" d="M-30-22 H${-20+690*reveal}l-110 330H-30Z"/>
        <g stroke="#000" stroke-width="7" stroke-dasharray="1 12" fill="none" stroke-linecap="round">
          <path d="M3 5v253M520 5v253"/>
        </g>
      </mask>
    </defs>
    <path mask="url(#unfold)" transform="translate(10 11)" d="M0 0H522V261H0Z" fill="#15294b" opacity=".27"/>
    <g mask="url(#unfold)">
      <path d="M0 0H522V261H0Z" fill="url(#paper)"/>
      <path d="M11 5H513M11 256H513" stroke="#db6757" stroke-width="6" stroke-dasharray="10 21"/>
      <path d="M25 19H496V242H25Z" stroke="#e4a888" stroke-width="1" fill="none"/>
      <path d="M42 71H383M42 192H480" fill="none" stroke="#2d5371" stroke-width="1"/>
      <g fill="#233e57" font-family="Baskerville,Georgia,serif">
        <text x="45" y="55" font-size="19" letter-spacing="4">THE TIDE LETTER</text>
        <text x="43" y="166" font-size="92" font-family="${type}" font-weight="700" letter-spacing="14">潮汐来信</text>
        <text x="46" y="224" font-size="15" letter-spacing="3.5">AZURE COAST</text>
        <text x="474" y="224" text-anchor="end" font-size="17" font-style="italic">From Lin, at the breakwater</text>
      </g>
      <g transform="translate(441 57) rotate(13)" fill="none" stroke="#d8534c">
        <circle r="32" stroke-width="2"/><circle r="26"/>
        <path d="M0-20L4-5L20 0L4 5L0 20L-4 5L-20 0L-4-5Z" stroke-width="1.6"/>
        <path d="M-79 7q14-5 28 0t28 0M-78 14q14-5 28 0t28 0M-75 21q14-5 28 0t28 0" stroke-width="1.7"/>
      </g>
    </g>
    <path d="M34-14h98l-4 30H32Z" transform="rotate(-5 70 0)" fill="#c8d6cf" opacity=".72"/>
  </g>`;
}

function flecks(u) {
  return Array.from({length: 23}, (_, i) => {
    const x = (37*u + i*693 + 18*Math.sin(i+u))%1300 - 10;
    const y = 729-((i*79 + u*(21+i%5*12))%748);
    const size = .18 + i%4*.1 + .13*Math.sin(i*9+u*3);
    return `<use href="#glint" transform="translate(${x} ${y}) rotate(26) scale(${size})" opacity="${.72+.24*Math.cos(i+4*u)}"/>`;
  }).join('');
}

function afterglow(u) {
  const peak = Math.exp(-3*(u-3.67)*(u-3.67));
  return `<g id="sun-glass" style="mix-blend-mode:screen" opacity="${.62+.32*peak}">
    <circle cx="619" cy="416" r="${88+170*peak}" fill="url(#light)"/>
    <ellipse cx="577" cy="411" rx="${108+82*peak}" ry="2" fill="#ffe9b7"/>
    <circle cx="${807+8*u}" cy="560" r="34" stroke="#ff9a70" stroke-width="2" fill="none" opacity=".45"/>
    <circle cx="${895+23*u}" cy="628" r="${69+18*peak}" fill="url(#light)" opacity=".32"/>
    <use href="#glint" transform="translate(${627+3*u} 412) scale(${.5+1.2*peak})"/>
  </g>`;
}

function line(u, text, id, span) {
  const open = ramp(4*u);
  return `<g id="${id}" transform="translate(90 ${561+12*(1-open)})" opacity="${Math.min(open,ramp((span-u)*3))}">
    <path d="M0 0H30M0 8H17" stroke="#ffd493" stroke-width="3"/>
    <text x="46" y="12" fill="#fffdef" font-size="26" font-family="${type}" letter-spacing="3">${text}</text>
  </g>`;
}

export function frameSVG(t) {
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1280 720" width="1280" height="720">
    <defs>${skyPaint}${portraitInk}${optics}</defs>
    <rect id="ground" width="1280" height="720" fill="#162742"/>
    ${t>=0 && t<4.25 ? afternoon(t) : ''}
    ${t>=3.2 && t<8 ? evening(t-3.2) : ''}
    <path d="M0 418H1280V720H0Z" fill="url(#shade)"/>
    ${t>=0 && t<8 ? railing(t) : ''}
    ${t>=0.12 && t<8 ? operator(t-.12) : ''}
    ${t>=.64 && t<6.74 ? letter(t-.64) : ''}
    ${t>=0 && t<8 ? afterglow(t) : ''}
    <g id="salt">${flecks(t)}</g>
    ${t>=1.5 && t<4.8 ? line(t-1.5,"收到请回答。这里是潮岬电台。","signal",3.3) : ''}
    ${t>=4.81 && t<7.72 ? line(t-4.81,"风停以前，我会一直听着。","answer",2.91) : ''}
    <g fill="#fff4d3" font-family="Avenir Next,Helvetica,sans-serif" font-weight="600" font-size="14" letter-spacing="2.8">
      <path d="M46 62V39H69M1211 39H1234V62M46 658V681H69M1211 681H1234V658" fill="none" stroke="#fff4cd" stroke-width="2"/>
      <text x="86" y="64">ON AIR</text>
      <circle cx="69" cy="59" r="5" fill="#ff7961" opacity="${.63+.37*Math.sin(t*4)}"/>
      <path d="M169 59H263" stroke="#fff4cd"/>
      <path d="M186 59v${-3+2*Math.sin(t*5)}M192 59v${5+4*Math.sin(t*12)}M198 59v${-7+6*Math.sin(t*17)}M204 59v${3+2*Math.sin(t*12)}M210 59v${-9+6*Math.sin(t*10)}M216 59v${6+5*Math.sin(t*8)}M222 59v-5M228 59v4" stroke="#fff4cd" stroke-width="2"/>
      <text x="289" y="64">82.6 FM</text>
      <text x="86" y="661" letter-spacing="4.5">COASTAL RADIO  /  07</text>
      <text x="1201" y="64" text-anchor="end">17:54</text>
    </g>
    <rect id="fade" width="1280" height="720" fill="#162742" opacity="${1-Math.min(ramp(t*2.6),ramp((8-t)*1.65))}"/>
  </svg>`;
}
