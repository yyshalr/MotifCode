'use strict';

const {test}=require('node:test');
const assert=require('node:assert/strict');
const {instrumentSnapshotFiles}=require('../runtime/poc/origin-tracer.cjs');
const planner=require('../operation-planner.cjs');
const {bindFrame}=require('../frame-evidence.cjs');
const ledger=require('../origin-ledger.cjs');
const {applyRanges}=require('../source-translator.cjs');
const entry='test.js';
const original=`const sparkle = u => '<circle cx="' + (u * 100) + '" r="8"/>';
function draw(t, windows) {
  return windows.filter(w => w.a <= t && t < w.b)
                .map(w => sparkle(t - w.zero)).join("")
}
const original = [{a:2,b:8,zero:2}]; // keep
export const duration = 15;
export function frameSVG(t){return '<svg>'+draw(t,original)+'<path id="other" d="M'+t+' 0h1"/></svg>'}`;
const load=async src=>(await import('data:text/javascript,'+encodeURIComponent(src))).frameSVG;
function bind(src,previous,edits,nodes=[],scenes) {
  const files={[entry]:src};
  const trace=instrumentSnapshotFiles(files,'data-trace',entry,undefined,scenes);
  ledger.anchors(trace.originTable,files);
  if (previous) ledger.rebase(previous.originTable,trace.originTable,previous.project.workspace.files,new Map([[entry,edits]]));
  const session={originTable:trace.originTable,trace,project:{entry,workspace:{revision:1,files}},
    transactions:{revision:1,version:{epoch:1},assets:new Map()}};
  bindFrame(session,{revision:1,nodes,timeTarget:{kind:'instance'},time:0,duration:15});
  const ids=trace.placements.map(p=>trace.originTable[p.originIndex].stableKey);
  const plan=(action,params={},selected=[0])=>{
    // These source-only probes deliberately edit off-screen. Active
    // consumers, including simultaneous ones, are bound by the WK tests.
    if (!nodes.length && selected.some(i=>trace.placements[i]?.start===0))
      bindFrame(session,{revision:1,nodes,timeTarget:{kind:'instance'},time:15,duration:15});
    return planner.inspect(session,'timeline.edit',
      {action,placementIds:selected.map(i=>ids[i]),...params}).plan;
  };
  const apply=(...args)=>{
    const p=plan(...args);
    assert.ok(p.ok,p.reason);
    const next=bind(applyRanges(src,p.edits,entry),session,p.edits,[],scenes);
    require('../placement-edits.cjs').verifyTiming(next.session.trace,session.frame,p.response.timing);
    return next;
  };
  return {src,session,ids,plan,apply};
}

test('V4 changes just the requested numeric spans and preserves phase through a split, then moves the right side',async()=>{
  const base=bind(original);
  const moved=base.apply('move',{delta:1});
  assert.equal(moved.src,original.replace('a:2,b:8,zero:2','a:3,b:9,zero:3'));
  assert.deepEqual(moved.ids,base.ids);
  const trimmed=base.apply('trimStart',{at:4});
  assert.equal(trimmed.src,original.replace('a:2','a:4'));
  const split=base.apply('split',{at:5});
  assert.equal(split.ids[0],base.ids[0]);
  assert.notEqual(split.ids[0],split.ids[1]);
  const right=split.apply('move',{delta:0.5},[1]);
  assert.deepEqual(right.ids,split.ids);
  const [render,shift,crop,cut,shiftRight]=await Promise.all([base,moved,trimmed,split,right].map(p=>load(p.src)));
  const circle=svg=>/<circle [^>]+>/.exec(svg)?.[0]??'';
  for(let i=0;i<=240;i++) {
    const t=i/24;
    assert.equal(circle(shift(t)),circle(render(t-1)));
    assert.equal(circle(crop(t)),t<4?'':circle(render(t)));
    assert.equal(cut(t),render(t));
    assert.equal(circle(shiftRight(t)),t<5?circle(render(t)):t<5.5?'':circle(render(t-0.5)));
  }
  assert.equal(circle(cut(5)),'<circle cx="300" r="8"/>');
});
test('trim and split compensate an origin shared with the in point without changing a sibling record',async()=>{
  const src=original.replace('w.zero','w.a').replace('zero:2}','zero:2},{a:9,b:12,zero:9}');
  const trimmed=bind(src).apply('trimStart',{at:2.1255});
  const split=trimmed.apply('split',{at:4.50025});
  const after=split.apply('trimEnd',{at:7.8},[1]);
  const f=await load(src), g=await load(after.src);
  for (const t of [2.1255,3,4.500249,4.50025,6,7.79,9,10.2,12]) assert.equal(f(t),g(t));
  assert.doesNotMatch(g(7.8),/<circle/);
  assert.match(after.src,/a:9,b:12,zero:9/);
  assert.doesNotMatch(after.src,/motif/i);
});
test('ordinary conditional windows support movement of global and local expressions and preserve ID',async()=>{
  const src=`export function frameSVG(t){return '<svg>' +
    (3.5<=t && t<8?'<rect id="B"/>':'')+
    (1<=t && t<7?'<circle cx="'+t*8+'"/>':'')+
    (3.75<=t && t<4.25?'<text x="'+(t-3.75)*10+'">Hi</text>':'')+'</svg>'}`;
  const base=bind(src), moved=base.apply('move',{delta:0.125},[0,1,2]);
  assert.deepEqual(moved.ids,base.ids);
  const f=await load(src),g=await load(moved.src);
  for (const t of [0,1,1.125,3.5,3.625,3.875,4,4.375,7,7.125,8.125]) assert.equal(g(t),f(t-0.125));
  const split=moved.apply('split',{at:4.01},[2]);
  assert.equal((await load(split.src))(4.01),g(4.01));
});
test('changing a window rejects external consumers, hidden side effects, implicit local scope and stale IDs',()=>{
  for (const src of [original.replace('return windows','const len=windows.length;return windows'),
    original.replace('const original','export const original'),original.replace('u * 100','Math.random() * u'),
    original.replace('map(w =>','map((w,i) =>'),original.replace('u * 100','++globalThis.count * u'),
    original.replace('u * 100','u + 1').replace('sparkle(t - w.zero)','sparkle(t - w.zero + w.b)')]) {
    const draft=bind(src);
    assert.equal(draft.plan('split',{at:4}).ok,false,src);
  }
  const base=bind(original);
  assert.equal(base.plan('move',{delta:-3}).ok,false);
  assert.equal(base.plan('move',{delta:1,placementIds:['x']}).ok,false);
  assert.equal(base.plan('move',{delta:1},[0,0]).ok,false);
  assert.equal(base.plan('split',{at:8}).ok,false);
  base.session.frame.scope={kind:'unbound',reason:'missing'};
  assert.equal(base.plan('move',{delta:1}).ok,false);
});

