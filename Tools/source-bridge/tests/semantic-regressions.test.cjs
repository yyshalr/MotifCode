'use strict';
const {command}=require('../operation-planner.cjs');
const {inspectLayerProperties}=require('../operation-planner.cjs');

const {test}=require('node:test');
const assert=require('node:assert/strict');
const acorn=require('../runtime/node_modules/acorn');
const postcss=require('../runtime/node_modules/postcss');
const {instrumentSnapshotFiles}=require('../runtime/poc/origin-tracer.cjs');
const {traceDocument,bindFrame,evidence}=require('../frame-evidence.cjs');
const {applyRanges,traceConversions}=require('../source-translator.cjs');
const {inspectAnimations}=require('../frame-evidence.cjs');
const {planEditAnimationKeyframe}=require('../operation-planner.cjs');
const planner=require('../operation-planner.cjs');
const layers=require('../layer-ops.cjs');
layers.setTemplateParser(acorn);

const evaluate=source=>import('data:text/javascript,'+encodeURIComponent(source));
const render=async(source,t)=>(await evaluate(source)).frameSVG(t);

async function bind(source,{time=0,shots=[],timeTarget,entry='scene.mjs',effects=[],extra={}}={}) {
  const files={...extra,[entry]:source},revision='draft';
  const trace=instrumentSnapshotFiles(files,'data-trace');
  traceDocument(trace,entry,'data-trace');
  traceConversions(trace,'data-trace');
  const markup=entry.endsWith('.mjs') ? await render(trace.files[entry],time) : trace.files[entry];
  const nodes=[...markup.matchAll(/<(circle|rect|path|use)\b([^<>]*)/gi)].map(([,tag,attrs],i)=>{
    const attributes=Object.fromEntries([...attrs.matchAll(/ ([\w:.-]+)=["']([^"']*)["']/g)].map(m=>m.slice(1)));
    const marker=attributes['data-trace'];
    const [index,...callsiteIndices]=marker?.split(':').map(Number)??[];
    const origin=marker && {index,callsiteIndices,revision,keyAttribute:attributes['data-trace-key']};
    if (origin && attributes['data-trace-peer']!=null) origin.iterationIndex=Number(attributes['data-trace-peer']);
    const svgAttrs=Object.fromEntries(Object.entries(attributes).filter(([k])=>!k.startsWith('data-trace')));
    return {tag,id:svgAttrs.id??'node'+i,svgAttrs,domId:svgAttrs.id,permanentId:'stable'+i,
      runtime:true,runtimeAnimations:effects,origin};
  });
  const session={project:{entry,workspace:{files,revision}},originTable:trace.originTable,authorCues:shots,validateEdits:true};
  bindFrame(session,{revision,nodes,time,timeTarget:timeTarget??(shots.length?{kind:"cue"}:{kind:"instance"})});
  const frame=session.frame, context={entry,files,acorn,postcss,frame};
  const target=i=>command(session,'property.set',{layerId:nodes[i].id});
  const select=(i=0)=>target(i).evidence;
  const tracks=inspectAnimations(context).rawTracks;
  const motion=(params,i=0)=>planEditAnimationKeyframe({...context,payload:{
    ...target(i),frame,time,propertyKey:'opacity',...params
  }});
  const properties=(i=0)=>inspectLayerProperties({...context,...target(i),svgAttrs:nodes[i].svgAttrs,
    computedStyles:{opacity:'1',fill:'rgb(255, 0, 0)'}}).properties;
  const apply=plan=>{
    assert.ok(plan.ok,plan.reason);
    return applyRanges(source,plan.edits,entry);
  };
  return {select,motion,apply,properties,tracks,nodes,frame,session};
}

for (const [name,prefix,first,later] of [
  ['shared helper','function pair(x){return dot(x)+dot(x+1)}','pair(10)','pair(20)'],
  ['cached composite','const pair=dot(10)+dot(11);','pair','pair']
]) test('P0-01 isolates a later '+name+' without repeating the producer',async()=>{
  const source='let calls=0; function dot(x){calls++;return `<circle cx="${x}" r="3"/>`} '+prefix+
    ' export function frameSVG(t){const svg="<svg>"+'+first+'+(t>=1?'+later+':"")+"</svg>";return svg} export function count(){return calls}';
  const state=await bind(source);
  const plan=planner.attributes(state.select(),{opacity:.3});
  assert.ok(plan.ok,plan.reason);
  assert.ok(state.apply(plan).includes(prefix), 'the shared producer must be byte-identical');
  const edited=await evaluate(state.apply(plan)), original=await evaluate(source);
  for (const t of [0,2,0,1]) {
    const expected=original.frameSVG(t).replace('r="3"','r="3" opacity="0.3"');
    assert.equal(edited.frameSVG(t),expected);
    assert.equal(edited.count(),original.count());
  }
});

for (const entry of ['scene.mjs','concat.mjs','mixed.mjs','art.svg']) test('foreignObject binds its media without authorizing SVG edits on HTML in '+entry,()=>{
  const svg='http://www.w3.org/2000/svg', html='http://www.w3.org/1999/xhtml';
  const wrapper='<svg xmlns="'+svg+'"><foreignObject><div xmlns="'+html+'">';
  const children='<iframe sandbox=""></iframe><audio></audio><video></video><svg xmlns="'+svg+'"><rect width="5"/></svg>';
  const tail='</div></foreignObject></svg>';
  const markup=wrapper+children+tail;
  const source=entry==='art.svg'?markup:'export const frameSVG=()=>'+(entry==='scene.mjs'?'`'+markup+'`':
    [wrapper,children,tail].map((s,i)=>entry==='mixed.mjs' && i===1 ?
      '`'+s.replace('sandbox=""','sandbox="${1-1}"')+'`' : "'"+s+"'").join('+'));
  const files={[entry]:source},revision='A';
  const trace=instrumentSnapshotFiles(files,'data-trace');
  traceDocument(trace,entry,'data-trace');
  const session={project:{entry,workspace:{files,revision}},originTable:trace.originTable};
  const nodes=['div','iframe','audio','video','rect'].map((tag,i)=>{
    const origin=session.originTable.find(o=>o.tag===tag);
    return {tag,id:tag,runtime:true,permanentId:tag,namespaceURI:i===4?svg:html,origin:{index:origin.index,revision}};
  });
  const bind=()=>bindFrame(session,{revision,nodes,time:0});
  bind();
  for (const {id} of nodes.slice(0,4)) {
    const child=evidence(session,{},id);
    assert.ok(child.html && !child.binding && !child.definition);
  }
  assert.ok(evidence(session,{},'rect').binding);
  for (const node of [nodes[0], nodes[1], nodes[4]]) {
    const real=node.namespaceURI;
    node.namespaceURI=real===svg?html:svg;
    assert.throws(bind,{code:'STALE_MAPPING'});
    node.namespaceURI=real;
  }
});

const shots=[{id:'A',start:0,end:1},{id:'B',start:1.5,end:2}];
for (const time of [1,1.25,2]) test('P0-02 no implicit all-shot patch at '+time,async()=>{
  const source='export function frameSVG(seconds){return `<svg><rect fill="red"/></svg>`}';
  const state=await bind(source,{time,shots});
  const scope=planner.scope(state.select(),state.frame,shots);
  assert.equal(scope.canLocal,false);
  assert.equal(planner.attributes(state.select(),{fill:'blue'}).ok,false);
  assert.equal(state.motion({value:0.2}).ok,false);
  assert.equal(planner.transform(state.select(),{delta:{dx:4}}).ok,false);
});
test('P0-02 a known shot includes its start and excludes its end',async()=>{
  const source='export function frameSVG(seconds){return `<svg><rect fill="red"/></svg>`}';
  const state=await bind(source,{time:1.5,shots});
  const edited=state.apply(planner.attributes(state.select(),{fill:'blue'}));
  for (const time of [2,1.999,1.5,1.499,0]) {
    assert.equal(await render(edited,time),'<svg><rect fill="'+(time>=1.5 && time<2?'blue':'red')+'"/></svg>');
  }
});

