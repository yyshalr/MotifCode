'use strict';

const {test}=require('node:test');
const assert=require('node:assert/strict');
const {instrumentSnapshotFiles}=require('../runtime/poc/origin-tracer.cjs');
const ledger=require('../origin-ledger.cjs');
const entry='art.js';
const factory=`const sparkle = u => '<circle cx="' + (u * 100) + '" r="8"/>';
function draw(t, windows) {
  return windows.filter(w => w.a <= t && t < w.b)
                .map(w => sparkle(t - w.zero)).join("")
}
const original = [{a:2,b:8,zero:2}];
export function frameSVG(t){return '<svg>'+draw(t,original)+'</svg>'}`;
const guarded=`export function frameSVG(t){
  const caption=t>=3.75 && t<4.25 ? '<text id="sub" x="'+(t-3.75)*100+'">sub</text>' : '';
  return '<svg>'+(0<=t && 4>t?'<rect id="back"/>':'')+caption+'</svg>'
}`;
function trace(src) {
  const files={[entry]:src};
  const draft=instrumentSnapshotFiles(files,'data-trace',entry);
  ledger.anchors(draft.originTable,files);
  return draft;
}
const render=async(src,t)=>(await import('data:text/javascript,'+encodeURIComponent(src))).frameSVG(t);

test('offline placement evidence follows the returned value, not variable names or the current frame',async()=>{
  const src=guarded.replace('const caption',`const discarded=t>=1 && t<3 ? '<g/>' : ''; const caption`);
  const draft=trace(src);
  assert.deepEqual(draft.placements.map(p=>[p.label,p.start,p.end,p.clock.kind]),[
    ['back',0,4,'static'],['sub',3.75,4.25,'affine']
  ]);
  assert.equal(draft.placements[1].clock.origin,3.75);
  assert.equal((await render(draft.files[entry],4)).match(/ data-trace-placement="\d+"/g).length,1);
  assert.equal((await render(draft.files[entry],3.86)).match(/ data-trace-placement="\d+"/g).length,2);
});
test('filter + map tracks the actual literal object when the active subset and order change',async()=>{
  const src=factory.replaceAll('zero','epoch').replace('epoch:2}', 'epoch:2},{a:4.002,b:10,epoch:4}');
  const draft=trace(src);
  assert.deepEqual(draft.placements.map(p=>[p.start,p.end,p.clock.origin,p.clock.rate]),[[2,8,2,1],[4.002,10,4,1]]);
  const indices=draft.placements.map(p=>p.originIndex);
  assert.notEqual(...indices.map(i=>draft.originTable[i].stableKey));
  for(const [t,want] of [[8,[indices[1]]],[2,[indices[0]]],[5,indices],[4,[indices[0]]],[10,[]]]) {
    const actual=await render(draft.files[entry],t);
    assert.deepEqual([...actual.matchAll(/ data-trace-placement="(\d+)"/g)].map(m=>+m[1]),want);
    assert.equal(actual.replace(/ data-trace[\w-]*=(["']).*?\1/g,''),await render(src,t));
  }
});
test('nested clocks, negative rates, freeze and remainder retain the actual local map',()=>{
  for (const rate of [-2,0,2]) {
    const src=factory.replace('t - w.zero','((t - w.zero) * w.rate + w.bias) % 3')
      .replace('zero:2','zero:2,rate:'+rate+',bias:4').replace('draw(t,original)','draw(t*2-1,original)');
    const [p]=trace(src).placements;
    assert.deepEqual([p.start,p.end,p.clock.origin,p.clock.rate,p.clock.offset,p.clock.period,
      p.clock.parentRate,p.clock.parentOffset],[1.5,4.5,2,rate,4,3,2,-1]);
  }
});
test('unproven boundaries do not acquire an exact projection; unsafe consumption remains navigable',()=>{
  for (const src of [factory.replace('t < w.b','t <= w.b'),factory.replace('w.a <= t','Math.sin(t) > w.a'),
    guarded.replace('const caption','if(t>2)return "";const caption'),factory.replace('filter','some')])
    assert.deepEqual(trace(src).placements,[]);
  for (const src of [factory.replace('return windows','const n=windows.length;return windows'),
    factory.replace('const original','export const original'),factory.replace('u * 100','Math.random() * u'),
    factory.replace('map(w =>','map((w,i) =>')]) {
    const [p]=trace(src).placements;
    assert.ok(p?.reason,src);
  }
});

test('long chains of independent siblings are siblings at any source depth',()=>{
  const terms=Array.from({length:100},(_,n)=>`(t>=${Math.floor(n/10)}&&t<${1+Math.floor(n/10)} ? '<circle id="s${n}"/>' : '')`);
  const result=trace(`export function frameSVG(t){return '<svg>' + ${terms.join(' + ')} + '</svg>'}`);
  assert.equal(result.placements.length,100);
  assert.equal(result.placements[0].label,'s0');
  assert.equal(result.placements.at(-1).label,'s99');
});

test('read-only projection boundaries include disjoint and subframe branches without creating placements',()=>{
  const src=`export const duration=10;
  export function frameSVG(t){
    let body='<rect id="paper"/>';
    if (t>=1 && t<2.00025 || t>=6 && t<7) body+='<text id="caption">Line</text>';
    return '<svg>'+body+(t<3 ? '<g id="early"/>' : '<g id="late"/>')+'</svg>';
  }`;
  const {projectionTiming}=require('../placement-source.cjs');
  const plan=projectionTiming({[entry]:src},entry);
  assert.deepEqual(plan,{constantBetween:true,boundaries:[1,2.00025,3,6,7]});
  assert.deepEqual(trace(src).placements,[]);
});

test('unresolved timing only proposes probe times, never a constant lifetime',()=>{
  const {projectionTiming}=require('../placement-source.cjs');
  for (const test of ['Math.sin(t)>0','t>2','t<=4','window.unknown','t*5<8']) {
    const source=`export function frameSVG(t){if (t<1.25) return '<svg/>'; return '<svg>'+(${test}?'<g/>':'')+'</svg>'}`;
    const plan=projectionTiming({[entry]:source},entry);
    assert.equal(plan.constantBetween,false,test);
    assert.ok(plan.boundaries.includes(1.25));
  }
  const html='index.html';
  assert.equal(projectionTiming({[html]:'<svg><circle/></svg>'},html).constantBetween,true);
  assert.equal(projectionTiming({[html]:'<svg><circle/></svg><script>window.__seek=()=>{}</script>'},html).constantBetween,false);
});

test('relative guard hints can refine observed overlaps, never define a lifetime',()=>{
  const {projectionTiming}=require('../placement-source.cjs');
  const src=`export function frameSVG(t){
    const event=resolve(t), blend=.4, edge=event.end-blend;
    if (t<edge) return first(t);
    return first(t)+second(t)
  }`;
  const plan=projectionTiming({[entry]:src},entry);
  assert.equal(plan.constantBetween,false);
  assert.deepEqual(plan.offsets,[-.4]);
});

test('a constant frame return does not certify independent script mutations',()=>{
  const {projectionTiming}=require('../placement-source.cjs');
  for(const effect of ['setInterval(changeDOM, 5);', 'import "./other.js";', 'const setup=installChange();']){
    const src=effect+' export function frameSVG(){return "<svg><rect/></svg>"}';
    assert.equal(projectionTiming({[entry]:src},entry).constantBetween,false,effect);
  }
});