test('positive, negative, stopped, nested and repeated source clocks stay separate from windows',async()=>{
  for (const rate of [0,-1,2]) {
    const src=original.replace('t - w.zero','((t - w.zero) * w.rate + w.bias) % 3')
      .replace('zero:2','zero:2,rate:'+rate+',bias:4').replace('draw(t,original)','draw(t*2-1,original)');
    const base=bind(src);
    const moved=base.apply('move',{delta:0.25}), split=moved.apply('split',{at:2.5});
    const shifted=base.apply('slip',{delta:0.5});
    const stretched=base.apply('stretch',{at:7.5});
    const reversed=base.apply('rate',{rate:-2});
    const [f,a,b,c,d]=await Promise.all([base,split,shifted,stretched,reversed].map(p=>load(p.src)));
    const x=svg=>+svg.match(/cx="([^"]+)"/)?.[1];
    for(const t of [1.5,1.75,2,2.25,2.5,3,3.75,4.25]) {
      assert.equal(x(a(t+0.25)),x(f(t)));
      assert.equal(x(b(t)),((t*2-3)*rate+4.5)%3*100);
      assert.equal(x(c((t-1.5)*2+1.5)),x(f(t)));
      assert.equal(x(d(t)),((t*2-3)*-2+4)%3*100);
    }
  }
});
test('link and ripple use explicit membership, handle multiple gaps once and reject any locked or crossing member',()=>{
  const src=original.replace('{a:2,b:8,zero:2}',
    '{a:0,b:14,zero:0},{a:2,b:4,zero:2},{a:6,b:8,zero:6},{a:10,b:11,zero:9},{a:5,b:7,zero:5}');
  const base=bind(src),id=base.ids;
  const linked={delta:1,linkedIds:[id[2]]};
  assert.equal(base.plan('move',{...linked,lockedPlacementIds:[id[2]]},[1]).ok,false);
  const moved=base.apply('move',linked,[1]);
  assert.equal(moved.src,src.replace('a:2,b:4,zero:2','a:3,b:5,zero:3').replace('a:6,b:8,zero:6','a:7,b:9,zero:7'));
  const gaps=[{start:8,end:10},{start:4,end:6}];
  assert.equal(base.plan('ripple',{gaps},[2,3,4]).ok,false);
  assert.equal(base.plan('ripple',{gaps,lockedPlacementIds:[id[3]]},[2,3]).ok,false);
  assert.equal(base.apply('ripple',{gaps},[2,3]).src,src.replace('a:6,b:8,zero:6','a:4,b:6,zero:4')
    .replace('a:10,b:11,zero:9','a:6,b:7,zero:5'));
});