test('A2 explicit instance edit survives overlapping or absent navigation cues',async()=>{
  const src='export function frameSVG(t){return `<svg><rect fill="red" x="${10*t}"/></svg>`}';
  for (const time of [.6,2.5]) {
    const state=await bind(src,{time,shots:[{id:'A',start:0,end:1},{id:'B',start:.4,end:2}],timeTarget:{kind:'instance'}});
    const next=state.apply(planner.attributes(state.select(),{fill:'blue'}));
    for (const t of [0,.6,1,2.5]) assert.equal(await render(next,t),(await render(src,t)).replace('red','blue'));
  }
});
test('P0-02 a requested local window is enforced even without a cut table',async()=>{
  const source='export function frameSVG(t){return `<svg><rect fill="red"/></svg>`}';
  const timeTarget={kind:'window',start:.12,end:.125};
  const state=await bind(source,{time:.12,timeTarget});
  const next=state.apply(planner.attributes(state.select(),{fill:'blue'}));
  for (const t of [.11999999,.12,.12499,.125,1]) {
    const expected=t>=.12&&t<.125?'blue':'red';
    assert.equal(await render(next,t),'<svg><rect fill="'+expected+'"/></svg>');
  }
  for (const target of [timeTarget,{kind:'window',end:.2},{kind:'cue'},{kind:'unknown'}]) {
    const outside=await bind(source,{time:.125,timeTarget:target});
    assert.equal(planner.attributes(outside.select(),{fill:'blue'}).ok,false);
    assert.equal(outside.motion({value:.3}).ok,false);
  }
});

test('P0-03 converting to a static path cannot discard the moving x expression',async()=>{
  const source='export function frameSVG(seconds){return `<svg><rect x="${10+seconds*20}" width="8" height="6"/></svg>`}';
  const state=await bind(source);
  const plan=planner.attributes(state.select(),{d:'M11 0H18V6H10Z'},{convertToPath:true});
  assert.equal(plan.ok,false);
  assert.match(plan.reason,/几何|表达式|动态|运动/);
  assert.equal(await render(source,2),'<svg><rect x="50" width="8" height="6"/></svg>');
});

const shared='<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">'+
  '<circle id="dot" fill="red"/><use id="a" href="#dot"/><use id="b" xlink:href="#dot"/></svg>';
test('P0-04 includes every SVG reference in the explicit definition scope',async()=>{
  const state=await bind(shared,{entry:'art.svg'});
  const scope=planner.scope(state.select(),state.frame);
  assert.equal(scope.requiresChoice,true);
  assert.deepEqual(scope.affectedObjects.sort(),['a','b','dot']);
  assert.equal(planner.attributes(state.select(),{fill:'blue'}).ok,false);
  assert.equal(planner.attributes(state.select(1),{opacity:.4}).ok,true);
});
test('P0-04 deleting the referenced source alone cannot leave dangling use nodes',()=>{
  const plan=layers.planDeleteLayers({files:{'art.svg':shared},layerIds:['dot']});
  assert.equal(plan.ok,false);
});
test('P0-04 nested symbol and use references reach visible owners',async()=>{
  const source=shared.replace('<circle','<symbol id="badge"><circle')
    .replace('<use id="a" href="#dot"/>','</symbol><use id="a" href="#badge"/>')
    .replace('xlink:href="#dot"','xlink:href="#a"');
  const state=await bind(source,{entry:'art.svg'});
  const scope=planner.scope(state.select(),state.frame);
  assert.equal(scope.requiresChoice,true);
  assert.ok(scope.affectedObjects.includes('a') && scope.affectedObjects.includes('b'));
});

const legacy='/* motif:keyframes:start */\n'+
  'const __motifKeyframes = {"dot:opacity": {layerId:"dot", property:"opacity", valueType:"scalar", keys:[{id:"k",t:0,v:0.3}]}};\n'+
  'export const authorData = /* keep me */ {value: 27};\n'+
  'function __motifEval(key,t,fallback){return __motifKeyframes[key]?.keys[0].v ?? fallback}\n'+
  '/* motif:keyframes:end */\n'+
  'export function frameSVG(t){return `<svg><circle id="dot" opacity="${__motifEval(\'dot:opacity\', t, 1)}"/></svg>`}';

test('P0-06 updating one JS value preserves declarations, comments and author evaluation',async()=>{
  const state=await bind(legacy);
  assert.equal(state.tracks.length,1);
  const next=state.apply(state.motion({mechanism:'jsKeyframes',action:'update',keyframeId:'k',value:.6}));
  assert.equal((await evaluate(next)).authorData?.value,27);
  assert.equal(next,legacy.replace('v:0.3','v:0.6'));
  assert.match(await render(next,0),/opacity="0.6"/);
});
test('P0-06 marker-free and renamed executable JS tracks remain editable',async()=>{
  const src=legacy.replace(/\/\* motif:keyframes:\w+ \*\//g,'')
    .replaceAll('__motifKeyframes','curves').replaceAll('__motifEval','sample');
  const state=await bind(src);
  assert.equal(state.tracks.length,1);
  const next=state.apply(state.motion({action:'update',keyframeId:'k',value:.8}));
  assert.equal(next,src.replace('v:0.3','v:0.8'));
  assert.match(await render(next,2),/opacity="0.8"/);
});

test('literal fragments have an origin and keep the concatenated position',async()=>{
  const src='export function frameSVG(sec){return \'<svg><rect x="\'+(2*sec)+\'" width="3" height="5"/></svg>\'}';
  const state=await bind(src);
  assert.ok(state.nodes[0].origin);
  const edited=state.apply(planner.attributes(state.select(),{opacity:.3}));
  for (const t of [1,2]) {
    const output=await render(edited,t);
    assert.match(output,/opacity="0.3"/);
    assert.ok(output.includes('x="'+(t*2)+'"'));
  }
});
test('a static renderer does not require a clock for a paint edit',async()=>{
  const state=await bind('export function frameSVG(){return `<svg><circle fill="red"/></svg>`}');
  assert.match(await render(state.apply(planner.attributes(state.select(),{fill:'blue'})),0),/fill="blue"/);
});
test('two method calls producing the same iterator retain distinct member paths',async()=>{
  const src='const draw={batch(x){return Array.from({length:2},(_,i)=>`<circle cx="${x+i}"/>`).join("")}};'+
    'export function frameSVG(t){return "<svg>"+draw.batch(0)+draw.batch(10)+"</svg>"}';
  const state=await bind(src);
  const paths=state.nodes.map(n=>[n.origin.callsiteIndices,n.origin.iterationIndex]);
  assert.equal(new Set(paths.map(p=>JSON.stringify(p))).size,4);
  assert.deepEqual(paths.map(p=>p[1]),[0,1,0,1]);
  const result=state.apply(planner.attributes(state.select(3),{opacity:.35}));
  assert.equal(await render(result,1),'<svg><circle cx="0"/><circle cx="1"/><circle cx="10"/><circle cx="11" opacity="0.35"/></svg>');
});

for (const [kind,code] of [
  ['cancelled CSS','<style>#tile{animation:pulse 1s} #tile{animation:none} @keyframes pulse{from{opacity:0}to{opacity:1}}</style>'],
  ['dormant WAAPI','<script>if(false) document.getElementById("tile").animate([{opacity:0},{opacity:1}],{duration:1000})</script>']
]) test(kind+' does not create an active runtime track',async()=>{
  const state=await bind('<svg><rect id="tile"/></svg>'+code,{entry:'index.html'});
  assert.equal(state.tracks.length,0);
  assert.equal(state.properties().find(p=>p.propertyKey==='opacity').capabilities.editTrack,false);
});

const smil='<svg><circle id="dot"><animate attributeName="opacity" values="0;.3;1" dur="1s" '+
  'repeatCount="indefinite" calcMode="spline" keyTimes="0;0.4;1" keySplines=".2 .1 .6 .9;.4 .2 .8 .7"/></circle></svg>';
test('SMIL seeks into the requested iteration without changing its simple duration',async()=>{
  const state=await bind(smil,{entry:'art.svg',time:2.5});
  const next=state.apply(state.motion({mechanism:'svgSMIL',time:2.5,value:.55}));
  assert.match(next,/dur="1s"/);
  assert.match(next,/keyTimes="0;0.4;0.5;1"/);
  assert.match(next,/values="0;.3;0.55;1"/);
});
for (const index of [1,2]) test('SMIL incoming handle '+index+' edits only the previous interval',async()=>{
  const state=await bind(smil,{entry:'art.svg'});
  const keyframeId=state.tracks[0].keyframes[index].id;
  const next=state.apply(state.motion({mechanism:'svgSMIL',action:'setEase',time:undefined,keyframeId,
    inInterp:'bezier',inEase:{speed:0,influence:.25}}));
  const splines=next.match(/keySplines="([^"]*)"/)[1].split(';').map(s=>s.split(' ').map(Number));
  const expected=[[.2,.1,.6,.9],[.4,.2,.8,.7]];
  expected[index-1].splice(2,2,.75,1);
  assert.deepEqual(splines,expected);
});
test('a rotating object can still receive independent translation',async()=>{
  const state=await bind('<svg><rect id="tile"><animateTransform attributeName="transform" type="rotate" '+
    'values="0;90" begin="0s" dur="3s"/></rect></svg>',{entry:'art.svg',time:1});
  const transform=state.properties().find(p=>p.propertyKey==='transform');
  assert.equal(transform.capabilities.createTrack,true);
  const next=state.apply(state.motion({propertyKey:'transform',value:'translate(5 0)',action:'upsert'}));
  assert.match(next,/type="rotate" values="0;90"/);
  assert.match(next,/animateMotion|type="translate"/);
});

