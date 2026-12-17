// Lin, keeper of the shore station. Wind moves the loose locks and the
// silk tie independently. The collar and the headset stay on the body.
export const portraitInk = `
  <linearGradient id="ink" x1=".1" y1="0" x2=".8" y2="1">
    <stop stop-color="#245269"/><stop offset=".52" stop-color="#1b314c"/><stop offset="1" stop-color="#121d3a"/>
  </linearGradient>
  <linearGradient id="hair" x1=".35" y1="0" x2=".65" y2="1">
    <stop stop-color="#315d74"/><stop offset=".29" stop-color="#24647c"/><stop offset=".67" stop-color="#173556"/>
    <stop offset="1" stop-color="#172744"/>
  </linearGradient>
  <linearGradient id="silk" x1="0" y1="0" x2=".3" y2="1">
    <stop stop-color="#ff9878"/><stop offset=".42" stop-color="#de515f"/><stop offset="1" stop-color="#8e344e"/>
  </linearGradient>
  <linearGradient id="skin" x1="0" y1="0" x2=".89" y2=".43">
    <stop stop-color="#fff0cb"/><stop offset=".55" stop-color="#ffdab6"/><stop offset="1" stop-color="#ef9d8b"/>
  </linearGradient>
  <radialGradient id="blush"><stop stop-color="#ed786f" stop-opacity=".48"/><stop offset="1" stop-color="#ed786f" stop-opacity="0"/></radialGradient>
  <linearGradient id="iris" x2="0" y2="1">
    <stop stop-color="#192739"/><stop offset=".41" stop-color="#924847"/><stop offset="1" stop-color="#ffc369"/>
  </linearGradient>
  <linearGradient id="linen" x2=".82" y2=".4"><stop stop-color="#fff6d9"/><stop offset="1" stop-color="#8cb2c9"/></linearGradient>
  <linearGradient id="rim"><stop stop-color="#fff4bc"/><stop offset="1" stop-color="#fda97e" stop-opacity=".21"/></linearGradient>`;

function eye(u) {
  const blink = Math.max(0,1-12*Math.abs(u-1.24),1-11*Math.abs(u-4.87));
  const glance = 5*Math.cos(u*.89);
  return `<g id="look" transform="translate(0 294) scale(1 ${1-.98*blink}) translate(0 -294)">
    <path d="M140 293Q169 258 224 278L212 297Q188 326 147 314Z" fill="#fff7de"/>
    <path d="M141 292Q169 256 224 278L217 287Q178 267 141 298" fill="#b7979f"/>
    <g transform="translate(${glance} 0)">
      <path d="M158 279Q175 270 196 274C209 308 186 323 165 312Q149 304 158 279" fill="url(#iris)" stroke="#293044" stroke-width="2"/>
      <ellipse cx="173" cy="290" rx="10" ry="19" fill="#302539"/>
      <path d="M181 301Q192 297 194 288Q193 310 172 311L168 306Z" fill="#ffd472"/>
      <circle cx="182" cy="281" r="6.7" fill="#fffef0"/><circle cx="160" cy="299" r="3.7" fill="#fffceb"/>
      <path d="M185 301l5-2-2 7-5 1Z" fill="#fff1ae"/>
    </g>
    <path d="M136 297Q149 266 181 266Q214 269 232 260L225 270L246 264Q226 282 214 286Q171 262 136 297" fill="#222238"/>
    <path d="M140 283Q169 251 219 262Q170 248 140 283M209 300L226 294L211 298M159 318Q170 321 191 315Q178 322 159 318" fill="#713f4b"/>
  </g>
  <path d="M142 294Q177 ${281+25*blink} 224 284" stroke="#312339" fill="none" stroke-width="5" opacity="${blink}"/>`;
}