test('nested invocations retain their own parent clock, explicit 24 fps stepping and independent records',async()=>{
  const src=original.replace('export const duration','const second=[{a:1,b:5,zero:1}];export const duration')
    .replace('draw(t,original)', 'draw(Math.floor(t * 24) / 24,original)+draw(t*2,second)');
  const base=bind(src);
  assert.equal(base.ids.length,2);
  assert.notEqual(...base.ids);
  assert.equal(base.session.frame.intervals[0].clock.parentFPS,24);
  assert.equal(base.session.frame.intervals[1].clock.parentRate,2);
  assert.equal(base.plan('move',{delta:1/30}).ok,false);
  const moved=base.apply('move',{delta:1/24});
  assert.match(moved.src,/const second=\[\{a:1,b:5,zero:1\}\]/);
  const a=await load(src),b=await load(moved.src);
  const x=svg=>[...svg.matchAll(/cx="([^"]+)"/g)].map(m=>+m[1]);
  for (let i=0;i<255;i++) {
    const t=i/30;
    const first= Math.floor(t*24)/24;
    const after=x(b(t));
    const expected=[];
    if (first>=2+1/24 && first<8+1/24) expected.push((first-(2+1/24))*100);
    if (t>=.5 && t<2.5) expected.push((t*2-1)*100);
    assert.deepEqual(after,expected);
    if (i<60) assert.equal(a(t),b(t));
  }
  const adjusted=base.apply('move',{delta:1},[1]);
  assert.match(adjusted.src,/const second=\[\{a:3,b:7,zero:3\}\]/);
  assert.match(adjusted.src,/a:2,b:8,zero:2/);
});

test('a nullish fallback still reads the origin unless the same record supplies a non-null field',()=>{
  for (const [fields,expr,ok] of [['r:null','w.r ?? w.zero',false],['r:7','w.r ?? w.zero',true],
    ['r:0','w.r ?? w.zero',true],['r:7','other.r ?? w.zero',false]]) {
    const text='const other={r:null};\n'+original.replace('zero:2','zero:2,'+fields)
      .replace('sparkle(t - w.zero)',`sparkle(t - w.zero, ${expr})`);
    assert.equal(bind(text).plan('slip',{delta:-8}).ok,ok,expr+' '+fields);
  }
});

test('stretch can create a missing speed at either edge and preserves the opposite source phase',async()=>{
  const source=`const draw=s=>'<rect id="star" x="'+s+'"/>';
  export const duration = 15;
  export function frameSVG(time){return '<svg>'+(time>=2 && time<6 ? draw(time-2) : '')+'</svg>'}`;
  const base=bind(source);
  const head=base.apply('stretch',{at:10});
  const tail=base.apply('stretchStart',{at:1});
  const [f,g,h]=await Promise.all([source,head.src,tail.src].map(load));
  for (const t of [0,.25,1,2,3.5,3.75]) {
    assert.equal(g(2+2*t),f(2+t));
    assert.equal(h(1+1.25*t),f(2+t));
  }
  assert.equal(g(10),'<svg></svg>');
  assert.equal(h(6),'<svg></svg>');
  const restored=head.apply('stretch',{delta:-4});
  const again=restored.apply('stretch',{delta:4});
  assert.equal(again.src,head.src);
  assert.equal(again.ids[0],base.ids[0]);
  assert.equal(head.plan('stretch',{at:3,delta:1}).ok,false);
});

test('speed creation in shared row clocks changes only the selected record',async()=>{
  const source=original.replace('zero:2}', 'zero:2},{a:3,b:10,zero:3}');
  const base=bind(source);
  const one=base.apply('stretch',{at:14});
  const f=await load(one.src);
  assert.equal(f(6),'<svg><circle cx="200" r="8"/><circle cx="300" r="8"/><path id="other" d="M6 0h1"/></svg>');
  const both=one.apply('stretch',{at:6.5},[1]);
  assert.equal((await load(both.src))(6),'<svg><circle cx="200" r="8"/><circle cx="600" r="8"/><path id="other" d="M6 0h1"/></svg>');
  const again=both.apply('stretch',{at:8});
  assert.equal((await load(again.src))(6),'<svg><circle cx="400" r="8"/><circle cx="600" r="8"/><path id="other" d="M6 0h1"/></svg>');
});

test('an expression with multiple clock reads moves together without resampling, including a subframe pulse',async()=>{
  const source=`export function frameSVG(t){return '<svg>'+
    (t>=2 && t<6 ? '<circle cx="'+(300+Math.sin(t*3)*20)+'" cy="'+(t>=3&&t<3.0001?0.1:0)+'"/>' : '')+
    '<text>'+t+'</text></svg>'}`;
  const a=bind(source);
  const b=a.apply('move',{delta:2});
  const c=b.apply('stretch',{at:12});
  const [f,g,h]=await Promise.all([source,b.src,c.src].map(load));
  for (const t of [2,2.999,3,3.00005,3.0002,4.25,5.5]) {
    const marker=x=>x.split('<text>')[0];
    // Compare using the source time actually representable after translation.
    const shifted=t+2;
    assert.equal(marker(g(shifted)),marker(f(shifted-2)));
    assert.equal(marker(h(2*t)),marker(f(t)));
    assert.ok(h(2*t).endsWith('<text>'+2*t+'</text></svg>'));
  }
  const d=c.apply('split',{at:7}).apply('move',{delta:1},[1]);
  assert.equal((await load(d.src))(8).split('<text>')[0],f(3.5).split('<text>')[0]);
});