test('X3 imported cached return and local shadow resolve to one outer consumer',async()=>{
  const helper='let count=0; function draw(){ count++; return `<circle cx="12"/>` } const stamp=draw(); '+
    'export const total=()=>count; export function pick(){return stamp}';
  const entry='scene.mjs';
  const src='import {pick as emit,total} from "./draw.mjs"; const pack={mark:emit()};'+
    'export function frameSVG(t){const stamp="<rect width=\'5\'/>"; return "<svg>"+pack.mark+(t>1?pack.mark:"")+stamp+total()+"</svg>"}';
  const files={[entry]:src,'draw.mjs':helper};
  const run=async files=>evaluate(files[entry].replace('./draw.mjs','data:text/javascript,'+encodeURIComponent(files['draw.mjs'])));
  const trace=instrumentSnapshotFiles(files,'data-trace');
  const output=(await run(trace.files)).frameSVG(0);
  const [index,...callsiteIndices]=output.match(/<circle[^>]* data-trace=["']([\d:]+)/)[1].split(':').map(Number);
  const session={project:{entry,workspace:{files,revision:2}},originTable:trace.originTable,shots:[]};
  bindFrame(session,{revision:2,time:0,nodes:[{id:'a',permanentId:'one',tag:'circle',runtime:true,origin:{revision:2,index,callsiteIndices}}]});
  const {evidence}=command(session,'property.set',{layerId:'a'});
  const plan=planner.attributes(evidence,{opacity:.3});
  assert.ok(plan.ok,plan.reason);
  assert.ok(plan.edits.every(e=>e.file===entry));
  const next=await run({...files,[entry]:applyRanges(src,plan.edits,entry)});
  for(const t of [0,2,0,2]){
    assert.equal(next.frameSVG(t),'<svg><circle cx="12" opacity="0.3"/>'+(t>1?'<circle cx="12"/>':'')+"<rect width='5'/>1</svg>");
  }
});

test('P0-01 a composite with an optional member cannot fall back onto the shared inner call',async()=>{
  const src='const dot=x=>`<circle cx="${x}"/>`; function run(x){return dot(x)+(x>5?dot(x+1):"")}'+
    'export const frameSVG=t=>"<svg>"+run(1)+(t>1?run(12):"")+"</svg>"';
  const state=await bind(src);
  const plan=planner.attributes(state.select(),{opacity:.3});
  if (plan.ok) assert.equal(await render(state.apply(plan),2),
    '<svg><circle cx="1" opacity="0.3"/><circle cx="12"/><circle cx="13"/></svg>');
  else assert.ok(plan.reason);
});

test('P0-02 conflicting shots also require an explicit scope',async()=>{
  const src='export function frameSVG(t){return `<svg><rect fill="red"/></svg>`}';
  const state=await bind(src,{time:.6,shots:[{id:'A',start:0,end:1},{id:'B',start:.4,end:2}]});
  assert.equal(planner.attributes(state.select(),{fill:'blue'}).ok,false);
  assert.equal(state.motion({value:.6}).ok,false);
});

for (const value of ['dot(t)','`<circle cx="${t}"/>`','dot(t)+dot(t+1)']) test('P0-01 repeated local const uses are isolated: '+value,async()=>{
  const src='const dot=x=>`<circle cx="${x}"/>`; export function frameSVG(t){const mark='+value+
    ';return "<svg>"+mark+(t>1?mark:"")+"</svg>"}';
  const state=await bind(src);
  const result=state.apply(planner.attributes(state.select(),{opacity:.4}));
  for(const t of [2,0,2]) assert.equal(await render(result,t),(await render(src,t)).replace('/>',' opacity="0.4"/>'));
});
test('P0-01 local cached member written after its initial declaration cannot be sampled as a stable source',async()=>{
  const src='const dot=x=>`<circle cx="${x}"/>`; const box={dot:dot(1)};'+
    'export function frameSVG(t){if(t>1)box.dot=dot(9);return "<svg>"+box.dot+"</svg>"}';
  const state=await bind(src);
  assert.equal(planner.attributes(state.select(),{opacity:.4}).ok,false);
});

test('property observations are taken from the bound frame before request hints',async()=>{
  const state=await bind('<svg><rect x="4" opacity=".1"/></svg>',{entry:'art.svg'});
  const ev=state.select();
  ev.node.computedStyles={opacity:'0.25'};
  const {properties}=inspectLayerProperties({files:ev.files,entry:ev.entry,evidence:ev,frame:state.frame,layerId:ev.layerId,
    acorn,postcss,computedStyles:{opacity:'0.8'},svgAttrs:{x:'34'}});
  assert.equal(properties.find(p=>p.propertyKey==='x').currentValue,'4');
  assert.equal(properties.find(p=>p.propertyKey==='opacity').currentValue,'0.25');
});

for (const [name,shape] of [
  ['inline CSS','<rect style="x:20px" width="8" height="6"/>'],
  ['changing width','<rect width="${8+seconds}" height="6"/>'],
  ['animated radius','<circle r="${2*seconds+1}"/>']
]) test('P0-03 arbitrary replacement preserves '+name,async()=>{
  const state=await bind('export function frameSVG(seconds){return `<svg>'+shape+'</svg>`}');
  assert.equal(planner.attributes(state.select(),{d:'M1 0L0 6Z'},{convertToPath:true}).ok,false);
});

test('P0-03 an explicit anchor change composes with the live position and size exactly once',async()=>{
  const source='let n=0;export const count=()=>n;export function frameSVG(t){n++;return `<svg><rect x="${10+t*20}" y="1" width="${8+t}" height="6"/></svg>`}';
  const state=await bind(source);
  const next=state.apply(planner.attributes(state.select(),{d:'M11 1 L18 1 L18 7 L10 7 Z'},
    {convertToPath:true,pathBasis:'M10 1 L18 1 L18 7 L10 7 Z'}));
  const movie=await evaluate(next);
  for (const t of [2,0,1,2]) {
    const d=movie.frameSVG(t).match(/\bd="([^"]+)"/)[1];
    assert.deepEqual(d.match(/[+-]?[\d.]+/g).map(Number),[11+20*t,1,18+21*t,1,18+21*t,7,10+20*t,7]);
  }
  assert.equal(movie.count(),4);
  assert.ok(next.includes('10+t*20') && next.includes('8+t'));
});
test('P0-03 animated path edits require compatible commands and a matching basis',async()=>{
  const source='export function frameSVG(t){return `<svg><path d="M${t},0 L${20+t},20"/></svg>`}';
  const state=await bind(source), ev=state.select();
  assert.equal(planner.attributes(ev,{d:'M1 0L20 20'}).ok,false);
  assert.equal(planner.attributes(ev,{d:'M1 0L20 20'},{pathBasis:'M2 0L20 20'}).ok,false);
  const next=state.apply(planner.attributes(ev,{d:'M1 0L20 20'},{pathBasis:'M0 0L20 20'}));
  const output=await render(next,3);
  assert.deepEqual(output.match(/[\d.]+/g).map(Number),[4,0,23,20]);
});
test('P0-03 static geometry remains convertible when the surrounding transform moves',async()=>{
  const source='export function frameSVG(t){return `<svg><rect transform="translate(${t})" x="1" width="7" height="4"/></svg>`}';
  const state=await bind(source);
  const next=state.apply(planner.attributes(state.select(),{d:'M0 0L8 0L8 4Z'},{convertToPath:true}));
  assert.match(await render(next,2),/<path transform="translate\(2\)"/);
});

test('X4 reference cycles terminate without authorizing an unrelated same-name definition',async()=>{
  const source='<svg><symbol id="glyph"><path id="mark" d="M0 0"/><use id="inner" href="#outer"/></symbol>'+
    '<use id="outer" href="#glyph"/></svg>';
  const extra={'other.svg':'<svg><path id="mark" d="M1 1"/><use id="foreign" href="#mark"/></svg>'};
  const state=await bind(source,{entry:'drawing.svg',extra});
  const info=planner.scope(state.select(),state.frame);
  assert.equal(info.canLocal,false);
  assert.equal(info.canGlobal,false);
  assert.match(info.reason,/循环|环路/);
  assert.ok(info.affectedObjects.includes('outer') && !info.affectedObjects.includes('foreign'));
});
test('X4 definition scopes include a linked document but not local homonyms',async()=>{
  const extra={'poster.svg':'<svg><use id="linked" href="assets/mark.svg#dot"/><circle id="dot"/><use id="other" href="#dot"/></svg>'};
  const state=await bind(shared,{entry:'assets/mark.svg',extra});
  const info=planner.scope(state.select(),state.frame);
  assert.equal(info.canGlobal,true);
  assert.deepEqual(info.affectedObjects.sort(),['a','b','dot','linked']);
});
test('P0-04 a shared mask reaches inline CSS, style rules and transitive owners',async()=>{
  const source='<svg><mask id="frost"><circle id="spot" r="2"/></mask><style>.cloud{mask:url("#frost")}</style>'+
    '<rect id="a" style="mask:url(#frost)"/><rect id="b" class="cloud"/><use id="ref" href="#b"/></svg>';
  const state=await bind(source,{entry:'art.svg'});
  const scope=planner.scope(state.select(),state.frame);
  assert.deepEqual(scope.affectedObjects.sort(),['a','b','ref','spot']);
  assert.equal(scope.requiresChoice,true);
  const both=planner.attributes(state.select(),{fill:'green'},{scope:'global'});
  assert.equal(state.apply(both),source.replace('r="2"','r="2" fill="green"'));
});
test('P0-04 delete checks the whole subtree and permits removal with all its consumers',()=>{
  const source='<svg><g id="parent"><path id="icon" d="M0 1"/></g><use id="copy" href="#icon"/></svg>';
  const files={'scene.svg':source};
  assert.equal(layers.planDeleteLayers({files,layerIds:['parent']}).ok,false);
  const plan=layers.planDeleteLayers({files,layerIds:['parent','copy']});
  assert.ok(plan.ok,plan.reason);
  assert.equal(applyRanges(source,plan.edits,'scene.svg'),'<svg></svg>');
});

test('P0-06 an inner table shadows the outer export and no inactive track is invented',async()=>{
  const source='export const data={o:{keys:[{t:0,v:0.19}]}};'+
    'export function frameSVG(now){const data={o:{keys:[{t:0, /* local */ v:0.27, note:"A\\nB",},]}};'+
    'const get=(key,t)=>data[key].keys[0].v;return `<svg><circle opacity="${get("o",now)}"/></svg>`}';
  const state=await bind(source);
  assert.equal(state.tracks.length,1);
  const edited=state.apply(state.motion({action:'update',keyframeId:state.tracks[0].keyframes[0].id,value:.71}));
  assert.equal(edited,source.replace('v:0.27','v:0.71'));
  assert.equal((await evaluate(edited)).data.o.keys[0].v,.19);
  assert.match(await render(edited,0),/opacity="0.71"/);
  const procedural=source.replace('data[key].keys[0].v','Math.sin(t)');
  assert.equal((await bind(procedural)).tracks.length,0);
});

test('P0-06 the new user track preserves a procedural expression once and restores it on removal',async()=>{
  const source='let n=0;export const count=()=>n;function pulse(t){n++;return t/8}'+
    'export function frameSVG(now){return `<svg><rect x="${now*2}" opacity="${pulse(now)}"/></svg>`}';
  const initial=await bind(source);
  assert.equal(initial.tracks.length,0);
  const a=initial.apply(initial.motion({action:'create',value:.2}));
  assert.doesNotMatch(a,/__motifKeyframes|motif:keyframes|__motifEval/);
  const middle=await bind(a);
  assert.equal(middle.tracks.length,1);
  const b=middle.apply(middle.motion({action:'upsert',time:2,value:.8}));
  const out=await evaluate(b);
  for (const [i,t] of [1,2,0,1].entries()) {
    assert.equal(out.frameSVG(t),'<svg><rect x="'+t*2+'" opacity="'+[.2,.5,.8][t]+'"/></svg>');
    assert.equal(out.count(),i+1);
  }
  const end=await bind(b);
  const restored=end.apply(end.motion({action:'delete',keyframeIds:end.tracks[0].keyframes.map(k=>k.id)}));
  assert.match(restored,/opacity="\$\{pulse\(now\)\}"/);
  assert.equal((await bind(restored)).tracks.length,0);
  for (const t of [1,0,3]) assert.equal(await render(restored,t),await render(source,t));
});

test('P0-06 shared storage consumed in a later branch is not an independent key',async()=>{
  const source=legacy.replace('return `<svg>', 'if(t>=2)return `<svg><rect opacity="${__motifEval("dot:opacity", t, 0)}"/></svg>`;return `<svg>');
  const state=await bind(source);
  assert.equal(state.tracks.length,1);
  const local=state.motion({action:'update',keyframeId:'k',value:.7});
  if (!local.ok) return assert.match(local.reason,/共享|使用|独立|范围/);
  assert.equal(await render(state.apply(local),2),await render(source,2));
});


for (const [mode,body] of [
  ['ternary','return "<svg>"+(t<10?pair(1):pair(20))+"</svg>"'],
  ['early return','if(t<10)return "<svg>"+pair(1)+"</svg>";return "<svg>"+pair(20)+"</svg>"'],
  ['forwarder','return "<svg>"+(t<10?outer(1):outer(20))+"</svg>"']
]) test('P0-01 mutually exclusive '+mode+' uses are separate consumers',async()=>{
  const source='const dot=x=>`<circle cx="${x}" r="2"/>`;'+
    'function pair(x){return dot(x)+(x>5?dot(x+1):"")}'+
    (mode==='forwarder'?'function outer(x){return "<g>"+pair(x)+"</g>"}':'')+
    'export function frameSVG(t){'+body+'}';
  const state=await bind(source);
  const plan=planner.attributes(state.select(),{opacity:.3});
  if (plan.ok) {
    assert.equal(await render(state.apply(plan),10),await render(source,10));
    assert.match(await render(state.apply(plan),0),/opacity="0.3"/);
  } else assert.ok(plan.reason);
});
for (const [mode,value] of [['object','pair(10)'],['literal','`<circle cx="22"/>`']])
  test('P0-01 cached local '+mode+' property isolates the read at ten seconds',async()=>{
    const source='const dot=x=>`<circle cx="${x}" r="2"/>`;function pair(x){return dot(x)+dot(x+1)}'+
      'export function frameSVG(t){const box={cache:'+value+'};return "<svg>"+box.cache+(t>=10?box.cache:"")+"</svg>"}';
    const state=await bind(source);
    const result=state.apply(planner.attributes(state.select(),{opacity:.3}));
    for (const time of [0,10,11,0]) assert.equal(await render(result,time),
      (await render(source,time)).replace('/>',' opacity="0.3"/>'));
  });
for (const [kind,use] of [['literal','`<use id="q" href="#dot"/>`'],['constant','`<use id="q" href="#${id}"/>`'],
  ['escaped','"<use id=\\"q\\" href=\\"#dot\\"/>"'],['unknown','`<use id="q" href="#${lookup(t)}"/>`']])
  test('P0-04 inactive '+kind+' reference still participates in the scope',async()=>{
    const source='const id="dot",lookup=t=>t>2?"dot":"other"; export const frameSVG=t=>'+
      '`<svg><circle id="dot" r="2"/>${t>3?'+use+':""}</svg>`';
    const state=await bind(source);
    const ev=state.select(),scope=planner.scope(ev,state.frame);
    assert.equal(planner.attributes(ev,{opacity:.6}).ok,false);
    if (kind==='unknown') assert.ok(ev.references.unknown);
    else assert.ok(scope.requiresChoice && scope.affectedObjects.includes('q'));
  });


for (const [name,body] of [
  ['dynamic style','return `<svg><rect x="10" width="8" height="6" style="${t>5?`x:${t}px`:""}"/></svg>`'],
  ['unquoted attributes','return `<svg><rect width="8" height="6" ${t>5?`x="${t}"`:""}/></svg>`'],
  ['selector migration','return `<svg><style>.late{x:42px}</style><rect x="10" width="8" height="6" class="${t>5?"late":""}"/></svg>`'],
  ['postprocessing','let art=`<svg><rect x="10" width="8" height="6"/></svg>`; return t>5?art.replace(\'x="10"\',\'x="50"\'):art']
]) test('P0-03 conversion refuses '+name+' with later geometry ownership',async()=>{
  const source='export function frameSVG(t){'+body+'}';
  const state=await bind(source);
  const plan=planner.attributes(state.select(),{d:'M11 0L18 0L18 6L10 6Z'},{convertToPath:true});
  assert.equal(plan.ok,false);
  assert.ok(plan.reason);
});


for (const [name,init,read] of [
  ['nested object','const box={nested:{cache:pair(t)}}','box.nested.cache'],
  ['immutable array','const rows=[pair(t)]','rows[0]'],
  ['immutable alias','const box={v:pair(t)},saved=box.v','saved'],
  ['literal in array','const rows=[`<circle cx="${t}"/>`]','rows[0]']
]) test('P0-01 '+name+' selects an immutable read of the returned string',async()=>{
  const source='const dot=x=>`<circle cx="${x}"/>`; const pair=x=>dot(x)+dot(x+1);'+
    'export function frameSVG(t){'+init+';return "<svg>"+'+read+'+(t>=10?'+read+':"")+"</svg>"}';
  const state=await bind(source);
  const result=state.apply(planner.attributes(state.select(),{opacity:.3}));
  for (const time of [0,10,11,0]) assert.equal(await render(result,time),
    (await render(source,time)).replace('/>',' opacity="0.3"/>'));
});
for (const [name,body] of [
  ['forwarded','return "<svg>"+reuse(dot(t),t)+"</svg>"'],
  ['mutable local','let mark=dot(t); if(t>15)mark=dot(2);return "<svg>"+mark+(t>=10?mark:"")+"</svg>"'],
  ['destructured','const [mark]=[dot(t)];return "<svg>"+mark+(t>=10?mark:"")+"</svg>"'],
  ['mutable member','const box={};box.cache=dot(t);return "<svg>"+box.cache+(t>=10?box.cache:"")+"</svg>"'],
  ['returned argument','const box={v:dot(t)};return "<svg>"+reuse(box.v,t)+"</svg>"'],
  ['reused literal','const x=`<circle cx="${t}"/>`;return "<svg>"+reuse(x,t)+"</svg>"']
]) test('P0-01 '+name+' does not edit an escaping producer without an isolated consumer',async()=>{
  const source='const dot=x=>`<circle cx="${x}"/>`;function reuse(v,t){return v+(t>8?v:"")}'+
    'export function frameSVG(t){'+body+'}';
  const state=await bind(source);
  const plan=planner.attributes(state.select(),{opacity:.3});
  if (!plan.ok) return assert.ok(plan.reason);
  const result=state.apply(plan);
  for (const time of [0,10,11,0]) assert.equal(await render(result,time),
    (await render(source,time)).replace('/>',' opacity="0.3"/>'));
});


test('P0-03 omitted blank default attributes preserve a moving shape without admitting a computed attribute bag',async()=>{
  const draw='const box=(x,extra="")=>`<rect x="${x}" width="5" height="4" ${extra}/>`;';
  for (const arg of ['',',t>5?\'style="x:20px"\':""']) {
    const source=draw+'export const frameSVG=t=>"<svg>"+box(10+t'+arg+')+"</svg>"';
    const state=await bind(source);
    const plan=planner.attributes(state.select(),{d:'M11 0L15 0L15 4L10 4Z'},
      {convertToPath:true,pathBasis:'M10 0L15 0L15 4L10 4Z'});
    if (arg) assert.equal(plan.ok,false);
    else assert.match(await render(state.apply(plan),2),/M13 0/);
  }
});


const withClock=(kind='Animation',override={},add=true)=>({
  kind,id:'clip',name:kind==='CSSAnimation'?'fade':undefined,playState:'paused',playbackRate:1,
  computedTiming:{duration:2000,delay:500,localTime:3500,progress:.5,currentIteration:1,direction:'reverse',
    iterations:3,activeDuration:6000,...override},
  keyframes:[0,.5,1].map((offset,i)=>({computedOffset:offset,properties:{opacity:String([0,.3,1][i]),...(add?{strokeWidth:i+1+'px'}:{})},
    easing:'cubic-bezier(.1, .2, .6, .8)'}))
});
const nativeScene=(kind,extra=true)=>{
  const easing='cubic-bezier(.1, .2, .6, .8)';
  const stops=[0,.3,1];
  const code=kind==='CSSAnimation'?
    '<style>#tile{animation:fade 2s .5s 3 reverse}@keyframes fade{'+stops.map((n,i)=>
      i*50+'%{opacity:'+n+';'+(extra?'stroke-width:'+(i+1)+'px;':'')+'animation-timing-function:'+easing+'}').join('')+'}</style>':
    '<script>document.getElementById("tile").animate(['+stops.map((n,i)=>
      '{opacity:/*keep*/'+n+','+(extra?'strokeWidth:"'+(i+1)+'px",':'')+'easing:"'+easing+'"}').join(',/* boundary */')+
    '],{id:"clip",duration:2000,delay:500,iterations:3,direction:"reverse"})</script>';
  return '<svg><rect id="tile"/></svg>'+code;
};
for (const [kind,mechanism] of [['CSSAnimation','cssKeyframes'],['Animation','waapi']]) {
  test('X5 '+kind+' rejects a shared easing and preserves the sibling on a value edit',async()=>{
    const source=nativeScene(kind);
    const state=await bind(source,{entry:'index.html',time:3.5,effects:[withClock(kind)]});
    const track=state.tracks.find(t=>t.propertyKey==='opacity');
    assert.ok(track?.editable);
    const ease=state.motion({mechanism,action:'setEase',time:undefined,keyframeId:track.keyframes[1].id,
      inInterp:'bezier',inEase:{speed:0,influence:.25}});
    assert.equal(ease.ok,false);
    assert.match(ease.reason,/共享|其他属性/);
    const edit=state.apply(state.motion({mechanism,time:3.5,value:.7}));
    assert.equal(edit,source.replace(/(opacity:(?:\/\*keep\*\/)?)0\.3/,'$10.7'));
  });
  test('X5 '+kind+' reverse incoming tangent writes the mirrored original outgoing interval',async()=>{
    const source=nativeScene(kind,false);
    const state=await bind(source,{entry:'index.html',time:3.5,effects:[withClock(kind,{},false)]});
    const track=state.tracks[0];
    assert.deepEqual(track.keyframes.map(k=>k.rawValue),['1','0.3','0']);
    const next=state.apply(state.motion({mechanism,action:'setEase',time:undefined,keyframeId:track.keyframes[1].id,
      inInterp:'bezier',inEase:{speed:0,influence:.25}}));
    const curves=[...next.matchAll(/cubic-bezier\((.*?)\)/g)].map(m=>m[1].split(',').map(Number));
    assert.deepEqual(curves,[[.1,.2,.6,.8],[.25,0,.6,.8],[.1,.2,.6,.8]]);
  });
  test(kind+' reverse middle preset updates just the two adjacent handles',async()=>{
    const source=nativeScene(kind,false);
    const state=await bind(source,{entry:'index.html',time:3.5,effects:[withClock(kind,{},false)]});
    const next=state.apply(state.motion({mechanism,action:'setPreset',time:undefined,keyframeId:state.tracks[0].keyframes[1].id,
      inInterp:'bezier',outInterp:'bezier',inEase:{speed:0,influence:.25},outEase:{speed:0,influence:.25}}));
    const curves=[...next.matchAll(/cubic-bezier\((.*?)\)/g)].map(m=>m[1].split(',').map(Number));
    assert.deepEqual(curves,[[.1,.2,.75,1],[.25,0,.6,.8],[.1,.2,.6,.8]]);
    assert.equal(next.replace(/cubic-bezier\([^)]+\)/g,''),source.replace(/cubic-bezier\([^)]+\)/g,''));
  });
  test(kind+' active local time is independent of the project clock',async()=>{
    const state=await bind(nativeScene(kind),{entry:'index.html',time:10,
      effects:[{...withClock(kind,{localTime:3000,progress:.75}),playbackRate:.25}]});
    const next=state.apply(state.motion({mechanism,time:10,value:.65}));
    assert.match(next,kind==='Animation'?/offset:\s*0\.75/:/75%/);
  });
  test(kind+' idle effects cannot make the declaration editable',async()=>{
    const state=await bind(nativeScene(kind),{entry:'index.html',time:3.5,
      effects:[{...withClock(kind),playState:'idle'}]});
    assert.equal(state.tracks.length,0);
  });
}
test('a single live effect cannot authorize two identical WAAPI declarations',async()=>{
  const src=nativeScene('Animation');
  const state=await bind(src+src.slice(src.indexOf('<script>')),{entry:'index.html',effects:[withClock()]});
  assert.equal(state.tracks.some(t=>t.editable),false);
});
test('WAAPI author ids disambiguate same-time declarations and preserve all source comments',async()=>{
  const src=nativeScene('Animation');
  const code=src+src.slice(src.indexOf('<script>')).replace('id:"clip"','id:"elsewhere"');
  const state=await bind(code,{entry:'index.html',time:3.5,effects:[withClock()]});
  const owned=state.tracks.filter(t=>t.propertyKey==='opacity');
  assert.equal(owned.length,1);
  const next=state.apply(state.motion({mechanism:'waapi',value:.55}));
  assert.equal(next,code.replace('/*keep*/0.3','/*keep*/0.55'));
});
for (const [time,offset] of [[0,null],[.25,0],[1.25,0],[1.95,.7],[2.25,0],[3.25,null],[3.5,null]]) {
  test('SMIL delay and repeat boundaries at '+time,async()=>{
    const source=smil.replace('repeatCount="indefinite"','begin=".25s" repeatCount="3"');
    const state=await bind(source,{entry:'art.svg',time});
    const plan=state.motion({mechanism:'svgSMIL',time,value:.55});
    if (time===.25) return assert.match(state.apply(plan),/values="0\.55;\.3;1"/);
    if (offset===null) return assert.equal(plan.ok,false);
    const next=state.apply(plan);
    assert.ok(next.includes('dur="1s"') && next.includes('begin=".25s"'));
    assert.ok(next.includes(offset===0?'values="0.55;.3;1"':'keyTimes="0;0.4;0.7;1"'));
  });
}
test('SMIL refuses endpoint moves that would stretch a repeating clock, first incoming and last outgoing',async()=>{
  const state=await bind(smil,{entry:'art.svg',time:0});
  const [first,,last]=state.tracks[0].keyframes;
  const edit=(id,action,params)=>state.motion({mechanism:'svgSMIL',time:undefined,action,keyframeId:id,...params});
  assert.equal(edit(last.id,'move',{time:1.6}).ok,false);
  assert.equal(edit(first.id,'setEase',{inInterp:'linear'}).ok,false);
  assert.equal(edit(last.id,'setEase',{outInterp:'bezier'}).ok,false);
});
test('SMIL preceding and following handle speeds are in property units per second',async()=>{
  const state=await bind(smil,{entry:'art.svg'});
  const {toWireTrack}=require('../frame-evidence.cjs');
  const [a,b,c]=toWireTrack(state.tracks[0]).keyframes;
  assert.deepEqual(a.inEase,[]);
  assert.deepEqual(c.outEase,[]);
  assert.ok(Math.abs(b.inEase[0].speed-.1/.4*.3/.4)<1e-6);
  assert.ok(Math.abs(b.outEase[0].speed-.2/.4*.7/.6)<1e-6);
  assert.equal(b.inEase[0].influence,.4);
});