function hairInWind(u) {
  const a = Math.sin(2.17*u), b = Math.sin(3.5*u+.9);
  return `<g id="sea-wind" fill="url(#ink)">
    <path d="M125 211C94 110 198 18 308 40Q428 43 462 172
      C507 286 641 ${196+a*37} 730 ${262+b*43}
      C560 ${199+24*a} 596 ${430+42*b} 389 391
      Q441 465 632 ${433+69*b}Q427 542 214 462L146 335Z"/>
    <path d="M207 143C68 209 193 391 50 ${445+23*a}Q86 445 113 416
      Q103 453 44 489Q151 471 211 346Z"/>
    <path d="M370 157C502 328 530 ${114+a*32} 750 ${181+32*b}Q628 ${155+b*28} 539 232
      Q400 303 362 224" fill="#23425d"/>
    <path d="M429 265C520 412 646 ${290-21*b} 754 ${330-47*a}
      C632 ${331-45*a} 549 488 405 364Q474 405 507 366Q443 359 429 265" fill="#223a59"/>
    <g fill="none" stroke-linecap="round">
      <path d="M389 141C490 322 588 ${86-24*b} 674 ${176-37*a}
        M399 293Q451 455 695 ${333-a*42}M174 243Q128 426 27 ${417-26*b}" stroke="#1b344c" stroke-width="3"/>
      <path d="M402 126C522 254 593 ${58-23*b} 743 ${192-27*a}
        M154 226C63 356 180 383 57 ${443-16*a}" stroke="#fcad82" stroke-width="2"/>
      <path d="M424 183Q469 306 678 ${243+52*a}" stroke="#39788a" stroke-width="10"/>
      <path d="M437 307Q521 392 692 ${311-49*a}" stroke="#387287" stroke-width="5"/>
    </g>
  </g>`;
}

function jacket(u) {
  const angle = Math.sin(u*1.67)*8;
  return `<g id="uniform">
    <path d="M206 394L216 480L153 525L302 600L438 487L339 445L317 295Z" fill="url(#skin)" stroke="#924655" stroke-width="2"/>
    <path d="M207 420L214 478L262 445Q278 460 307 504L371 462L317 313" fill="#cc7773"/>
    <path d="M163 473L223 517L177 711L102 669Z" fill="url(#linen)"/>
    <path d="M95 745L152 578Q179 538 239 499L417 457L495 539Q546 568 596 760Z" fill="url(#ink)" stroke="#101b36" stroke-width="4"/>
    <path d="M106 733L176 579L145 590L247 504L301 516L175 720Z" fill="#335674"/>
    <path d="M202 587L140 727L102 748L147 600Z" fill="#0e243d"/>
    <path d="M321 516L220 686L408 525L492 564L407 432Z" fill="url(#linen)" stroke="#384e68" stroke-width="2"/>
    <path d="M277 611L403 492L454 536M291 611L399 506L457 545" stroke="#2f526e" stroke-width="5" fill="none"/>
    <path d="M365 587Q463 496 539 595Q587 668 584 747H303Z" fill="#203d5a"/>
    <path d="M518 570Q421 486 335 625L375 593L346 671Q415 539 518 570" fill="#406783"/>
    <path d="M362 740L423 626L405 698L520 614L462 738" fill="#192e49"/>
    <path d="M538 642L561 695L497 713L482 658Z" fill="#24334c" stroke="#d5ae78" stroke-width="3"/>
    <path d="M505 676L532 669M508 685L535 678M511 694L538 687" stroke="#fac981" stroke-width="4"/>
    <path d="M180 491L116 617L87 738M354 623Q398 536 478 554" stroke="url(#rim)" stroke-width="6" fill="none"/>
    <g transform="rotate(${angle} 282 483)">
      <path d="M267 483Q373 425 486 449C584 467 631 399 734 342L686 427L723 451C613 465 535 534 436 504Q344 478 267 513Z" fill="url(#silk)"/>
      <path d="M268 488C460 424 479 530 719 359Q633 457 509 475Q397 445 268 499" fill="#ffaf85"/>
      <path d="M262 482C392 430 495 493 665 568C536 574 425 469 366 519L280 512Z" fill="#993850"/>
    </g>
    <path d="M151 438Q244 471 362 399L418 434L400 476Q326 522 232 568L136 510L159 480Z" fill="url(#silk)" stroke="#792f4b" stroke-width="2"/>
    <path d="M151 442Q240 479 361 400L380 415L295 452L266 474L370 445Q241 513 153 475Z" fill="#ffac83"/>
    <path d="M139 511Q294 503 371 454Q342 492 232 566L197 546L286 510L182 532Z" fill="#ae4055"/>
    <path d="M147 442L156 479L137 506L175 531" stroke="#ffdd9a" stroke-width="4" fill="none"/>
    <path d="M146 493L218 520L211 552L178 557L146 532Z" fill="#ec6a66"/>
    <g transform="translate(180 527) rotate(18)">
      <rect x="-25" y="-15" width="50" height="30" rx="6" fill="#202f46" stroke="#ffd48a" stroke-width="4"/>
      <path d="M-12-6L0 5L12-6M-12 7L-5 0M12 7L5 0" stroke="#ffc575" stroke-width="2.5" fill="none"/>
    </g>
    <path d="M170 552L248 581L208 629L218 607L181 621Z" fill="#c55059"/>
    <path d="M161 543L129 575L110 703L137 671L161 677L184 553Z" fill="url(#silk)"/>
    <path d="M130 578L118 655L167 562Z" fill="#ffab75"/>
  </g>`;
}