test('a free time alias must not be treated as static when moving a guard',async()=>{
  const source=`export function frameSVG(t) {
    const x=t*3;
    return '<svg>'+(t>=2&&t<6 ? '<circle cx="'+x+'"/>' : '')+'<rect x="'+x+'"/></svg>'
  }`;
  const base=bind(source);
  const plan=base.plan('move',{delta:1});
  if (plan.ok) {
    const moved=await load(base.apply('move',{delta:1}).src);
    assert.equal(moved(4),'<svg><circle cx="9"/><rect x="12"/></svg>');
  } else assert.ok(plan.reason);
});

test('a consumed factory with no author window gains one standard JS gate and a reusable clock',async()=>{
  const source=`export const duration=15;
  const draw=(id,s)=>'<circle id="'+id+'" cx="'+(10+s*3)+'"/>';
  export function frameSVG(seconds){return '<svg>'+draw('a',seconds)+draw('b',seconds)+'</svg>'}`;
  const base=bind(source);
  assert.equal(base.ids.length,2);
  // A full-span consumer may move into the work, with its tail retained
  // beyond the display edge. Never stretch or silently truncate that tail.
  const moved=base.apply('move',{delta:2});
  assert.deepEqual(moved.ids,base.ids);
  const cropped=moved.apply('trimEnd',{at:8}).apply('trimStart',{at:3});
  const parts=cropped.apply('split',{at:5});
  const right=parts.apply('move',{delta:1},[1]);
  assert.deepEqual(right.ids,[base.ids[0],parts.ids[1],base.ids[1]]);
  const f=await load(right.src);
  for (const [t,x] of [[1,null],[3,13],[4,16],[5,null],[6,19],[8,25],[9,null]]) {
    assert.equal(f(t),'<svg>'+(x==null?'':'<circle id="a" cx="'+x+'"/>')+'<circle id="b" cx="'+(10+t*3)+'"/></svg>');
  }
  assert.doesNotMatch(right.src,/motif|data-trace/);
  assert.equal((right.src.match(/draw\('a'/g)??[]).length,2);
  assert.equal((right.src.match(/draw\('b'/g)??[]).length,1);
  const again=right.apply('move',{delta:-1},[1]).apply('move',{delta:1},[1]);
  assert.equal(again.src,right.src);
});

test('unwindowed inline SVG can be trimmed, restored, split, stretched and traced after the first edit',async()=>{
  const source='export const duration=15; export function frameSVG(time){return `<svg>'+
    '<circle id="bird" cx="${time}" cy="${Math.sin(time)}"/><rect id="sky" x="${time*5}"/></svg>`}';
  const base=bind(source);
  assert.equal(base.ids.length,2);
  const trace=await load(base.session.trace.files[entry]);
  assert.deepEqual([...trace(1).matchAll(/data-trace-placement="(\d+)"/g)].map(m=>+m[1]),[0,1]);
  const short=base.apply('trimStart',{at:3});
  const back=short.apply('trimStart',{at:0});
  const f=await load(source),g=await load(back.src);
  for (const time of [0,1,3,4,6,14.5]) assert.equal(f(time),g(time));
  const pieces=back.apply('split',{at:4});
  const stretched=pieces.apply('stretch',{at:2});
  const h=await load(stretched.src);
  assert.equal(h(1),'<svg><circle id="bird" cx="2" cy="'+Math.sin(2)+'"/><rect id="sky" x="5"/></svg>');
  assert.equal(h(2),'<svg><rect id="sky" x="10"/></svg>');
  assert.equal(h(4),f(4));
  const isolated=await load(stretched.session.trace.files[entry]);
  for (const [t,first] of [[1,0],[4,1]]) {
    assert.deepEqual([...isolated(t).matchAll(/data-trace-placement="(\d+)"/g)].map(m=>+m[1]),[first,2]);
  }
});

test('unwindowed expression edits require a real markup consumption and cannot skip observable side effects',()=>{
  for (const expr of [
    'globalThis.seen++', 'Math.random()', 'Date.now()', 'performance.now()', 'unknown(t)'
  ]) {
    const source=`export const duration=15; const make=t=>{const x=${expr};return '<circle cx="'+x+'"/>'};
    export function frameSVG(t){return '<svg>'+make(t)+'</svg>'}`;
    const base=bind(source);
    assert.equal(base.plan('trimEnd',{at:8}).ok,false);
  }
  const source=`export const duration=15;
    const render=t=>'<circle cx="'+t+'"/>';
    export function frameSVG(t){const saved=render(t);return '<svg>'+saved+saved+'</svg>'}`;
  assert.equal(bind(source).plan('move',{delta:1}).ok,false);
});

function generated(iteration='Array.from({length:3}, (_,i) => draw(i,t))') {
  return `const draw=(k,seconds)=>${JSON.stringify('<circle id="g')} + k + '" cx="' + (seconds*2+k) + '"/>';
export const duration=15;
export function frameSVG(t) { return '<svg>'+${iteration}.join('')+'</svg>'; }`;
}

test('an indexed generator gets a gate only on the requested instance, including after a split',async()=>{
  for (const src of [generated(),generated('[0,1,2].map((n,i) => draw(n,t))'),
    generated('Array.from({length:3}, (_,i) => `<circle id="g${i}" cx="${t*2+i}"/>`)')]) {
    const original=bind(src);
    assert.equal(new Set(original.ids).size,3);
    const move=original.apply('move',{delta:2},[1]);
    assert.deepEqual(move.ids,original.ids);
    assert.equal((move.src.match(/===/g)||[]).length,1);
    const crop=move.apply('trimEnd',{at:10},[1]);
    const split=crop.apply('split',{at:6},[1]);
    assert.deepEqual(split.ids.filter((_,i)=>i!==2),original.ids);
    const shifted=split.apply('move',{delta:1},[2]);
    const [a,b,c]=await Promise.all([src,move.src,shifted.src].map(load));
    const circle=(text,i)=>text.match(new RegExp('<circle id="g'+i+'"[^>]*>'))?.[0]??'';
    for (const t of [0,1,2,3,5,6,7,8,10,11,14,15]) {
      for (const k of [0,2]) {
        assert.equal(circle(b(t),k),circle(a(t),k));
        assert.equal(circle(c(t),k),circle(a(t),k));
      }
      assert.equal(circle(b(t),1),t>=2?circle(a(t-2),1):'');
      assert.equal(circle(c(t),1),t>=2 && t<6?circle(a(t-2),1):t>=7 && t<11?circle(a(t-3),1):'');
    }
    const traced=await load(shifted.session.trace.files[entry]);
    for (const [time,slots] of [[0,[0,3]],[3,[0,1,3]],[7,[0,2,3]]])
      assert.deepEqual([...(await traced(time)).matchAll(/data-trace-placement="(\d+)"/g)].map(m=>+m[1]),slots);
  }
});

test('two simultaneous promotions and later edits keep callback and individual member identities bounded',async()=>{
  const base=bind(generated());
  const both=base.apply('move',{delta:1},[2,0]);
  assert.deepEqual(both.ids,base.ids);
  const all=both.apply('move',{delta:2},[1]);
  const changed=all.apply('trimEnd',{at:12},[2]);
  assert.equal((changed.src.match(/===/g)||[]).length,3);
  assert.deepEqual(changed.ids,base.ids);
  const f=await load(changed.src);
  assert.equal(f(1),'<svg><circle id="g0" cx="0"/><circle id="g2" cx="2"/></svg>');
  assert.equal(f(3),'<svg><circle id="g0" cx="4"/><circle id="g1" cx="3"/><circle id="g2" cx="6"/></svg>');
  assert.doesNotMatch(f(12),/g2/);
});

test('unproven length, ordinal, shared mutation and random factory never authorize per-index retiming',()=>{
  for (const src of [
    generated().replace('length:3','length: t>2?3:1'),generated().replace('seconds*2','Math.random()'),
    generated().replace('seconds*2','globalThis.sequence++'),generated().replace('(_,i) => draw(i,t)','(_,i) => { ++globalThis.sequence;return draw(i,t) }'),
    generated('[0,1,2].filter(n=>n<t).map((n,i)=>draw(n,t))')
  ]) assert.equal(bind(src).ids.length,0);
});

test('adjacent inline SVG siblings can acquire independent windows in a single multi-selection',async()=>{
  const src='export const duration=15; export function frameSVG(t){return `<svg><rect x="${t}"/><circle cx="${t}"/></svg>`}';
  const pair=bind(src);
  const moved=pair.apply('move',{delta:1},[1,0]);
  assert.deepEqual(moved.ids,pair.ids);
  assert.equal((await load(moved.src))(2),(await load(src))(1));
});

test('compact subtraction is always valid when moving an existing clock origin through zero',async()=>{
  const src=generated().replace("Array.from({length:3}, (_,i) => draw(i,t)).join('')","(t>=2&&t<8?draw(0,t-1):'')");
  const moved=bind(src).apply('move',{delta:-2});
  assert.equal((await load(moved.src))(0),(await load(src))(2));
});

const sections=[{id:'first',start:0,end:5},{id:'next',start:5,end:15}];
const cuts=sections.map(s=>({section:s.id,mode:'plain',start:s.start,end:s.end}));
const sceneTable=JSON.stringify({sections,cuts,excluded:[]});
const composed=`
export const duration = 15;
export const sections = ${JSON.stringify(sections)};
export const cuts = ${JSON.stringify(cuts)};
const ease = x => x*x;
const drawing=(c,id,pose)=>'<circle id="'+id+'" cx="'+pose.x+'" cy="'+c.t+'"/>';
function intro(clock) {
  const u=clock.local;
  let out='<path id="grid"/>';
  if (u<2) {
    const move=ease(u), flash=u*2;
    out+='<line x1="'+flash+'"/>'+drawing(clock,"guide",{x:move+1});
  }
  out+='<rect x="'+u+'"/>';
  return out;
}
function chapter(c){ return '<text>'+c.local+'</text>' }
const pages={first:intro,next:chapter};
const group=(x,svg)=>'<g transform="translate('+x+')">'+svg+'</g>';
function page(c) {
  const render=pages[c.section];
  const x=c.local*2;
  return group(x,render(c))+'<path id="top"/>';
}
function assemble(t,section) {
  const cut=cuts.find(row=>row.section===section.id && t<row.end)??cuts.at(-1);
  return page({t,section:section.id,local:t-section.start,mode:cut.mode})
}
export function frameSVG(t) {
  const s=sections.find(k=>t<k.end)??sections.at(-1);
  const art=assemble(t,s);
  return '<svg>'+art+'</svg>'
}`;

test('an isolated actor can cross a dispatched scene while both cameras, original order and all peers remain global',async()=>{
  assert.deepEqual(bind(composed).ids,[]);
  const original=bind(composed,undefined,undefined,[],sceneTable);
  assert.equal(original.ids.length,1);
  const shifted=original.apply('move',{delta:6});
  const movedBack=shifted.apply('move',{delta:-6});
  const shortened=shifted.apply('trimStart',{at:6.5});
  const stretched=shortened.apply('stretch',{at:9.5});
  const split=stretched.apply('split',{at:8});
  const last=split.apply('move',{delta:2},[1]);
  const [a,b,c,d]=await Promise.all([original,shifted,movedBack,last].map(v=>load(v.src)));
  const actor=/<circle[^>]+>/;
  for (const t of [0,.125,1,1.9999,2,4.99,5,6,6.5,7,7.75,8,9,10,10.5,11.75,14]) {
    assert.equal(c(t),a(t));
    assert.equal(b(t).replace(actor,''),a(t).replace(actor,''));
    assert.equal(d(t).replace(actor,''),a(t).replace(actor,''));
    assert.equal(b(t).match(actor)?.[0],t>=6 && t<8?a(t-6).match(actor)[0]:undefined);
    const phase=t>=6.5 && t<8 ? .5+(t-6.5)*.5 : t>=10 && t<11.5 ? 1.25+(t-10)*.5 : undefined;
    assert.equal(d(t).match(actor)?.[0],phase==null?undefined:a(phase).match(actor)[0]);
  }
  assert.equal((last.src.match(/drawing\(clock,/g)??[]).length,1);
  assert.doesNotMatch(last.src,/motif/i);
});

test('a changed dispatch, hidden side effect, leaked local or ambiguous output cannot produce a portable scene actor',()=>{
  for (const source of [
    composed.replace('x => x*x','x => ++globalThis.side * x'),
    composed.replace('pose.x','Math.random() * pose.x'),
    composed.replace('x:move+1','x:out.length+1'),
    composed.replace('return out;','return out+out;'),
    composed.replace('render(c))','render(c)+render(c))'),
    composed.replace('next:chapter','next:intro')
  ]) assert.equal(bind(source,undefined,undefined,[],sceneTable).ids.length,0);
});

test('portable scene dependencies cannot take an impure callback or a table mutated by another emitter',()=>{
  const cases=[
    composed.replace('pose.x','[pose.x].map(Math.random)[0]'),
    composed.replace('const ease', 'const state={x:0}; const ease')
      .replace('pose.x','pose.x+state.x').replace('out+=\'<rect','state.x++; out+=\'<rect'),
    composed.replace('const ease','const state=[1]; const ease')
      .replace('pose.x','pose.x+state[0]').replace('out+=\'<rect','state.shift(); out+=\'<rect'),
    composed.replace('const ease','const state={list:[1]}; const ease')
      .replace('pose.x','pose.x+state.list[0]').replace('out+=\'<rect','state.list.reverse(); out+=\'<rect'),
    composed.replace('const ease','const state=[1], alias=state; const ease')
      .replace('pose.x','pose.x+state[0]').replace('out+=\'<rect','alias.shift(); out+=\'<rect')
  ];
  for (const source of cases)
    assert.equal(bind(source,undefined,undefined,[],sceneTable).ids.length,0,source);
  const readOnly=composed.replace('const ease','const state={x:1}, labels=Object.entries(state); const ease')
    .replace('pose.x','pose.x+state.x');
  assert.equal(bind(readOnly,undefined,undefined,[],sceneTable).ids.length,1);
});

test('private motion constants travel with the clip, including an immediate split before moving',async()=>{
  const source='export const duration=15; export function frameSVG(t){\n'+
    ' const speed = 3;\n const angle=t*speed;\n const height=300+Math.sin(angle)*20;\n'+
    ' return `<svg><rect y="${height}" x="${t>=2&&t<2.0001?1:0}"/><path d="M${speed} ${t}"/></svg>`}';
  const base=bind(source);
  assert.equal(base.ids.length,2);
  const move=base.apply('move',{delta:1});
  const split=base.apply('split',{at:2}).apply('move',{delta:1},[1]);
  const last=move.apply('trimEnd',{at:9}).apply('stretch',{at:5});
  const [f,a,b,c]=await Promise.all([source,move.src,split.src,last.src].map(load));
  for (const u of [0,1,1.99999,2,2.00005,2.0001,5]) {
    const expected=(t,local)=>f(local).replace(/<path.*/,f(t).match(/<path.*/)[0]);
    const t=u+1;
    assert.equal(a(t),expected(t,t-1));
    assert.equal(b(u<2?u:t),u<2?f(u):expected(t,t-1));
    // At the pulse edge (1 + u/2 - 1)*2 may be exactly one ULP below u.
    // Compare with the actual JS local time, not an epsilon-adjusted edge.
    const scaled=1+u/2;
    assert.equal(c(scaled),expected(scaled,(scaled-1)*2));
  }
  assert.equal(b(2),'<svg><path d="M3 2"/></svg>');
  assert.equal((last.src.match(/const height=/g)??[]).length,1);
  assert.equal((last.src.match(/=>/g)??[]).length,1);
});

test('a mutable or shared clock alias cannot be reassigned when editing one implicit leaf',()=>{
  for (const setup of ['const height=t*3;', 'let height=t; height++;', 'const height=t+Math.random();']) {
    const base=bind('export const duration=15;export function frameSVG(t){'+setup+
      'return `<svg><rect y="${height}"/><circle cx="${height}"/></svg>`}');
    assert.equal(base.ids.length,0);
  }
});

test('one hundred further moves and stretches adjust the same clock without growing the expression',()=>{
  const src='export const duration=15;export function frameSVG(t){return `<svg><circle cx="${t}" cy="${Math.sin(t)}"/></svg>`}';
  const original=bind(src).apply('move',{delta:1}).apply('trimEnd',{at:7});
  let last=original;
  for (let i=0;i<25;i++) {
    last=last.apply('stretch',{at:4}).apply('move',{delta:1}).apply('move',{delta:-1}).apply('stretch',{at:7});
    assert.equal(last.src,original.src);
  }
});

test('the actual section, cut, mode dispatch and early return must be proved before relocating a role',()=>{
  const variants=[
    composed.replace('t<row.end','t*2<row.end'),
    composed.replace('row.section===section.id','true'),
    composed.replace('mode:cut.mode','mode:"first"'),
    composed.replace('t<k.end','t<=k.end'),
    composed.replace('const art=assemble','if(t>=2 && t<3) { const sample = 1; }\n  const art=assemble'),
    composed.replace('const render=pages[c.section];','const render=pages[c.section]; pages.next=pages.first;'),
    composed.replace('const s=sections.find','cuts[0].mode="x";const s=sections.find'),
    composed.replace('const s=sections.find','const mutation=cuts[0].mode="x";const s=sections.find'),
    composed.replace('render(c))','render(c,1))'),
    composed.replace('const art=assemble(t,s);','const art=assemble(t,s);const unused=assemble(t,s);'),
    composed.replace('const move=ease(u),','if(u<.01)return out; const move=ease(u),')
  ];
  for (const [index,src] of variants.entries()) {
    const table=index===4?JSON.stringify({sections,cuts,excluded:[[2,3]]}):sceneTable;
    assert.equal(bind(src,undefined,undefined,[],table).ids.length,0,'variant '+index);
  }
});

test('malformed or unrelated scene-shaped input stays readable without invoking unknown code',()=>{
  const layout=require('../scene-placements.cjs').layout;
  for (const src of [
    composed.replace('function page(c)', 'const page=123; function unused(c)'),
    composed.replace('function assemble(t,section)', 'const assemble=1; function unused(t,section)'),
    composed.replace('k=>t<k.end','()=>t<k.end'),
    composed.replace("return '<svg>'+art+'</svg>'","throw art"),
    composed.replace('function page(c)', 'function page({c})'),
    composed.replace('const pages={first:intro,next:chapter};','const pages=Object.create(null);')
  ]) assert.equal(layout({[entry]:src},entry),undefined);
});

test('lifting adjacent dependent constants keeps one declaration for the remaining sibling',async()=>{
  const src=composed.replace('move=ease(u), flash=u*2','move=ease(u), base=move+1, flash=u*2')
    .replace('x:move+1','x:base+move');
  const shifted=bind(src,undefined,undefined,[],sceneTable).apply('move',{delta:6});
  const [a,b]=await Promise.all([src,shifted.src].map(load));
  assert.equal(b(6.5).match(/<circle[^>]+>/)[0],a(.5).match(/<circle[^>]+>/)[0]);
  assert.equal((shifted.src.match(/\bease\(u\)/g)??[]).length,1);
  assert.equal((shifted.src.match(/flash=u\*2/g)??[]).length,1);
});

test('a single returned SVG string built by appending retains both placement consumers and their order',async()=>{
  for (const [init,output] of [['""','`<svg>${s}</svg>`'],["'<svg>'","s+'</svg>'"]]) {
    const src=`export const duration=15;
      const dot=(who,t)=>'<circle id="'+who+'" cx="'+(5+t)+'"/>';
      export function frameSVG(t) {
        let s=${init};
        s+=dot("first",t);
        const y=Math.sin(t)*20;
        s+='<rect y="'+y+'"/>'+dot("last",t);
        return ${output};
      }`;
    const base=bind(src);
    assert.equal(base.ids.length,2);
    const next=base.apply('move',{delta:2},[1]).apply('trimEnd',{at:9},[1]).apply('split',{at:4},[1]);
    const later=next.apply('move',{delta:1},[2]);
    const f=await load(later.src);
    for (const t of [0,2,3,4,5,9,10]) {
      const active=t>=2 && t<4 || t>=5 && t<10;
      assert.equal(f(t),'<svg><circle id="first" cx="'+(5+t)+'"/><rect y="'+(Math.sin(t)*20)+'"/>'+
        (active?'<circle id="last" cx="'+(5+t-(t>=5?3:2))+'"/>':'')+'</svg>');
    }
  }
});

test('reused or inspected accumulators, attributes and definitions do not authorize a clock',()=>{
  for (const body of [
    "let a='';a+=dot(t);return '<svg>'+a+a+'</svg>'",
    "let a='';a+=dot(t);const used=a.length;return '<svg>'+a+'</svg>'",
    "let a='';if(t<12)a+=dot(t);return '<svg>'+a+'</svg>'",
    "return '<svg data-caption=\"'+dot(t)+'\"></svg>'",
    'return `<svg><defs>${dot(t)}</defs></svg>`',
    'return `<svg><g id="${dot(t)}"></g></svg>`',
    "return '<svg><!--'+dot(t)+'--></svg>'",
    "let a='';a+=dot(t);return '<svg>'+a.replace('cx','cy')+'</svg>'"
  ]) {
    const src="export const duration=15;const dot=t=>'<circle cx=\"'+t+'\"/>';export function frameSVG(t){"+body+'}';
    assert.equal(bind(src).ids.length,0,body);
  }
});

test('validation probes a newly covered short peer interval, even away from the gesture and clip edges',()=>{
  const old={id:'a',start:0,end:4}, next={id:'a',start:5,end:9}, other={id:'b',start:5.73,end:5.74};
  const timing={changes:[{old,windows:[next]}],placements:[next,other]};
  const {compareAt}=require('../validation-plan.cjs').buildChecks({
    method:'timeline.edit',command:{action:'move'},frame:{time:1,duration:15,intervals:[old,other]},
    result:{},base:{files:{}},timing
  });
  assert.ok(compareAt.some(t=>other.start<=t && t<other.end));
});

const pair=composed.replace('cx="\'+pose.x','cx="\'+(typeof pose==="function"?pose(c.t):pose).x')
  .replace("out+='<rect",`if (u>1.25) {
    const follow=time=>({x:time*5+u});
    out+=drawing(clock,"companion",follow);
  }
  out+='<rect`);
test('portable roles sharing the camera can be moved in either order or together, including callable motion',async()=>{
  const base=bind(pair,undefined,undefined,[],sceneTable);
  assert.equal(base.ids.length,2);
  assert.equal(base.session.frame.intervals[1].start,require('../validation-plan.cjs').adjacentTime(1.25,true));
  const earlier=base.apply('move',{delta:6},[0]);
  const later=base.apply('move',{delta:6},[1]);
  const a=earlier.apply('move',{delta:6},[1]);
  const b=later.apply('move',{delta:6},[0]);
  const group=base.apply('move',{delta:6},[1,0]);
  const [raw,one,two,x,y,z]=await Promise.all([base,earlier,later,a,b,group].map(v=>load(v.src)));
  for (const edited of [earlier,later,a,b,group]) assert.deepEqual(edited.ids,base.ids);
  const roles=markup=>[...markup.matchAll(/<circle[^>]*\/>/g)].map(m=>m[0]);
  const other=markup=>markup.replaceAll(/<circle[^>]*\/>/g,'');
  for (const t of [0,.25,1.25,1.5,1.9999,2,2.5,4.99,5,6,7.249,7.5,8,10,10.99,11,14]) {
    const source=t>=6 && t<11?roles(raw(t-6)):[];
    for (const f of [one,two,x,y,z]) assert.equal(other(f(t)),other(raw(t)));
    for (const f of [x,y,z]) assert.deepEqual(roles(f(t)),source);
    assert.deepEqual(roles(one(t)),[...roles(raw(t)).filter(m=>m.includes('companion')),...source.filter(m=>m.includes('guide'))]);
    assert.deepEqual(roles(two(t)),[...roles(raw(t)).filter(m=>m.includes('guide')),...source.filter(m=>m.includes('companion'))]);
  }
  const split=group.apply('split',{at:9},[1]).apply('move',{delta:1},[2]);
  assert.deepEqual(split.ids.slice(0,2),base.ids);
  assert.equal(roles((await load(split.src))(10))[0],roles(raw(3))[0]);
  const back=await load(group.apply('move',{delta:-6},[0,1]).src);
  for (const t of [0,.125,1,1.5,2,3,5,8,12]) assert.equal(back(t),raw(t));
});