test('a frozen one-stop SMIL interval can be extended beyond its initial duration',async()=>{
  const src='<svg><circle id="tile"><animate attributeName="opacity" values="0.1" begin="1s" dur="1s" fill="freeze"/></circle></svg>';
  const state=await bind(src,{entry:'art.svg',time:4});
  const next=state.apply(state.motion({mechanism:'svgSMIL',value:.7}));
  assert.match(next,/begin="1s" dur="3s"/);
  assert.match(next,/keyTimes="0;1"/);
});
test('an additive rotation permits an independent translation and retains its own angular stops',async()=>{
  const rotation='<animateTransform additive="sum" attributeName="transform" type="rotate" values="0;90" dur="3s"/>';
  const state=await bind('<svg><rect id="tile">'+rotation+'</rect></svg>',{entry:'art.svg',time:1.5});
  assert.equal(state.properties().find(p=>p.propertyKey==='transform').capabilities.createTrack,true);
  assert.equal(state.tracks[0].propertyKey,'transform.rotation');
  const next=state.apply(state.motion({propertyKey:'transform',value:'translate(7 0)',action:'upsert'}));
  assert.ok(next.includes(rotation));
  const two=await bind(next,{entry:'art.svg',time:1.5});
  const edit=two.apply(two.motion({propertyKey:'transform.rotation',mechanism:'svgSMIL',value:'42'}));
  assert.match(edit,/type="rotate" values="0;42;90"/);
  assert.match(edit,/type="translate" additive="sum" values="7 0"/);
});
test('a WAAPI effect with a different property is never implicitly selected for insertion',async()=>{
  const kind='Animation';
  const state=await bind(nativeScene(kind,false),{entry:'index.html',time:3.5,effects:[withClock(kind,{},false)]});
  const track=state.tracks[0];
  const plan=state.motion({mechanism:'waapi',propertyKey:'stroke-width',value:'4px',sourceLocation:track.sourceLocation});
  assert.equal(plan.ok,false);
});
test('a WAAPI stop without current progress cannot silently become a global insertion',async()=>{
  const kind='Animation';
  const state=await bind(nativeScene(kind,false),{entry:'index.html',time:1,effects:[withClock(kind,{localTime:null,progress:null},false)]});
  assert.equal(state.motion({mechanism:'waapi',value:.71}).ok,false);
});
test('a current frame is required for live animation inspection',()=>{
  const session={requiresFrame:true,project:{entry:'index.html',workspace:{files:{'index.html':nativeScene('Animation')}}}};
  assert.throws(()=>command(session,'animation.inspect',{}),{code:'STALE_MAPPING'});
});
test('SMIL does not accept invalid handles or silently clamp impossible y coordinates',async()=>{
  const state=await bind(smil,{entry:'art.svg'});
  for (const outEase of [{speed:1,influence:3},{speed:'fast',influence:.2},{speed:-4,influence:.8}]) {
    const plan=state.motion({action:'setEase',mechanism:'svgSMIL',keyframeId:state.tracks[0].keyframes[0].id,
      time:undefined,outInterp:'bezier',outEase});
    assert.equal(plan.ok,false);
  }
});