function headset() {
  return `<g id="receiver">
    <path d="M114 206C135 7 414 -45 369 297" fill="none" stroke="#101b37" stroke-width="18"/>
    <path d="M129 154C187 16 382 -20 367 230" fill="none" stroke="#edaf80" stroke-width="5"/>
    <path d="M361 252Q347 221 369 208L382 209L380 265Z" fill="#dcb67d" stroke="#162643" stroke-width="4"/>
    <rect x="297" y="239" width="100" height="131" rx="47" fill="#131c37" stroke="#497088" stroke-width="5" transform="rotate(15 347 301)"/>
    <g transform="rotate(15 364 305)">
      <rect x="321" y="245" width="88" height="119" rx="41" fill="#3d6078" stroke="#121e37" stroke-width="3"/>
      <rect x="329" y="251" width="72" height="105" rx="34" fill="#1b314e" stroke="#ffc889" stroke-width="3"/>
      <path d="M365 266L377 296L365 335L352 296Z" fill="#ef795e"/>
      <path d="M365 276V323L356 296Z" fill="#ffc87c"/>
      <path d="M337 301H393M344 295H386M347 307H383" stroke="#ffdc96" stroke-width="2"/>
    </g>
    <path d="M362 366C361 422 274 449 263 520S332 712 224 796" stroke="#131f37" stroke-width="5" fill="none"/>
    <path d="M355 327Q317 414 143 406" stroke="#17233c" stroke-width="6" fill="none"/>
    <path d="M331 363Q263 413 147 404" stroke="#8ba5ac" stroke-width="2" fill="none"/>
    <rect x="119" y="394" width="49" height="20" rx="10" fill="#14243f" transform="rotate(6 145 400)"/>
    <circle cx="130" cy="400" r="3" fill="#f4b37d"/>
  </g>`;
}

function face(u) {
  const speaking = u>1.4 && u<2.71 || u>2.96 && u<4.5 || u>4.78 && u<5.86 || u>6 && u<7.29;
  const lip = speaking ? 4 + 3.3*Math.sin(u*21.5) : 0;
  return `<g id="profile">
    <path d="M128 178Q112 216 119 261L118 286Q115 306 92 335Q86 341 95 345L107 350
      L105 370Q103 375 111 378L110 385Q110 390 123 394Q129 428 153 438Q189 444 254 409Q282 384 314 345
      C349 360 394 264 333 277L339 201Q253 99 128 178Z" fill="url(#skin)" stroke="#743849" stroke-width="2.7"/>
    <path d="M128 186Q111 222 122 264L150 216L138 260Q218 230 253 186Q248 286 199 363L263 312L240 392L338 306L343 187Z" fill="#d7837b" opacity=".78"/>
    <path d="M118 290Q119 306 91 341L108 348L107 340L102 337Q117 316 118 290" fill="#fff8cc"/>
    <path d="M111 379L129 375L154 372Q148 379 137 381L112 384" fill="#e88375"/>
    <path d="M108 378Q127 378 153 370L143 376Q120 ${381+lip*2} 108 378Z" fill="#733549"/>
    <path d="M123 ${390+lip}L143 386L133 ${392+lip}Z" fill="#fff8da"/>
    <ellipse cx="197" cy="337" rx="74" ry="34" fill="url(#blush)"/>
    <path d="M163 331l-7 9M176 330l-9 12M190 329l-10 14M202 330l-7 10" stroke="#d5716a" stroke-width="1.4"/>
    <path d="M144 250Q180 230 220 244Q180 228 160 239Z" fill="#57394b"/>
    <path d="M97 340L115 345L105 346" fill="#c9776d"/>
    <path d="M123 395Q124 423 153 437M111 352L106 366M122 258L119 278" stroke="#fffbc4" stroke-width="4" fill="none"/>
    ${eye(u)}
    <circle cx="218" cy="326" r="1.9" fill="#772f43"/>
  </g>`;
}

