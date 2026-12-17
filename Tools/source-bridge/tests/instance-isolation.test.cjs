'use strict';
const {command}=require('../operation-planner.cjs');

const {test}=require('node:test');
const assert=require('node:assert/strict');
const acorn=require('../runtime/node_modules/acorn');
const {instrumentSnapshotFiles}=require('../runtime/poc/origin-tracer.cjs');
const {bindFrame}=require('../frame-evidence.cjs');
const {traceConversions,applyRanges}=require('../source-translator.cjs');
const {inspectAnimations}=require('../frame-evidence.cjs');
const {planEditAnimationKeyframe}=require('../operation-planner.cjs');
const planner=require('../operation-planner.cjs');
require('../layer-ops.cjs').setTemplateParser(acorn);

const entry='stage.mjs';

async function render(src,time=0) {
  const module=await import('data:text/javascript,'+encodeURIComponent(src));
  return module.frameSVG(time);
}

async function scene(src,time=0,mapping) {
  const files={[entry]:src};
  const draft=instrumentSnapshotFiles(files,'data-trace');
  traceConversions(draft,'data-trace');
  const output=await render(draft.files[entry],time);
  const nodes=[...output.matchAll(/<(circle|path|g)\b([^<>]*)/g)].map(([,tag,attrs],i)=>{
    const [index,...callsiteIndices]=attrs.match(/ data-trace=["']([\d:]+)["']/)[1].split(':').map(Number);
    const peer=attrs.match(/ data-trace-peer=["'](\d+)["']/);
    const origin={revision:1,index,callsiteIndices,iterationIndex:peer?Number(peer[1]):undefined};
    origin.keyAttribute=attrs.match(/ data-trace-key=["']([\w:.-]+)["']/)?.[1];
    const svgAttrs=Object.fromEntries([...attrs.matchAll(/\s+(id|data-[\w:.-]+)=["']([^"']+)["']/g)]
      .filter(m=>!m[1].startsWith('data-trace')).map(m=>m.slice(1)));
    return {tag,id:'node'+i,permanentId:'key'+i,runtime:true,origin,svgAttrs,mapping};
  });
  const session={validateEdits:true,project:{entry,workspace:{revision:1,files}},originTable:draft.originTable};
  const {instances}=bindFrame(session,{revision:1,nodes,time});
  const {frame}=session;
  const select=i=>command(session,'property.set',{layerId:nodes[i].id}).evidence;
  const apply=plan=>{
    assert.ok(plan.ok,plan.reason);
    return applyRanges(src,plan.edits,entry);
  };
  return {
    select,instances,
    change:(i,values,options)=>apply(planner.attributes(select(i),values,options)),
    motion:(i,value,params={})=>apply(planEditAnimationKeyframe({files,entry,acorn,payload:{
      frame,time,value,evidence:select(i),propertyKey:'opacity',layerId:nodes[i].id,...params
    }})),
    tracks:inspectAnimations({files,entry,acorn,frame}).tracks
  };
}

test('navigation and writes use the same isolated invocation across forwarding functions',async()=>{
  const src='function mark(beat){return `<circle r="${beat}"/>`}\n'+
    'function draw(x){return mark(x)}\n'+
    'export function frameSVG(seconds){return `<svg>${draw(seconds)}${draw(seconds+1)}</svg>`}';
  const start=src.indexOf('mark(x)');
  const {instances,select,change}=await scene(src,2,{callsite:{file:entry,start,end:start+7}});
  assert.deepEqual(instances.map(link=>link.permanentId),['key0','key1']);
  for (const [i,{id,callsite,definition}] of instances.entries()) {
    assert.equal(id,'node'+i);
    assert.equal(src.slice(callsite.start,callsite.end),i?'draw(seconds+1)':'draw(seconds)');
    assert.equal(callsite.line,3);
    assert.equal(src.slice(definition.start,definition.end),src.split('\n')[0]);
    assert.deepEqual(select(i).mapping.callsite,callsite);
    assert.equal(select(i).binding.start,callsite.start);
  }
  assert.equal(await render(change(1,{opacity:0.2}),3),'<svg><circle r="3"/><circle r="4" opacity="0.2"/></svg>');
});

test('the selected return branch survives a geometry change without re-evaluating its caller',async()=>{
  const source='let count=0; function draw(t){count++;return t<1?`<circle r="1"/>`:`<circle r="2"/>`} '+
    'export function frameSVG(t){count=0;return `<svg>${draw(t)}${draw(2)}${count}</svg>`}';
  const changed=(await scene(source)).change(0,{r:2});
  const edited=(await scene(changed)).change(0,{opacity:0.25});
  assert.ok(edited.includes(source.slice(0,source.indexOf('export'))));
  assert.equal(await render(edited),'<svg><circle r="2" opacity="0.25"/><circle r="2"/>2</svg>');
  assert.equal(await render(edited,2),await render(source,2));
});

test('same-tag branches own separate tracks after rebind, edit and deletion',async()=>{
  let src='function draw(t){return t<1?`<g><circle r="1"/></g>`:`<g><circle r="2"/></g>`} '+
    'export function frameSVG(t){return `<svg>${draw(t)}</svg>`}';
  src=(await scene(src)).motion(1,0.2);
  assert.deepEqual((await scene(src,2)).tracks,[]);
  src=(await scene(src,0.5)).motion(1,0.8);
  src=(await scene(src,2)).motion(1,0.4);
  const first=await scene(src,0.25);
  assert.equal(first.tracks.length,1);
  assert.equal(first.tracks[0].keyframes.length,2);
  assert.match(await render(src,0.25),/r="1" opacity="0.5"/);
  assert.equal((await scene(src,2)).tracks[0].keyframes.length,1);
  assert.match(await render(src,2),/r="2" opacity="0.4"/);
  src=first.motion(1,undefined,{action:'delete',keyframeIds:first.tracks[0].keyframes.map(k=>k.id)});
  assert.equal(await render(src,0),'<svg><g><circle r="1"/></g></svg>');
  assert.match(await render(src,2),/r="2" opacity="0.4"/);
});

test('indistinguishable returns can be edited at a verified private return site only',async()=>{
  const helper='function draw(t){return t<1?`<circle r="${1+t}"/>`:`<circle r="${t}"/>`} ';
  const src=helper+'export function frameSVG(t){return `<svg>${draw(t)}</svg>`}';
  const changed=(await scene(src)).change(0,{opacity:0.3});
  const edited=(await scene(changed)).change(0,{r:9});
  assert.equal(await render(edited,0),'<svg><circle r="9" opacity="0.3"/></svg>');
  assert.equal(await render(edited,2),await render(src,2));
  const shared=helper+'export function frameSVG(t){return `<svg>${draw(t)}${draw(2)}</svg>`}';
  assert.equal((await scene(shared)).select(0).binding,null);
});

test('different helper calls within a conditional retain their branch ownership',async()=>{
  const src='const a=()=>`<circle r="1"/>`, b=()=>`<circle r="2"/>`; '+
    'function draw(t){return t<1?a():b()} export function frameSVG(t){return `<svg>${draw(t)}</svg>`}';
  const edited=(await scene(src)).change(0,{opacity:0.3});
  assert.match(await render(edited),/opacity="0.3"/);
  assert.equal(await render(edited,2),await render(src,2));
});

test('the outer invocation isolates an indexed member across shared forwarding helpers',async()=>{
  const src='function dot(i){return `<circle r="${i}"/>`} '+
    'const times=(n,fn)=>Array.from({length:n},(_,i)=>fn(i)).join(""); '+
    'function marks(n){return times(n,i=>dot(i))} function row(){return marks(2)} '+
    'export function frameSVG(t){return `<svg>${row()}${row()}</svg>`}';
  const {start,end}=(await scene(src)).select(0).binding;
  assert.equal(src.slice(start,end),'row()');
  let edited=(await scene(src)).change(0,{d:'M1 2L3 4'},{convertToPath:true});
  edited=(await scene(edited)).motion(0,0.3);
  assert.equal(await render(edited),'<svg><path d="M1 2L3 4" opacity="0.3"/><circle r="1"/><circle r="0"/><circle r="1"/></svg>');
  assert.deepEqual((await scene(edited)).tracks.map(t=>t.layerId),['node0']);
});

test('one empty iteration and a two-shape iteration cannot cancel out into a positional binding',async()=>{
  const src='function dot(i){return i===0?"":i===1?`<circle r="1"/><circle r="2"/>`:`<circle r="3"/>`} '+
    'export function frameSVG(t){return `<svg>${Array.from({length:3},(_,i)=>dot(i)).join("")}</svg>`}';
  const {select}=await scene(src);
  for (const i of [0,1,2]) {
    assert.equal(select(i).binding,null);
    assert.equal(planner.attributes(select(i),{opacity:0.2}).ok,false);
  }
});

test('branching forwarding helpers do not transfer indexed edits into their other return',async()=>{
  const src='function dot(i){return `<circle r="${i}"/>`} '+
    'function marks(n){return Array.from({length:n},(_,i)=>dot(i)).join("")} '+
    'function row(t){if(t<1)return `<circle r="8"/><circle r="9"/>`;return marks(2)} '+
    'export function frameSVG(t){return `<svg>${row(t)}</svg>`}';
  const edited=(await scene(src,2)).change(0,{opacity:0.3});
  assert.equal(await render(edited,2),'<svg><circle r="0" opacity="0.3"/><circle r="1"/></svg>');
  assert.equal(await render(edited),await render(src));
});

test('a reassigned loop parameter cannot be used as a member address',async()=>{
  const src='export function frameSVG(t){return `<svg>${Array.from({length:3},(_,i)=>{'+
    'const x=i++;return `<circle r="${x}"/>`}).join("")}</svg>`}';
  assert.equal((await scene(src)).select(0).binding,null);
});

test('literal branches remain isolated when they are assigned before return',async()=>{
  for (const body of [
    'const body=t<1?`<circle r="1"/>`:`<circle r="2"/>`;',
    'let body;if (t<1) body=`<circle r="1"/>`;else body=`<circle r="2"/>`;'
  ]) {
    const src='function draw(t){'+body+'return body} export function frameSVG(t){return `<svg>${draw(t)}</svg>`}';
    const edited=(await scene(src)).change(0,{opacity:0.3});
    assert.match(await render(edited),/opacity="0.3"/);
    assert.equal(await render(edited,2),await render(src,2));
  }
});

test('plain quoted array members use the verified iteration index too',async()=>{
  const src='export function frameSVG(t){return `<svg>${Array.from({length:3},(_,i)=>"<circle/>").join("")}</svg>`}';
  const edited=(await scene(src)).change(1,{opacity:0.3});
  assert.equal(await render(edited),'<svg><circle/><circle opacity="0.3"/><circle/></svg>');
});

for (const [title,control] of [
  ['conditional overwrite','let part=a(); if (seconds>=1) part=b(); return part'],
  ['switch','let part; switch (seconds<1) {case true: part=a(); break; default: part=b()} return part'],
  ['short circuit','let part=a(); seconds>=1 && (part=b()); return part']
]) test(title+' keeps different producers of a mutable result isolated',async()=>{
  const source='function a(){return "<circle cx=\'10\' r=\'3\'/>"} function b(){return "<circle cx=\'50\' r=\'4\'/>"} '+
    'function choose(seconds){'+control+'} export function frameSVG(seconds){return "<svg>"+choose(seconds)+"</svg>"}';
  const left=(await scene(source,0.5)).change(0,{opacity:0.2});
  assert.equal(await render(left,2),await render(source,2));
  const keyed=(await scene(left,0.25)).motion(0,0.4);
  assert.match(await render(keyed,0.5),/opacity="0.4"/);
  assert.equal(await render(keyed,2),await render(source,2));
  assert.deepEqual((await scene(keyed,2)).tracks,[]);
  const both=(await scene(keyed,2)).change(0,{r:6});
  assert.match(await render(both,2),/r="6"/);
  assert.equal(await render(both,0.5),await render(keyed,0.5));
});

for (const [kind,body] of [
  ['literals','let item=`<circle r="1"/>`; if (s>=1) item=`<circle r="2"/>`; return item'],
  ['forwarded values','const fallback=a(); let item=fallback; s>=1 && (item=b()); const output=item; return output'],
  ['switch arms','let item; switch(s<1){case true:item=a(); break;default:item=b()} return item']
]) test(kind+' retain one branch and one caller after rebind and key removal',async()=>{
  const helpers='function a(){return `<circle r="1"/>`} function b(){return `<circle r="2"/>`} '+
    'function choose(s){'+body+'} function forward(beat){return choose(beat)} ';
  const source=helpers+'export function frameSVG(phase){return `<svg>${forward(phase)}${forward(0)}</svg>`}';
  const changed=(await scene(source)).change(0,{r:2});
  const first=(await scene(changed)).motion(0,0.25);
  const keyed=(await scene(first,0.5)).motion(0,0.75);
  assert.ok(keyed.includes(helpers));
  assert.equal(await render(keyed,0.25),'<svg><circle r="2" opacity="0.5"/><circle r="1"/></svg>');
  assert.equal(await render(keyed,2),await render(source,2));
  assert.deepEqual((await scene(keyed,2)).tracks,[]);
  const back=await scene(keyed,0.25);
  assert.equal(back.tracks.length,1);
  assert.equal(back.tracks[0].layerId,'node0');
  const removed=back.motion(0,undefined,{action:'delete',keyframeIds:back.tracks[0].keyframes.map(k=>k.id)});
  assert.equal(await render(removed,0.25),await render(changed,0.25));
  assert.equal(await render(removed,2),await render(source,2));
});

for (const [kind,body] of [
  ['literal', 'let value=`<circle r="${s+1}"/>`;if (s>=1) value=`<circle r="${s+2}"/>`;return value'],
  ['call', 'let value=a(s);if(s>=1)value=b(s);return value']
]) test('indistinguishable '+kind+' values stay editable on a private forwarding path, never through a shared shortcut',async()=>{
  const helpers='const a=s=>`<circle r="${s+1}"/>`,b=s=>`<circle r="${s+2}"/>`; '+
    'function choose(s){'+body+'} function forward(beat){return choose(beat)} ';
  const source=helpers+'export const frameSVG=phase=>`<svg>${forward(phase)}</svg>`';
  const changed=(await scene(source)).change(0,{r:8});
  const keyed=(await scene(changed)).motion(0,0.25);
  assert.equal(await render(keyed,0.5),'<svg><circle r="8" opacity="0.25"/></svg>');
  assert.equal(await render(keyed,2),await render(source,2));
  assert.deepEqual((await scene(keyed,2)).tracks,[]);
  const shared=helpers+'export const frameSVG=phase=>`<svg>${forward(phase)}${forward(2)}</svg>`';
  const one=await scene(shared);
  assert.equal(planner.attributes(one.select(0),{opacity:.5}).ok,false);
});

test('a dynamic value in a competing call is not a static discriminator for two shared invocations',async()=>{
  const src='const a=()=>`<circle r="1"/>`,b=beat=>`<circle r="${beat}"/>`; '+
    'function choose(s){let part=a(); if(s>=1) part=b(s); return part} '+
    'const relay=phase=>choose(phase); export const frameSVG=phase=>`<svg>${relay(phase)}${relay(0)}</svg>`';
  for (const time of [0,1,2]) {
    const frame=await scene(src,time);
    assert.equal(frame.select(0).binding,null);
    assert.equal(planner.attributes(frame.select(0),{opacity:.5}).ok,false);
  }
});

test('refining a string in place preserves independent uses of the original producer',async()=>{
  const src='function mark(v){return `<circle r="${v}"/>`} '+
    'function refine(v){let image=mark(v); if(v>1) image=image.replace("<circle","<circle cx=\\"10\\""); return image} '+
    'export const frameSVG=beat=>`<svg>${refine(beat)}${refine(2)}</svg>`';
  const frame=await scene(src);
  const target=frame.select(0).binding;
  assert.equal(src.slice(target.start,target.end),'refine(beat)');
  const keyed=frame.motion(0,0.4);
  assert.equal(await render(keyed,2),'<svg><circle cx="10" r="2" opacity="0.4"/><circle cx="10" r="2"/></svg>');
  assert.deepEqual((await scene(keyed,2)).tracks.map(t=>t.layerId),['node0']);
});

for (const code of [
  String.raw`"<svg><circle r=\"3\" fill=\"red\" opacity=\"0.7\"/></svg>"`,
  String.raw`'<svg><circle r=\"3\" fill=\"red\" opacity=\"0.7\"/></svg>'`,
  String.raw`'<svg><circle r=\'3\' fill=\'red\' opacity=\'0.7\'/></svg>'`
]) test('escaped SVG delimiters survive rebind, paint and animation: '+code,async()=>{
  const source='export function frameSVG(seconds){return '+code+'}';
  const frame=await scene(source);
  const opening=source.slice(frame.select(0).binding.start,frame.select(0).binding.end);
  const attrs=require('../layer-ops.cjs').readOpeningTagAttributes(opening);
  assert.deepEqual(attrs.map(a=>opening.slice(a.valueStart,a.valueEnd)),['3','red','0.7']);
  const changed=frame.change(0,{fill:'blue'});
  assert.match(await render(changed),/fill="blue"/);
  const keyed=(await scene(changed)).motion(0,0.25);
  const drawn=await render(keyed,.25);
  assert.equal(drawn.match(/ opacity=/g).length,1);
  assert.match(drawn,/opacity="0.25"/);
  assert.equal((await scene(keyed)).tracks[0].layerId,'node0');
});

test('counted iterations isolate a keyed result even after unrelated returned groups and disappearing iterations',async()=>{
  const renderer='function make(name,r){return `<g><circle r="3"/></g><g data-item="${name}"><circle r="${r}"/></g>`} ';
  const src=renderer+'export function frameSVG(seconds){let out="";for(let j=0;j<2;j++){'+
    'if(!j&&seconds>1) continue; out+=make("unit-"+j,seconds+j)}return "<svg>"+out+"</svg>"}';
  const frame=await scene(src);
  const a=frame.select(2),b=frame.select(6);
  assert.equal(a.binding?.kind,'instance');
  assert.equal(src.slice(a.binding.start,a.binding.end),'make("unit-"+j,seconds+j)');
  assert.notEqual(a.binding.selector,b.binding.selector);
  assert.equal(frame.select(0).binding,null);
  const edited=frame.change(6,{opacity:0.3});
  for (const t of [0,2]) {
    const original=await render(src,t);
    assert.equal(await render(edited,t),original.replace('data-item="unit-1"','data-item="unit-1" opacity="0.3"'));
  }
  const animated=(await scene(edited)).motion(2,0.25);
  assert.equal(await render(animated,2),await render(edited,2));
  assert.equal((await scene(animated,2)).tracks.length,0);
  const after=(await scene(animated,1)).motion(2,0.75);
  assert.equal(await render(after,0.5),(await render(edited,0.5)).replace('data-item="unit-0"','data-item="unit-0" opacity="0.5"'));
  assert.deepEqual((await scene(after)).tracks.map(t=>t.layerId),['node2']);
});

test('literal map arguments are verified against the returned attribute rather than DOM order',async()=>{
  const src='const rows=[{key:"red",r:3},{key:"blue",r:4}];'+
    'function draw(k,r){return `<g id="${k}"><circle r="${r}"/></g>`} '+
    'export function frameSVG(clock){const a=rows.map(row=>draw(row.key,row.r+clock));'+
    'return `<svg>${(clock>0?a.reverse():a).join("")}</svg>`}';
  const first=await scene(src);
  assert.equal(first.select(0).binding?.kind,'instance');
  const animated=first.motion(0,0.42);
  const changed=(await scene(animated,1)).change(0,{fill:'red'});
  for (const t of [0,1]) assert.equal(await render(changed,t),(await render(src,t))
    .replace('id="red"','id="red" opacity="0.42"').replace('id="blue"','id="blue" fill="red"'));
  assert.deepEqual((await scene(changed,1)).tracks.map(t=>t.layerId),['node2']);
});

test('duplicate or mutable iteration evidence never authorizes a local call edit',async()=>{
  const common='function draw(k){return `<g data-item="${k}"/>`} ';
  for(const body of [
    'let out="";for(let i=0;i<2;i++){const k=i++;out+=draw("piece-"+i)}return out',
    'let out="";for(let i=0;i<2;i++){{const i=1;out+=draw("piece-"+i)}}return out',
    'let out="";for(let i=0;i<2;i++){out+=draw("piece-1")}return out',
    'let out="";for(let i=0;i<2;i++){out+=draw("piece-"+i)}return out+out',
    'return [{key:"a"},{key:"a"}].map(row=>draw(row.key)).join("")',
    'return [{key:"a"},{key:clock?"b":"a"}].map(row=>draw(row.key)).join("")'
  ]) {
    const frame=await scene(common+'export function frameSVG(clock){'+body+'}');
    assert.equal(frame.select(0).binding,null,body);
  }
});

for(const [type,body] of [
  ['counted loop', 'let out="";for(let n=0;n<2;n++) out+=draw("item-"+n,clock);return out'],
  ['literal table', 'return [{key:"item-0"},{key:"item-1"}].map(v=>draw(v.key,clock)).join("")']
]) test(type+' does not transfer motion to another invocation returning a departed name',async()=>{
  const source='function draw(key,seconds){if(seconds>1 && key==="item-0")return "";'+
    'const live=seconds>1?"item-0":key;return `<g data-name="${live}"/>`} '+
    'export function frameSVG(clock){'+body+'}';
  const changed=(await scene(source,0)).motion(0,0.35);
  assert.equal(await render(changed,0),'<g data-name="item-0" opacity="0.35"/><g data-name="item-1"/>');
  assert.equal(await render(changed,2),await render(source,2));
  assert.deepEqual((await scene(changed,2)).tracks,[]);
});

test('the key is observed before the renderer can mutate a literal row', async()=>{
  const src='function draw(name,row){row.key="b";return `<g data-unit="${name}"/>`} '+
    'export function frameSVG(sec){return [{key:"a"},{key:"b"}].map(row=>draw(row.key,row)).join("")}';
  const first=await scene(src);
  assert.equal(first.select(0).binding?.kind,'instance');
  const after=first.motion(0,0.4);
  assert.equal(await render(after),'<g data-unit="a" opacity="0.4"/><g data-unit="b"/>');
  const saved=await scene(after);
  assert.deepEqual(saved.tracks.map(t=>t.layerId),['node0']);
  const restored=saved.motion(0,undefined,{action:'delete',keyframeId:saved.tracks[0].keyframes[0].id});
  assert.equal(await render(restored),await render(src));
  assert.equal((await scene(restored)).tracks.length,0);
});

test('two forwarding callers cannot claim the same repeated source by a shared argument',async()=>{
  const src='function draw(k,x){return `<g id="${k}" opacity="${x}"/>`} '+
    'function render(x){let s="";for(let i=0;i<2;i++)s+=draw("unit-"+i,x);return s} '+
    'function both(x){return render(x)} function first(){return both(0.1)} function second(){return both(0.7)} '+
    'export function frameSVG(sec){return sec?first():second()}';
  for (const time of [0,1]) assert.equal((await scene(src,time)).select(0).binding,null);
});

test('a returned accumulator may be passed once to an optional group and inserted into a string once',async()=>{
  const {consumptionProven}=require('../source-proof.cjs');
  const proof=body=>{
    const src=`function mark(t){return '<circle r="'+t+'"/>'}
      function group(a,x){return \`<g transform="\${a}">\${x}</g>\`}
      function base(t){if(t<1)return '<svg></svg>'; const s='<svg></svg>';return t<2?s:copy(s)}
      function copy(svg){if(svg) return svg.slice(0,5)+'<path/>'+svg.slice(5);throw Error('missing')}
      export function frameSVG(t){${body}}`;
    const start=src.lastIndexOf('mark(t)');
    return !!consumptionProven({[entry]:src},{file:entry,start,end:start+7,kind:'instance'},{});
  };
  const optional="let s='';s+=mark(t);return t<1?group('scale(2)',s):s";
  const insert="const incoming=mark(t); const aperture='<g>'+incoming+'</g>'; return base(t).replace('</svg>',aperture+'</svg>')";
  assert.ok(proof(optional));
  assert.ok(proof(insert));
  for (const wrong of [optional.replace(':s',':s+s'),optional.replace(':s',":group('b',s)"),
    optional.replace("s+=mark(t);","s+=mark(t);cache(s);"),optional.replace('group(', 'dynamic('),
    insert.replace('base(t)','other'),insert.replace('base(t)',"({replace:(_,s)=>s+s})"),
    insert.replace('replace(','replaceAll('),insert.replace("'</svg>',",'/svg/g,'),
    insert.replace("aperture+'</svg>'","aperture+aperture")]) assert.equal(proof(wrong),false,wrong);
});