const scriptMotion=(sampler,extra='',arg='t',declaration='')=>'const keys=[{t:0,v:.3},{t:1,v:.7}];'+declaration+
  'function sample(t){'+sampler+'}export function frameSVG(t){return `<svg><circle id="tile" opacity="${sample('+arg+')}"/>'+extra+'</svg>`}';
const stepped='return keys.findLast(k=>k.t<=t).v';

for (const [name,extra,declaration] of [
  ['hidden calculation','${t>9?`<rect x="${keys[0].v*90}"/>`:""}'],
  ['cached value','${t>9?`<rect x="${sample(t)*90}"/>`:""}'],
  ['aliased table','','const data=keys;export const authorData=data[0].v*90;'],
  ['aliased call','','const echo=sample;export function outside(t){return echo(t)*90}'],
  ['object alias','','const other={echo:sample};export const outside=t=>other.echo(t);']
]) test('P0-06 reject a JS sequence that escapes to '+name,async()=>{
  const state=await bind(scriptMotion(stepped,extra,'t',declaration));
  assert.equal(state.tracks.some(x=>x.editable),false);
  assert.equal(state.motion({action:'update',keyframeId:'key-0',value:.8,time:undefined}).ok,false);
});
for (const sampler of [
  'if(false) return keys[0].v; return .5+Math.sin(t)*.1',
  'return true? .5:keys[1].v',
  'return keys[0].v',
  'return 1;return keys[0].v;'
]) test('JS dead and non-temporal data has no active sequence: '+sampler,async()=>{
  const state=await bind(scriptMotion(sampler));
  assert.equal(state.tracks.length,0);
});
for (const [sampler,arg] of [[stepped,'t%1'],[stepped.replace('<=t','<=(t%1)'),'t']])
test('JS local modulo time at '+arg+' is mapped without changing the evaluator',async()=>{
  const src=scriptMotion(sampler,'',arg);
  const state=await bind(src,{time:2.5});
  assert.equal(state.tracks.length,1);
  const edited=state.apply(state.motion({time:2.5,value:.6}));
  assert.ok(edited.includes(sampler));
  for (const time of [.2,1.1,1.5,2.5,12.8]) assert.match(await render(edited,time),time%1<.5?/opacity="0.3"/:/opacity="0.6"/);
  assert.equal(state.motion({action:'setEase',time:undefined,keyframeId:'key-0',outInterp:'bezier'}).ok,false);
});
test('a non-project JS clock cannot implicitly move or extend the active table',async()=>{
  const state=await bind(scriptMotion(stepped,'','Math.sin(t)'),{time:2.5});
  const result=state.motion({value:.7,mechanism:'jsKeyframes'});
  assert.equal(result.ok,false);
});
test('CSS incoming handle preserves an inherited timing function and leaves subsequent rules unmodified',async()=>{
  const type='CSSAnimation';
  const src=nativeScene(type,false).replaceAll(';animation-timing-function:cubic-bezier(.1, .2, .6, .8)','').replace('3 reverse','3 normal cubic-bezier(.1, .2, .6, .8)');
  const state=await bind(src,{entry:'index.html',time:3.5,effects:[withClock(type,{direction:'normal'},false)]});
  const track=state.tracks[0];
  const next=state.apply(state.motion({mechanism:'cssKeyframes',action:'setEase',time:undefined,keyframeId:track.keyframes[1].id,
    inInterp:'bezier',inEase:{speed:0,influence:.25}}));
  assert.match(next,/0%\{opacity:0;\s*animation-timing-function:\s*cubic-bezier\(0\.1,\s*0\.2,\s*0\.75,\s*1\)\}/);
  assert.ok(next.endsWith(src.slice(src.indexOf('50%'))));
});