function fringe(u) {
  const flick = Math.sin(u*2.17+.85);
  return `<g id="bangs">
    <path d="M303 118Q193 139 128 246Q122 188 166 151Q138 160 71 290Q51 231 92 164
      Q100 95 197 52Q369-7 457 136Q495 227 446 333Q434 402 390 432L411 366Q392 392 340 411
      Q370 366 362 310Q340 262 309 292Q279 347 221 377Q283 310 267 219Q240 278 202 295Q239 240 235 197
      Q195 252 131 262Q217 205 228 141Z" fill="url(#hair)" stroke="#162d47" stroke-width="2.6"/>
    <path d="M73 289Q51 218 94 164Q126 103 191 74Q121 139 119 211L151 174Q85 245 73 289" fill="#407f91"/>
    <path d="M165 167Q193 129 251 116L233 144L260 129Q211 211 146 255Q197 205 210 161Z" fill="#408296"/>
    <path d="M257 166Q258 293 213 360Q302 295 302 182L278 232L310 142Z" fill="#173555"/>
    <path d="M225 376C${300+flick*7} 307 280 224 296 171Q304 274 341 314Q300 375 332 418Q281 386 288 334Z" fill="#183653"/>
    <path d="M226 366Q278 322 276 222Q299 305 226 366" fill="#376b80"/>
    <path d="M90 177Q126 87 200 74L172 95Q253 46 325 68Q239 58 184 127L202 96Q170 109 147 137Z" fill="#66a1ab"/>
    <path d="M90 176L116 127L145 118L139 131L160 104L195 90L169 126L149 132L152 125L136 141Z" fill="#ffdf9b"/>
    <path d="M224 106L252 87L267 89L239 108M276 88L299 87L285 96Z" fill="#9ac5bf"/>
    <path d="M120 159L98 182L94 205ZM362 86Q443 121 452 219L425 172L437 215Z" fill="#76acb2"/>
    <g fill="none" stroke-linecap="round">
      <path d="M254 44Q88 56 66 244M220 136Q198 228 99 ${264+flick*11}" stroke="url(#rim)" stroke-width="5"/>
      <path d="M233 146C221 259 115 257 ${62+12*flick} 314M155 60Q70 104 62 222M246 203Q241 302 200 ${316+6*flick}" stroke="#173956" stroke-width="2"/>
      <path d="M341 87C287-24 182 30 172 59Q229-4 318 54M354 73Q335 13 279 7" stroke="#2a4c65" stroke-width="3"/>
      <path d="M321 179Q262 419 246 ${424+flick*16}Q317 373 334 273" fill="#1c3b5b" stroke="#336479" stroke-width="2"/>
    </g>
    <g transform="translate(296 192) rotate(-24)" fill="#ffba7c">
      <rect x="-42" y="-4" width="84" height="8" rx="4"/><rect x="-39" y="9" width="65" height="5" rx="2"/>
      <path d="M12-32L19-7L43 0L19 6L12 31L4 7L-17 0L4-6Z" fill="#fff0b0"/>
      <path d="M12-13L17 0L12 12L7 0Z" fill="#e36e55"/>
    </g>
  </g>`;
}

export function operator(u) {
  const breath = Math.sin(2.58*u);
  const x = 662 + 92*Math.exp(-4.6*u) - 3.2*u;
  return `<g id="lin" opacity="${Math.min(1,5*u)}" transform="translate(${x} ${12+2.6*breath})" stroke-linejoin="round">
    ${hairInWind(u)}${jacket(u)}
    <g transform="rotate(${1.3*breath - 4*Math.exp(-u*2)} 241 414)">
      ${face(u)}${fringe(u)}${headset()}
    </g>
  </g>`;
}
