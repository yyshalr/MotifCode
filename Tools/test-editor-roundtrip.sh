#!/bin/bash
# Run from a macOS checkout with the SourceBridge runtime dependencies installed.
set -euo pipefail
usage() {
    echo 'Usage: Tools/test-editor-roundtrip.sh --regressions [case...] | --ordinary | --original /path/to/original/mv-project | --projection /path/to/original/mv-project | --standard | [--all] /path/to/original/mv-project' >&2
    exit 2
}
standard=false
ordinary=false
independent=false
projection=false
original=''
if [[ ${1:-} == --regressions ]]; then
    :
elif [[ $# == 1 && $1 == --ordinary ]]; then
    standard=true
    ordinary=true
elif [[ $# == 1 && $1 == --standard ]]; then
    standard=true
else
    if [[ $# == 2 && $1 == --projection ]]; then
        projection=true
        shift
    elif [[ $# == 2 && $1 == --original ]]; then
        independent=true
        shift
    elif [[ $# == 2 && $1 == --all ]]; then
        standard=true
        shift
    fi
    [[ $# == 1 && -f "$1/src/shots-full-v2.js" && -f "$1/src/full-v2-stage-early.js" ]] || usage
    original=$(cd "$1" && pwd -P)
fi
cd "$(dirname "$0")/.."
scratch=$(mktemp -d /tmp/motif-roundtrip.XXXXXXXX)
trap 'rm -rf "$scratch"' EXIT
export TMPDIR="$scratch/"
cp -R Sources "$scratch/Sources"
app="$scratch/Sources/MotifCodeApp"
sed -i '' '/^@main$/d' "$app/MotifCodeApp.swift"
swiftc -swift-version 6 -j 6 -parse-as-library -emit-library -emit-module -module-name MotifCore \
    -emit-module-path "$scratch/MotifCore.swiftmodule" "$scratch"/Sources/MotifCore/*.swift \
    -o "$scratch/libMotifCore.dylib"
swiftc -swift-version 6 -j 6 -parse-as-library -I "$scratch" -L "$scratch" -lMotifCore \
    "$app"/*.swift Tests/Runtime/EditorRoundTripProbe.swift Tests/Runtime/StructureRoundTrip.swift Tests/Runtime/HTMLRoundTrip.swift Tests/Runtime/SemanticRegressionProbe.swift Tests/Runtime/WorkspaceRoundTrip.swift Tests/Runtime/ConsumerRoundTrip.swift Tests/Runtime/OriginalRoundTrip.swift Tests/Runtime/ContinuousRoundTrip.swift Tests/Runtime/TimelineViewportProbe.swift Tests/Runtime/LibraryRoundTrip.swift Tests/Runtime/ThreeRoundTrip.swift Tests/Runtime/TideRoundTrip.swift -o "$scratch/probe"
# Keep the app support journal outside any test project, including “library”
# on case-insensitive systems. Never touch the operator’s personal shelf.
mkdir -p "$scratch/account"
export HOME="$scratch/account" CFFIXED_USER_HOME="$scratch/account"
if [[ ${1:-} == --regressions ]]; then
    shift
    "$scratch/probe" regressions "$@"
    exit
fi
if [[ $projection == true ]]; then
    cp -cR "$original" "$scratch/projection"
    "$scratch/probe" original projection inspect
    exit
fi
status=0
if [[ $standard == true ]]; then
    mkdir "$scratch/svg" "$scratch/html" "$scratch/branches" "$scratch/union" "$scratch/switching" "$scratch/shared" "$scratch/imperative"
    cp -cR fixtures/standard-layer-demo "$scratch/fixture"
    cat > "$scratch/svg/art.svg" <<'SVG'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 150 60">
  <rect x="12" y="8" width="30" height="30" fill="#1266bb"/>
  <rect x="56" y="8" width="30" height="30" fill="#1266bb"/>
</svg>
SVG
    cat > "$scratch/html/index.html" <<'HTML'
<!doctype html>
<style>
.pulse { animation: fade 2s linear both; }
@keyframes fade { from { opacity: 0.2; } to { opacity: 0.8; } }
</style>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 150 60">
  <rect x="12" y="8" width="30" height="30"/>
  <circle class="pulse" cx="70" cy="24" r="12"/>
  <path class="swipe" d="M100 10H120V30H100Z"/>
  <rect x="110" y="40" width="12" height="12" opacity="1"/>
  <rect x="88" y="40" width="12" height="12" opacity="1"/>
  <rect x="64" y="40" width="12" height="12" opacity="0.8">
    <animate attributeName="opacity" begin="0s" dur="1s" values="0.1;0.5"/>
    <animate attributeName="opacity" begin="2s" dur="1s" values="0.2;0.6"/>
  </rect>
  <g class="stack"><circle cx="49" cy="46" r="4"/></g>
  <path class="outline" d="M8 53 L14 57" stroke="black">
    <animate attributeName="d" begin="0s" dur="1s" values="M10 53 L16 57;M20 53 L26 57"/>
    <animate attributeName="d" begin="2s" dur="1s" values="M30 53 L36 57;M40 53 L46 57"/>
  </path>
</svg>
<script>
const tile = document.querySelector('rect[x="110"]');
const copy = tile.cloneNode(true);
copy.setAttribute('x', '130');
tile.after(copy);
const single = document.querySelector('rect[x="88"]');
window.__seek = seconds => {
  const el = document.querySelector('rect[x="88"]');
  if (seconds >= 0.5 && el === single) el.replaceWith(el.cloneNode(true));
  if (seconds < 0.5 && el !== single) el.replaceWith(single);
};
</script>
<script>document.querySelector('.swipe').animate([{opacity:0.8},{opacity:0.4}],{duration:4000,fill:'both'});</script>
HTML
    cat > "$scratch/branches/scene.js" <<'JS'
import {tile} from './shapes.js';
export const duration = 4;
export function frameSVG(seconds) {
  const part = seconds < 1.5 ? tile(12, seconds * 2) : tile(56, seconds + 1);
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 150 60">${part}</svg>`;
}
JS
    cat > "$scratch/branches/shapes.js" <<'JS'
export function tile(spot, beat) {
  return `<rect x="${spot}" y="${8 + beat * 4}" width="30" height="30" opacity="${0.7 - beat / 10}"/>`;
}
JS
    mkdir "$scratch/mutable"
    cat > "$scratch/mutable/scene.js" <<'JS'
import {forward} from './shapes.js';
export const duration = 4;
export function frameSVG(seconds) {
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 150 60">${forward(seconds)}${forward(0)}</svg>`;
}
JS
    cat > "$scratch/mutable/shapes.js" <<'JS'
const a = beat => `<rect x="12" y="${8 + beat * 4}" width="30" height="30" opacity="${0.7 - beat / 10}"/>`;
const b = beat => `<rect x="56" y="${8 + beat * 4}" width="30" height="30" opacity="${0.7 - beat / 10}"/>`;
function choose(phase) {
  let part = a(phase * 2);
  if (phase >= 1.5) part = b(phase + 1);
  return part;
}
export function forward(beat) { return choose(beat); }
JS
    cat > "$scratch/union/art.svg" <<'SVG'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 140 75">
  <g transform="translate(20 12)">
    <g transform="scale(2 1.5)">
      <rect x="4" y="6" width="20" height="12" fill="#1266bb"/>
      <rect x="16" y="12" width="20" height="12" fill="#1266bb"/>
    </g>
  </g>
</svg>
SVG
    cat > "$scratch/switching/art.svg" <<'SVG'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 40">
  <path d="M5 5 H25 V25 H5 Z"/>
  <path d="M50 8 H80 V30 Z"/>
</svg>
SVG
    cat > "$scratch/shared/index.html" <<'HTML'
<!doctype html>
<style>
.pulse { animation: fade 2s linear both; }
@keyframes fade { from { opacity: 0.2; } to { opacity: 0.8; } }
</style>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 150 60">
  <rect class="pulse" x="12" y="8" width="30" height="30"/>
  <rect class="pulse" x="56" y="8" width="30" height="30"/>
</svg>
HTML
    cat > "$scratch/imperative/index.html" <<'HTML'
<!doctype html>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 150 60"></svg>
<script>
const ns = 'http://www.w3.org/2000/svg';
const tile = document.createElementNS(ns, 'rect');
tile.setAttribute('x', 12);
tile.setAttribute('y', 8);
tile.setAttribute('width', 30);
tile.setAttribute('height', 30);
document.querySelector('svg').appendChild(tile);
</script>
<script type="module" src="./motion.js"></script>
HTML
    cat > "$scratch/imperative/motion.js" <<'JS'
const circle = document.createElementNS('http://www.w3.org/2000/svg', 'circle');
circle.setAttribute('cx', 80);
circle.setAttribute('cy', 22);
circle.setAttribute('r', 12);
document.querySelector('svg').appendChild(circle);
circle.animate([{opacity:0.8},{opacity:0.4}],{duration:4000,fill:'both'});
JS
    mkdir "$scratch/assets" "$scratch/validation"
    cp "$scratch/svg/art.svg" "$scratch/assets/art.svg"
    python3 - "$scratch" <<'PYTHON'
import pathlib, sys, wave
for name, length in [("first", 1200), ("second", 1800)]:
    with wave.open(str(pathlib.Path(sys.argv[1]) / (name + ".wav")), "wb") as output:
        output.setparams((1, 2, 8000, length, "NONE", ""))
        output.writeframes(bytes(length * 2))
PYTHON
    cat > "$scratch/validation/index.html" <<'HTML'
<!doctype html>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 60">
  <rect width="20" height="20" fill="red" opacity="1"/>
</svg>
<script>
  window.__seek = seconds => {
    document.querySelector('rect').setAttribute('opacity', 0.42);
  };
</script>
HTML
    mkdir "$scratch/placement"
    cat > "$scratch/placement/art.svg" <<'SVG'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="-20 -10 120 80">
  <g transform="translate(35 20) scale(2 1.5)">
    <circle r="2" fill="blue"/>
  </g>
</svg>
SVG
    mkdir "$scratch/source" "$scratch/identical"
    cp "$scratch/svg/art.svg" "$scratch/source/art.svg"
    cat > "$scratch/identical/art.svg" <<'SVG'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><rect width="6" height="5"/><rect width="6" height="5"/></svg>
SVG
    mkdir "$scratch/motion" "$scratch/expression"
    cat > "$scratch/motion/index.html" <<'HTML'
<!doctype html>
<style>.tile { transform:translateX(12px) !important }</style>
<svg viewBox="0 0 100 50"><rect class="tile" width="10" height="10" transform="matrix(1 0 0 1 5 6)"/></svg>
HTML
    cat > "$scratch/expression/disc.js" <<'JS'
export const disc = (cx, level) => `<circle cx="${cx}" cy="30" r="${level * 4}"/>`;
JS
    cat > "$scratch/expression/scene.js" <<'JS'
import {disc} from './disc.js';
export function frameSVG(beat) {
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 90 60"><rect x="${beat * 4}" width="12" height="10"/>${disc(15,beat)}${disc(34,beat+1)}</svg>`;
}
JS
    mkdir "$scratch/phase"
    cat > "$scratch/phase/index.html" <<'HTML'
<!doctype html>
<style>
.swing { animation: wave 2s ease-in 0.25s 3 alternate both }
@keyframes wave { from { opacity: 0.2 } to { opacity: 0.8 } }
</style>
<svg viewBox="0 0 100 50">
  <rect class="swing" width="10" height="10"/>
  <rect class="ease" x="20" width="10" height="10"/>
</svg>
<script>
document.querySelector('.ease').animate([{opacity:0.2}, {opacity:0.8}],
  {duration:2000, delay:250, fill:'both', easing:'ease-in'});
</script>
HTML
    mkdir "$scratch/reorder"
    cat > "$scratch/reorder/scene.js" <<'JS'
const clips = [
    {id:"a", start:0, end:1},
    /* boundary */ {id:"b", start:1, end:3},
];
export {clips as shots};
export function frameSVG(beat) {
  const clip=clips.find(row=>beat<row.end);
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 50 50"><rect id="${clip.id}" x="${beat-clip.start}" y="2" width="10" height="8"/></svg>`;
}
JS
    mkdir "$scratch/structure"
    cat > "$scratch/structure/scene.js" <<'JS'
export const duration = 4;
let count = 0;
const dot = x => `<circle cx="${x}" cy="70" r="${10 + ++count}" fill="#3375bb"/>`;
export function frameSVG(seconds) {
  count = 0;
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 320 180">${dot(45 + seconds * 4)}${dot(160)}</svg>`;
}
JS
    mkdir "$scratch/transport"
    cat > "$scratch/transport/scene.js" <<'JS'
export const shots=[{id:'first',start:0,end:1},{id:'second',start:1,end:4}];
export async function frameSVG(seconds) {
  if (seconds===0.25 || seconds===1.25) await new Promise(done=>setTimeout(done,100));
  if (seconds===3.75) throw Error('refused frame');
  const shape = seconds<1 ? '<rect id="tile" x="4" y="0" width="12" height="12"/>' :
    '<rect id="tile" x="34" y="0" width="12" height="12"/>';
  return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 32">'+shape+'</svg>';
}
JS
    mkdir "$scratch/morph"
    cat > "$scratch/morph/art.svg" <<'SVG'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 60">
  <path d="M4 20 L24 30" stroke="blue"><animate attributeName="d" dur="1s" fill="freeze"
    values="M10 20 L30 30;M34 20 L54 30"/></path>
  <rect x="60" y="5" width="30" height="30" fill="red"/>
</svg>
SVG
    mkdir "$scratch/document"
    cat > "$scratch/document/index.html" <<'HTML'
<!doctype html>
<style>
body { margin:0 }
section { position:absolute; left:12.5%; top:10%; width:240px; height:130px; transform-origin:0 0; transform:scale(1.5) }
aside { position:absolute; left:0; top:0; width:25vw; height:8px; transform:translateX(25%) }
section > div { width:60px; height:40px; position:absolute; top:20px; left:10px; opacity:0.6; background-color:#003355 }
.badge { position:absolute; top:88px; left:95px; background-color:green; animation: fade 2s linear both }
@keyframes fade { from { opacity:0.2 } to { opacity:0.8 } }
</style>
<body>
<script>const scale = 1.5;</script>
<section><div></div><span class="badge">HTML</span></section>
<aside></aside>
</body>
HTML
    for sample in svg html document motion expression phase structure reorder morph transport branches mutable fixture union switching shared imperative assets validation placement source identical; do
        if [[ $ordinary == true && ( $sample == reorder || $sample == transport ) ]]; then continue; fi
        if ! "$scratch/probe" "$sample" edit; then
            echo "FAILED sample $sample edit" >&2
            status=1
        elif [[ $sample != transport && $sample != switching && $sample != shared && $sample != validation ]] && ! "$scratch/probe" "$sample" reopen; then
            echo "FAILED sample $sample reopen" >&2
            status=1
        fi
    done
fi
if [[ -z $original ]]; then exit "$status"; fi
if [[ $independent == true ]]; then
    cp -cR "$original" "$scratch/baseline"
    for sample in iris actor vectors retime; do
        cp -cR "$original" "$scratch/$sample"
        "$scratch/probe" original "$sample" edit
        "$scratch/probe" original "$sample" reopen
        mv "$scratch/$sample/.motif" "$scratch/$sample-metadata"
    done
    cd "$scratch"
    node --input-type=module <<'JS'
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {frameSVG} from './actor/src/shots-full-v2.js';
import {frameSVG as vectors} from './vectors/src/shots-full-v2.js';
import {frameSVG as iris} from './iris/src/shots-full-v2.js';
import {frameSVG as retimed} from './retime/src/shots-full-v2.js';
import {frameSVG as original,duration,cuts} from './baseline/src/shots-full-v2.js';
const {start}=JSON.parse(readFileSync('retime.json','utf8'));
// Compare exact SVG bytes, including camera, siblings and scene changes.
// Separate only the balanced group of the one character deliberately moved.
function parts(svg) {
    const marker='<g data-character="folio-cursor"', at=svg.indexOf(marker);
    if (at<0) return [svg,null];
    assert.equal(svg.indexOf(marker,at+marker.length),-1,'actor rendered twice');
    let depth=0;
    for (const m of svg.slice(at).matchAll(/<g(?=\s|>)|<\/g>/g)) {
        depth+=m[0]==='</g>'?-1:1;
        if (!depth) {
            const end=at+m.index+m[0].length;
            return [svg.slice(0,at)+svg.slice(end),svg.slice(at,end)];
        }
    }
    throw Error('Missing closing actor group');
}
const end=start+1.66;
const times=[0,.001,1.66,start-1e-6,start,start+1e-6,end-1e-6,end,94.796053,235,
    ...Array.from({length:Math.ceil(duration*60)},(_,i)=>i/60),...cuts.map(c=>c.start)];
for (const t of times) {
    const [peers,actor]=parts(retimed(t));
    assert.ok(peers===parts(original(t))[0],'changed unselected artwork at '+t);
    const present=t>=start && t<end;
    assert.equal(actor!==null,present,'actor visibility at '+t);
    if (present) assert.ok(actor===parts(original(t-start))[1],'changed actor phase at '+t);
}
console.log('PASS isolated actor and exact peers at 60 fps, all cuts and boundaries',times.length);
const {localShape}=JSON.parse(readFileSync('actor.json','utf8'));
for (const [time,opacity] of [[2.5,.54],[2,.24],[2.25,.39],[2.947521,.54],[3.8,.54],[2.5,.54]]) {
    assert.equal(frameSVG(time).includes('id="'+localShape+'"'),time<2.947521);
    const tags=frameSVG(time).match(/<g\b[^>]*data-character="folio-peek"[^>]*>/g);
    assert.equal(tags?.length,1);
    assert.ok(Math.abs(Number(tags[0].match(/\bopacity="([^"]+)"/)?.[1])-opacity)<1e-6);
}
for (const t of [94.796053,94.595053,94.996053,94.796053]) {
    const art=iris(t);
    assert.equal(art.includes('id="m47-disc"'),t===94.796053);
    assert.equal(art.includes('data-character="v12-encore"'),t<94.996053);
    const skater=art.match(/<g\b[^>]*data-character="turntable-skater"[^>]*>/g)??[];
    assert.equal(skater.length,t>94.596053?1:0);
    if (skater.length) assert.ok(Math.abs(Number(skater[0].match(/\bopacity="([^"]+)"/)?.[1]??1)-(t<94.996053 ? .73 : 1))<1e-6);
}
const geometry=vectors(2.5);
const records=JSON.parse(readFileSync('vectors.json','utf8'));
assert.equal(records.length,4);
for (const {geometry:d} of records) assert.ok(geometry.includes('d="'+d+'"'),d);
console.log('PASS independent ESM playback of four saved projects without .motif/');
JS
    exit
fi
cp -cR "$original" "$scratch/project"
"$scratch/probe" project edit
"$scratch/probe" project reopen
mv "$scratch/project/.motif" "$scratch/saved-metadata"
# Evaluate the authored module after detaching all editor metadata, without a bridge or WebKit harness.
cd "$scratch"
node --input-type=module <<'JS'
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {frameSVG} from './project/src/shots-full-v2.js';
const {shapeID} = JSON.parse(readFileSync('reference.json', 'utf8'));
for (const [time, opacity] of [[2, .3], [2.5, .8], [2.6, .9]]) {
    const svg = frameSVG(time);
    const actor = svg.match(/<g\b[^>]*data-character="folio-peek"[^>]*>/g);
    assert.equal(actor?.length, 1);
    const actual = Number(actor[0].match(/\bopacity="([^"]+)"/)?.[1]);
    assert.ok(Math.abs(actual - opacity) < 1e-6, 'Standalone opacity at ' + time + 's was ' + actual);
    assert.ok(svg.includes('id="' + shapeID + '"'));
}
assert.ok(!frameSVG(1).includes('data-character="folio-peek"'));
assert.ok(!frameSVG(3.8).includes('id="' + shapeID + '"'));
console.log('PASS independent ESM playback without Motif Code or .motif/');
JS
exit "$status"