for (const read of ['t<2?read(a,t):read(b,t)','(read(a,t)+read(b,t))*.5']) {
  test('P0-06 two parameter environments cannot authorize the first JS sequence: '+read,async()=>{
    const src='const a=[{t:0,v:.2},{t:1,v:.8}],b=[{t:0,v:.3},{t:1,v:.7}];'+
      'const read=(points,t)=>points.findLast(p=>p.t<=t).v;const sample=t=>'+read+
      ';export const frameSVG=t=>`<svg><rect opacity="${sample(t)}"/></svg>`';
    const state=await bind(src,{time:12});
    assert.ok(!state.tracks.some(track=>track.editable));
  });
}
test('moving a key does not exchange author side effects, simple leaf edits remain available',async()=>{
  const src=scriptMotion(stepped).replace('const keys=','let count=0; const keys=').replace('v:.3','v:.3,label:++count').replace('v:.7','v:.7,label:++count');
  const state=await bind(src);
  const edit=payload=>state.motion({mechanism:'jsKeyframes',keyframeId:'key-0',...payload});
  assert.equal(state.apply(edit({action:'update',time:undefined,value:.55})),src.replace('v:.3','v:0.55'));
  assert.equal(edit({action:'move',time:3}).ok,false);
  assert.equal(edit({action:'delete',time:undefined}).ok,false);
});

for (const ends of [[0],[2],[0,1,2]]) test('a curve preset applies both available sides of '+ends.join(','),async()=>{
  const state=await bind(smil,{entry:'art.svg',time:.3});
  const ids=ends.map(i=>state.tracks[0].keyframes[i].id);
  const ease={speed:0,influence:.25};
  const next=state.apply(state.motion({mechanism:'svgSMIL',action:'setPreset',keyframeIds:ids,
    inInterp:'bezier',outInterp:'bezier',inEase:ease,outEase:ease,time:undefined}));
  const splines=next.match(/keySplines="([^"]*)"/)[1].split(';').map(s=>s.split(' ').map(Number));
  const expected=[[.2,.1,.6,.9],[.4,.2,.8,.7]];
  for (const i of ends) {
    if (i) expected[i-1].splice(2,2,.75,1);
    if (i<2) expected[i].splice(0,2,.25,0);
  }
  assert.deepEqual(splines,expected);
  assert.ok(next.includes('values="0;.3;1" dur="1s"'));
});
test('a preset cannot clear one side by sending an incomplete tangent or a single isolated key',async()=>{
  const state=await bind(smil,{entry:'art.svg'});
  const [first,,last]=state.tracks[0].keyframes;
  for (const payload of [{action:'setPreset',inInterp:'bezier'},{action:'setEase'}]) {
    assert.equal(state.motion({mechanism:'svgSMIL',time:undefined,keyframeId:first.id,...payload}).ok,false);
  }
  assert.equal(state.motion({mechanism:'svgSMIL',time:undefined,action:'setEase',
    keyframeId:last.id,outInterp:'linear',inInterp:'linear'}).ok,false);
});

const rowGroup='Array.from({length:2},(_,i)=>dot(i+1)).join("")';
const reuseCases=[
  ['repeat','','dot(1).repeat(t>10?2:1)'],
  ['cached repeat','const one=dot(1);','one.repeat(t>10?2:1)'],
  ['callback capture','const one=dot(1);','Array.from({length:t>10?2:1},()=>one).join("")'],
  ['return capture','const one=dot(1);const read=()=>one;','read()+(t>10?read():"")'],
  ['literal capture','const one=\'<circle cx="1" r="3"/>\'; const read=()=>one;','read()+(t>10?read():"")'],
  ['loop append','const one=dot(1);let out="";for(let n=0;n<(t>10?2:1);n++)out+=one;','out'],
  ['reused rows','',rowGroup+'.repeat(t>10?2:1)'],
  ['captured rows','const one='+rowGroup+';const read=()=>one;','read()+(t>10?read():"")'],
  ['repeating group separator','const one=dot(1);','Array(t>10?4:2).fill("").join(one)'],
  ['repeated document fragment','const one=dot(1);const make=()=>`<g>${one}</g>`;','make()+(t>10?make():"")'],
  ['safe factory','const emit=()=>dot(1);','emit()+(t>10?emit():"")',true],
  ['safe single consumption','const cache=dot(1);','cache',true],
  ['safe one use in a group','const cache=dot(1);','[cache,dot(5)].join("")',true]
];
for (const [name,init,body,required] of reuseCases) test('P0-01 consumer multiplicity of '+name,async()=>{
  const src='const dot=x=>`<circle cx="${x}" r="3"/>`;export function frameSVG(t){'+init+
    'return "<svg>"+('+body+')+"</svg>"}';
  const s=await bind(src),ev=s.select();
  const plan=planner.attributes(ev,{opacity:0.4});
  if (!plan.ok) {
    assert.ok(!required,plan.reason);
    assert.equal(s.motion({value:.4}).ok,false);
    assert.equal(planner.transform(ev,{delta:{dx:5}}).ok,false);
    return;
  }
  const edited=await evaluate(s.apply(plan));
  for (const t of [0,12,0,18]) assert.equal(edited.frameSVG(t),(await render(src,t)).replace('r="3"','r="3" opacity="0.4"'));
});

for (const guard of [
  'return .48 || keys.findLast(k=>k.t<=t).v',
  'return .48 ?? keys.findLast(k=>k.t<=t).v',
  'const enabled=false;if(enabled)return keys.findLast(k=>k.t<=t).v;return .48',
  'const disabled=true;if(!disabled)return keys.findLast(k=>k.t<=t).v;return .48',
  'const enabled=false;return enabled ? keys.findLast(k=>k.t<=t).v : .48'
]) test('author sampler excludes unreachable branch '+guard,async()=>{
  assert.equal((await bind(scriptMotion(guard))).tracks.length,0);
});
for (const write of ['cache=keys[0].v','if(t>9)cache=row.v','cacheObject.latest=row.v','push(row.v)']) {
  test('author sampler cannot write outside through '+write,async()=>{
    const src=scriptMotion('const row=keys.findLast(k=>k.t<=t);'+write+';return row.v',
      '${t>9?`<rect x="${cache+cacheObject.latest}"/>`:""}','t',
      'let cache=1;const cacheObject={latest:0};function push(value){cache=value}');
    const state=await bind(src);
    assert.equal(state.tracks[0]?.editable,false);
    assert.equal(state.motion({action:'update',keyframeId:'key-0',value:.25}).ok,false);
  });
}
test('author sampler lookup alone does not imply hold interpolation',async()=>{
  const state=await bind(scriptMotion('const a=keys.findLast(k=>k.t<=t),b=keys.find(k=>k.t>t);if(!b)return a.v;return a.v+(b.v-a.v)*(t-a.t)/(b.t-a.t)'),{time:.25});
  assert.equal(state.tracks[0].keyframes[0].outInterp,'linear');
  assert.ok(Math.abs(+state.tracks[0].playheadSample.value-.4)<1e-8);
  assert.equal((await bind(scriptMotion(stepped))).tracks[0].keyframes[0].outInterp,'hold');
});

test('WAAPI literal updates preserve author parentheses and comments on both sides',async()=>{
  const source=nativeScene('Animation',false).replace('/*keep*/0.3','(/*keep*/0.3 /*tail*/)');
  const state=await bind(source,{entry:'index.html',time:3.5,effects:[withClock('Animation',{},false)]});
  assert.equal(state.apply(state.motion({mechanism:'waapi',time:3.5,value:.55})),source.replace('0.3 /*tail*/','0.55 /*tail*/'));
});

for (const [name,other,side,privateTable] of [
  ['same key behind a different label',"sample('other',0,'tile')*90",'',false],
  ['different key behind the same label',"sample('tile',0,'other')*90",'',true],
  ['a constant alias for a distinct key',"sample('tile',0,peerKey)*90",'',true],
  ['conditional second consumer',"sample('other',0,switchKey())*90",'',false],
  ['publishing an object','27','Object.assign(snapshot,{value:row.v*90});',false],
  ['an aliased assign','27','const publish=Object.assign;publish(snapshot,{value:row.v*90});',false],
  ['a setter call','27','Reflect.set(snapshot,"value",row.v*90);',false],
  ['named helper with external side effects','27','publish(row);',false],
  ['pure helper computations','27','Math.max(0,Number(row.v));',true]
]) test('P0-06 resolve the actual evaluator use with '+name,async()=>{
  const src="const curves={tile:{keys:[{id:'k',t:0,v:.3},{id:'l',t:1,v:.7}]},other:{keys:[{id:'r',t:0,v:.9}]}};"+
    "const peerKey='other';const switchKey=()=>'tile';function publish(row){Object.assign(snapshot,{value:row.v*90})}"+
    "function sample(label,time,key){const row=curves[key].keys.findLast(k=>k.t<=time);"+side+"return row.v}"+
    "export const snapshot=/* keep */{value:"+other+"};"+
    'export function frameSVG(t){return `<svg><rect id="tile" opacity="${sample("tile",t,"tile")}"/></svg>`}';
  const state=await bind(src);
  const edit=state.motion({action:'update',time:undefined,keyframeId:'k',value:.6});
  assert.equal(edit.ok,privateTable,edit.reason);
  assert.equal(state.tracks[0].editable,privateTable);
  if (privateTable) {
    const next=state.apply(edit);
    assert.equal(next,src.replace('v:.3','v:0.6'));
    assert.deepEqual((await evaluate(src)).snapshot,(await evaluate(next)).snapshot);
  }
});

for (const [binding,editable] of [
  ['const number=Number;',true],
  ['const parse=Number,number=parse;',true],
  ['let recorded=0; const Number=v=>(recorded=v),number=Number;',false],
  ['let recorded=0,number=Number;number=v=>(recorded=v);',false],
  ['const number=Object.assign;',false]
]) test('P0-06 scalar converter respects lexical source: '+binding,async()=>{
  const src=scriptMotion('const a=keys.findLast(k=>k.t<=t),b=keys.find(k=>k.t>t);if(!b||a.t===t)return a.v;return number(a.v)+(number(b.v)-number(a.v))*(t-a.t)/(b.t-a.t)','','t',binding);
  const state=await bind(src);
  assert.equal(state.tracks[0]?.editable,editable);
  const edit=state.motion({action:'update',keyframeId:'key-0',value:.23});
  assert.equal(edit.ok,editable);
  if (editable) assert.equal(state.apply(edit),src.replace('v:.3','v:0.23'));
});

for (const [declaration,decode,editable] of [
  ['', 'String(v).split(",").map(Number)',true],
  ['const parse=Number;', 'String(v).split(",").map(parse)',true],
  ['', 'fields[1].split(",").map(Number)',true],
  ['let seen=0;const Number=x=>(seen=x);', 'String(v).split(",").map(Number)',false],
  ['let seen=0,parse=Number;parse=x=>(seen=x);', 'String(v).split(",").map(parse)',false],
  ['let seen=0;', '[{valueOf(){seen=v;return v}}].map(Number)',false],
  ['let seen=0;const custom={split(){return [{valueOf(){seen++;return 1}}]}};',
    'custom.split(",").map(Number)',false]
]) test('P0-06 a channel parser inside an author sampler respects callback ownership: '+declaration+decode,async()=>{
  const src=scriptMotion('const row=keys.findLast(k=>k.t<=t); channels(row.v); return row.v','','t',
    declaration+'function channels(v){const s=String(v).trim();const fields=s.match(/^(.+)$/);return '+decode+'}');
  const state=await bind(src);
  assert.equal(state.tracks[0]?.editable,editable);
  const edit=state.motion({action:'update',keyframeId:'key-0',value:.23});
  assert.equal(edit.ok,editable);
  if (editable) assert.equal(state.apply(edit),src.replace('v:.3','v:0.23'));
});

for (const base of ['${ /* opacity */ (".5") /* kept */ }','${.125 /* seconds */ + (t%2)/4}','${("phase", t/4)}']) {
  test('P0-06 deleting the last stop restores the original expression bytes '+base,async()=>{
    const source='export function frameSVG(t){return `<svg><rect opacity="'+base+'"/></svg>`}';
    const initial=await bind(source);
    const added=initial.apply(initial.motion({action:'create',value:.75}));
    const end=await bind(added);
    assert.equal(end.tracks.length,1);
    const restored=end.apply(end.motion({action:'delete',keyframeId:end.tracks[0].keyframes[0].id}));
    assert.equal(restored,source);
    assert.equal(await render(restored,1),await render(source,1));
  });
}

test('P0-06 a renamed, reformatted sampler remains editable without eating the new author comment',async()=>{
  const source='export function frameSVG(t){return `<svg><rect opacity="${t/4}"/></svg>`}';
  const initial=await bind(source);
  const first=await bind(initial.apply(initial.motion({action:'create',value:.2})));
  const text=first.apply(first.motion({action:'upsert',time:2,value:.7})).replaceAll('sampleMotion','curveValue')
    .replace('function curveValue(sequence, time, fallback) {','function curveValue(sequence,time,fallback){ /* revised */');
  assert.match(text,/revised/);
  const end=await bind(text);
  assert.equal(end.tracks.length,1);
  const changed=end.apply(end.motion({action:'update',time:2,keyframeId:end.tracks[0].keyframes[1].id,value:.85}));
  assert.equal(changed,text.replace('"v":0.7','"v":0.85'));
  assert.match(await render(changed,2),/opacity="0.85"/);
});

test('P0-06 removing a newly created track cannot silently remove another argument',async()=>{
  const source='export function frameSVG(t){return `<svg><rect opacity="${t/4}"/></svg>`}';
  const initial=await bind(source);
  const added=initial.apply(initial.motion({action:'create',value:.75}));
  const custom='let n=0;export const count=()=>n;'+added.replace(', (t/4))',', (t/4), ++n)');
  const end=await bind(custom);
  assert.equal(end.tracks.length,1);
  const plan=end.motion({action:'delete',keyframeId:end.tracks[0].keyframes[0].id});
  if(!plan.ok) return;
  const out=await evaluate(end.apply(plan));
  out.frameSVG(1);
  assert.equal(out.count(),1);
});

test('renamed locals and reformatted helper still address the original user track and every collinear stop',async()=>{
  const source='export function frameSVG(seconds){return `<svg><rect opacity="${.25 + .1*Math.sin(seconds)}"/></svg>`}';
  let text=source;
  for (const [time,value] of [[0,.1],[1,.3],[2,.5],[2.0001,.50001],[2.0002,.5],[3,.5]]) {
    const doc=await bind(text);
    text=doc.apply(doc.motion({action:'upsert',time,value}));
  }
  const renamed=text.replaceAll('sampleMotion','interpolate').replace(/\bsequence\b/g,'curveData')
    .replace(/\btime\b/g,'position').replace(/\bfallback\b/g,'initial')
    .replace('function interpolate(curveData, position, initial) {','function interpolate(curveData,\nposition,initial){')
    .replace('const keys=curveData.keys','const stops=curveData.keys')
    .replace(/(?<![."])\bkeys\b(?!")/g,'stops');
  const reopened=await bind(renamed);
  assert.equal(reopened.tracks.length,1);
  assert.equal(reopened.tracks[0].editable,true);
  assert.deepEqual(reopened.tracks[0].keyframes.map(k=>k.time),[0,1,2,2.0001,2.0002,3]);
  const after=reopened.apply(reopened.motion({action:'update',time:1,keyframeId:reopened.tracks[0].keyframes[1].id,value:.32}));
  assert.equal(after,renamed.replace('"v":0.3','"v":0.32'));
  assert.match(await render(after,2.0001),/opacity="0.50001"/);
  const shadow=renamed.replace('if (position<=stops[0].t)','if (position<=stops[0].t+1)');
  assert.notEqual(shadow,renamed);
  assert.ok(!(await bind(shadow)).tracks.some(t=>t.sequence?.owned));
});
