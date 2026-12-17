'use strict';

const {test}=require('node:test');
const assert=require('node:assert/strict');
const {inspect,prepare,command}=require('../operation-planner.cjs');
const {instrumentSnapshotFiles}=require('../runtime/poc/origin-tracer.cjs');
const {bindFrame,traceDocument}=require('../frame-evidence.cjs');
const {applyRanges}=require('../source-translator.cjs');
const {buildChecks}=require('../validation-plan.cjs');

const render=async(src,t=0)=>(await import('data:text/javascript,'+encodeURIComponent(src))).frameSVG(t);
const identity=[1,0,0,1,0,0];
async function scene(src,{entry='scene.svg',t=0,decorate=()=>{},shots=[],duration}={}) {
  const files={[entry]:src},revision='draft';
  const draft=instrumentSnapshotFiles(files,'data-test',duration?entry:undefined,duration);
  traceDocument(draft,entry,'data-test');
  const markup=entry==='scene.svg'?draft.files[entry]:await render(draft.files[entry],t);
  const nodes=[...markup.matchAll(/<(rect|circle|use)\b([^>]*)/g)].map(([,tag,attrs],i)=>{
    const fields=Object.fromEntries([...attrs.matchAll(/ ([\w:.-]+)=["']([^"']*)["']/g)].map(m=>m.slice(1)));
    const [index,...callsiteIndices]=fields['data-test'].split(':').map(Number);
    const origin={revision,index,callsiteIndices};
    if (fields['data-test-placement']!=null) origin.placementIndex=Number(fields['data-test-placement']);
    if (fields['data-test-peer']!=null) origin.iterationIndex=Number(fields['data-test-peer']);
    const node={id:'n'+i,permanentId:'p'+i,runtime:true,tag,elementPath:[i],origin,
      domId:fields.id,svgParentMatrix:identity,svgWorldMatrix:identity,
      svgAttrs:Object.fromEntries(Object.entries(fields).filter(([key])=>!key.startsWith('data-test'))),
      computedStyles:{opacity:'1',fill:'rgb(255, 0, 0)',translate:'none',scale:'none',rotate:'none'}};
    decorate(node,i);
    return node;
  });
  const session={project:{entry,workspace:{files,revision}},authorCues:shots,originTable:draft.originTable,
    transactions:{revision,assets:new Map(),version:{revision,documentId:'one',epoch:1}}};
  if (duration) session.trace=draft;
  bindFrame(session,{revision,nodes,timeTarget:shots.length?{kind:'cue'}:{kind:'instance'},time:t,duration});
  const read=(method,params)=>prepare(session,method,command(session,method,params)).read;
  const plan=(method,params)=>inspect(session,method,params);
  const property=(key,id='n0')=>read('property.inspect',{layerId:id}).properties.find(p=>p.propertyKey===key);
  const apply=({plan})=>{ assert.ok(plan.ok,plan.reason); return applyRanges(src,plan.edits,entry); };
  return {session,read,plan,property,apply,nodes};
}

test('an appearance preflight survives dictionary key reordering but not a changed value',async()=>{
  const state=await scene('<svg><rect id="tile" width="30" height="20"/></svg>');
  const paint=(appearance,planDigest)=>state.plan('vector.setAppearance',{objectId:'n0',appearance,planDigest});
  const first=paint({fill:'#123456',strokeWidth:2});
  assert.ok(first.option.ok,first.option.reason);
  const next=paint({strokeWidth:2,fill:'#123456'},first.option.digest);
  assert.deepEqual(next.option.properties,first.option.properties);
  assert.equal(state.apply(first),state.apply(next));
  assert.throws(()=>paint({strokeWidth:3,fill:'#123456'},first.option.digest),{code:'STALE_MAPPING'});
});

test('same action same decision: a CSS owner permits relative translation but rejects absolute replacement',async()=>{
  const src='<svg><style>rect{transform:rotate(30deg)}</style><rect width="30" height="20"/></svg>';
  const state=await scene(src,{decorate:n=>{
    n.matchedStyles={transform:'normal'};
    n.computedStyles.transform='matrix(0.866,0.5,-0.5,0.866,0,0)';
  }});
  const {capabilities:c}=state.property('transform');
  const absolute=state.plan('property.set',{layerId:'n0',key:'transform',value:'rotate(40)'});
  const relative=state.plan('edit.transform',{objectId:'n0',delta:{dx:7,dy:0}});
  assert.equal(absolute.option.ok,false);
  assert.equal(c.modify,absolute.option.ok);
  assert.equal(c.relative.translate,relative.option.ok);
  assert.ok(c.relative.translate);
  assert.match(state.apply(relative),/translate:\s*7px 0px/);
});
test('same action same decision: an inline CSS base can never be replaced via a shadowed SVG attribute',async()=>{
  const state=await scene('<svg><rect style="transform:rotate(30deg)"/></svg>');
  const action=state.plan('property.set',{layerId:'n0',key:'transform',value:'scale(2)'});
  assert.equal(action.plan.ok,false);
  assert.equal(state.property('transform').capabilities.modify,false);
});
test('same action same decision: inspector, timeline, curve and MCP select a particular effect',async()=>{
  const a='<animate attributeName="opacity" id="a" values="0;1" dur="2s"/>';
  const b=a.replace('id="a"','id="b"');
  const state=await scene('<svg><rect>'+a+b+'</rect></svg>',{t:1});
  const tracks=state.read('animation.inspect',{}).tracks;
  assert.equal(tracks.length,2);
  const input={layerId:'n0',action:'upsert',time:1,value:'0.4',propertyKey:'opacity'};
  const edit=params=>state.plan('animation.editKeyframe',{...input,...params});
  assert.equal(edit({}).option.ok,false);
  const chosen=tracks[1];
  const actual=state.apply(edit({trackId:chosen.id}));
  assert.ok(actual.includes(a));
  assert.match(actual,/id="b" values="0;0.4;1"/);
  assert.equal(state.apply(edit({trackId:chosen.id,sourceLocation:chosen.sourceLocation,mechanism:chosen.mechanism})),actual);
  assert.equal(edit({trackId:tracks[0].id,sourceLocation:chosen.sourceLocation}).option.ok,false);
  assert.equal(edit({trackId:chosen.id,propertyKey:'fill'}).option.ok,false);
});
test('a targetless or unrelated action cannot write a new track under an obsolete selection',async()=>{
  const state=await scene('<svg><rect/></svg>');
  const action={layerId:'n0',action:'upsert',time:0,value:'.2',propertyKey:'opacity'};
  assert.equal(state.plan('animation.editKeyframe',{...action,trackId:'removed'}).option.ok,false);
  assert.equal(state.plan('animation.editKeyframe',{...action,mechanism:'jsKeyframes'}).option.ok,false);
  assert.throws(()=>state.plan('animation.updateSomething',action),{code:'METHOD_NOT_FOUND'});
});
const marks='export function frameSVG(t){return "<svg>"+Array.from({length:3},(_,i)=>`<rect x="${t+i}"/>`).join("")+'+
  'Array.from({length:2},(_,i)=>`<rect x="${8+i}"/>`).join("")+"</svg>"}';
const entry='scene.mjs';
test('generator scope requires a complete proved rule and addresses only one of two adjacent ranges',async()=>{
  const shots=[{id:'A',start:0,end:1},{id:'B',start:1,end:2}];
  const state=await scene(marks,{entry,t:.2,shots});
  const input={layerId:'n1',key:'opacity',value:'.4'};
  const local=state.plan('property.set',input);
  const info=state.read('edit.scope',{layerId:'n1'});
  assert.ok(info.canLocal);
  assert.equal(info.canGenerator,true);
  assert.deepEqual(info.generatorObjects,['n0','n1','n2']);
  assert.deepEqual(local.option.targets,['n1']);
  assert.equal((await render(state.apply(local))).match(/opacity/g)?.length,1);
  const rule=state.plan('property.set',{...input,scope:'generator'});
  assert.deepEqual(rule.option.targets.toSorted(),info.generatorObjects);
  assert.deepEqual(rule.option.scopeInfo.affectedIntervals,[{start:0,end:1}]);
  const next=state.apply(rule);
  assert.equal(await render(next,1.5),await render(marks,1.5));
  assert.equal(await render(next,.5),'<svg><rect x="0.5" opacity=".4"/><rect x="1.5" opacity=".4"/><rect x="2.5" opacity=".4"/><rect x="8"/><rect x="9"/></svg>');
  const check=buildChecks({command:rule.input,method:'property.set',frame:state.session.frame,
    result:rule.plan,base:{files:{[entry]:marks}},edits:rule.plan.edits,shots});
  assert.deepEqual(check.targets.map(n=>n.runtimeId).toSorted(),info.generatorObjects);
  assert.equal(check.checks.length,3);
  const rebound=await scene(next,{entry,t:.6,shots});
  const one=rebound.apply(rebound.plan('property.set',{layerId:'n1',key:'fill',value:'blue'}));
  assert.equal((await render(one,.6)).match(/fill="blue"/g)?.length,1);
});
test('a locked generator peer blocks only the rule edit, never an unrelated individual',async()=>{
  const state=await scene(marks,{entry,decorate:(n,i)=>n.locked=i===0});
  const payload={layerId:'n1',key:'opacity',value:'.4'};
  assert.equal(state.plan('property.set',{...payload,scope:'generator'}).option.ok,false);
  assert.equal(state.plan('property.set',payload).option.ok,true);
  assert.equal(state.property('opacity','n0').capabilities.modify,false);
});
test('an unproven generated order cannot acquire a rule by having equal neighbors',async()=>{
  const src='export const frameSVG=t=>"<svg>"+[2,t,3].sort().map(x=>`<rect x="${x}"/>`).join("")+"</svg>"';
  const state=await scene(src,{entry});
  assert.equal(state.read('edit.scope',{layerId:'n1'}).canGenerator,false);
  assert.equal(state.plan('property.set',{layerId:'n1',key:'fill',value:'blue',scope:'generator'}).option.ok,false);
});
test('batch ancestor overlap and a repeated identity are rejected before a preview or edit',async()=>{
  const state=await scene('<svg><rect/><circle/></svg>',{decorate:(n,i)=>n.elementPath=i?[0,1]:[0]});
  for (const ids of [['n0','n0'],['n0','n1'],['n1','n0']])
    assert.throws(()=>state.plan('layer.delete',{layerIds:ids}),{code:'UNBOUND_STRUCTURE'});
});

const pulse='<svg><style>.pulse{animation:fade 1s linear both}@keyframes fade{from{opacity:0}to{opacity:1}}</style>'+
  '<rect class="pulse" id="a"/><rect class="pulse" id="b"/><circle/></svg>';
const pulseEffect={kind:'CSSAnimation',name:'fade',computedTiming:{duration:1000,delay:0,progress:.5,localTime:500},
  keyframes:[0,1].map(value=>({computedOffset:value,properties:{opacity:String(value)}}))};
async function sharedCSS(locked=false) {
  const state=await scene(pulse,{t:.5,decorate:(n,i)=>{
    if (i<2) n.runtimeAnimations=[pulseEffect];
    n.locked=locked && i===1;
  }});
  const track=state.read('animation.inspect',{}).tracks.find(t=>t.layerId==='n0');
  const action={action:'update',layerId:'n0',propertyKey:'opacity',value:'.2',trackId:track.id,
    keyframeId:track.keyframes[0].id,mechanism:'cssKeyframes'};
  return {state,track,plan:scope=>state.plan('animation.editKeyframe',{...action,scope})};
}
test('shared effect scope and capability describe the actual users of the selected source',async()=>{
  const {state,plan}=await sharedCSS();
  const blocked=plan();
  assert.equal(blocked.option.needsScopeConfirmation,true);
  assert.deepEqual(blocked.option.scopeInfo.affectedObjects,['n0','n1']);
  assert.equal(blocked.option.scopeInfo.canGlobal,true);
  assert.equal(blocked.option.scopeInfo.canLocal,false);
  const prop=state.property('opacity');
  assert.deepEqual(prop.affectedInstances,['n0','n1']);
  assert.equal(prop.capabilities.confirmShared,true);
  assert.equal(prop.capabilities.editTrack,true);
  const confirmed=plan('global');
  assert.equal(confirmed.option.ok,true);
  assert.deepEqual(confirmed.option.targets,['n0','n1']);
  assert.equal(state.apply(confirmed),pulse.replace('opacity:0','opacity:.2'));
});
test('a lock on another CSS effect owner blocks the write in every public plan',async()=>{
  const {state,track,plan}=await sharedCSS(true);
  assert.equal(plan('global').option.ok,false);
  assert.equal(state.property('opacity').capabilities.editTrack,false);
  assert.equal(track.editable,false);
});
test('selection follows native stop destinations even when source indices change',async()=>{
  const source='<svg><rect><animate attributeName="opacity" values="0;.2;.8;1" keyTimes="0;0.2;0.8;1" dur="1s"/></rect></svg>';
  const state=await scene(source);
  const [track]=state.read('animation.inspect',{}).tracks;
  const ids=track.keyframes.slice(1,3).map(k=>k.id);
  const result=state.plan('animation.editKeyframe',{layerId:'n0',trackId:track.id,propertyKey:'opacity',
    action:'copy',keyframeIds:ids,time:.1});
  assert.ok(result.option.ok,result.option.reason);
  assert.deepEqual(result.plan.response.selectionTimes,[.1,.7]);
});
test('a direct relative command reports its actual source ranges, identity and version',async()=>{
  const state=await scene('<svg><rect x="5" id="one"/><rect x="8" id="two"/></svg>');
  const {option,plan}=state.plan('edit.transform',{objectId:'n1',delta:{dx:8}});
  assert.deepEqual(option.version,state.session.transactions.version);
  assert.equal(option.identity[0].permanentId,'p1');
  assert.equal(option.identity[0].target,'n1');
  assert.deepEqual(option.ranges,plan.edits.map(({file,start,end})=>({file,start,end})));
  assert.equal(option.observedAt,0);
  assert.deepEqual(option.properties,['transform']);
});


test('only actual generator choices are offered for a property, including rule-specific style conflicts',async()=>{
  const a=await scene(marks,{entry});
  const expected=['n0','n1','n2'];
  assert.deepEqual(a.property('opacity','n1').capabilities.generatorObjects,expected);
  const b=await scene(marks,{entry,decorate:(n,i)=>{ if (!i) n.matchedStyles={opacity:'important'}; }});
  const decision=b.plan('property.set',{layerId:'n1',key:'opacity',value:'0.45',scope:'generator'});
  assert.equal(decision.option.ok,false);
  assert.equal(b.property('opacity','n1').capabilities.generatorObjects,undefined);
  assert.equal(b.property('opacity','n1').capabilities.modify,true);
});
test('a locked SVG use blocks a relative operation on the shared definition as well as its capability',async()=>{
  const a=await scene('<svg><rect id="item"/><use href="#item"/></svg>',{decorate:(n,i)=>{n.locked=!!i;}});
  const submit=a.plan('edit.transform',{objectId:'n0',delta:{dx:3},scope:'global'}).option;
  const caps=a.property('transform').capabilities;
  assert.equal(submit.ok,false);
  assert.equal(!!caps.relative?.translate,false);
});

for (const locked of [false,true]) test('track planning includes referenced users when locked='+locked,async()=>{
  const source='<svg><rect id="tile"><animate attributeName="opacity" values="0;1" dur="1s"/></rect><use href="#tile"/></svg>';
  const state=await scene(source,{decorate:(n,i)=>n.locked=locked && i===1});
  const [track]=state.read('animation.inspect',{}).tracks;
  const descriptor=state.property('opacity');
  const intent={action:'update',layerId:'n0',trackId:track.id,keyframeId:track.keyframes[0].id,propertyKey:'opacity',value:'.4'};
  const direct=state.plan('animation.editKeyframe',intent).option;
  const shared=state.plan('animation.editKeyframe',{...intent,scope:'global'}).option;
  assert.equal(direct.ok,false);
  assert.equal(shared.ok,!locked);
  assert.deepEqual(shared.targets.toSorted(),['n0','n1']);
  assert.equal(track.shared,true);
  assert.equal(track.editable,shared.ok);
  assert.equal(descriptor.capabilities.editTrack,shared.ok);
  assert.deepEqual(descriptor.affectedInstances.toSorted(),['n0','n1']);
});

for (const locked of [false,true]) test('expression changes bind all consumers before confirmation when locked='+locked,async()=>{
  const source='function item(x){return `<rect x="${x*2}"/>`}export function frameSVG(t){return "<svg>"+item(t)+item(t+1)+"</svg>"}';
  const state=await scene(source,{entry,decorate:(n,i)=>n.locked=locked && i===1});
  const field=state.property('x');
  const {file,start,end}=field.sourceLocation;
  const before=source.slice(start,end);
  assert.equal(before,'x*2');
  const action={propertyKey:'x',layerId:'n0',file,start,end,expected:before,replacement:'x*3'};
  const submit=scope=>state.plan('property.editExpression',{...action,scope});
  assert.equal(submit().option.ok,false);
  const plan=submit('global');
  assert.equal(plan.option.ok,!locked);
  assert.deepEqual(plan.option.targets.toSorted(),['n0','n1']);
  assert.deepEqual(plan.option.scopeInfo.affectedObjects.toSorted(),['n0','n1']);
  assert.equal(field.canExpressionWrite,!locked);
  assert.equal(field.capabilities.modify,true);
  if (!locked) assert.equal(state.apply(plan),source.replace('x*2','x*3'));
});
test('a shared effect has no authority over other nodes drawn by the same helper',()=>{
  const origin={file:'module.js',start:12,end:23}, nodes=['x','y','z'].map((id,i)=>({
    id,tag:'rect',runtime:true,elementPath:[i],hint:{origin}
  }));
  const frame={time:0,byId:new Map(nodes.map(n=>[n.id,n]))};
  const command={layerId:'x',propertyKey:'opacity',scope:'global',action:'update',
    evidence:{node:nodes[0],hint:{origin}}};
  const result={scopeInfo:{affectedObjects:['x','z']}};
  const checks=buildChecks({command,frame,method:'animation.editKeyframe',result,base:{files:{}}});
  assert.deepEqual(checks.targets.map(t=>t.runtimeId),['x','z']);
});

const animatedY='300 + Math.sin(seconds * 3) * 20';
const equation=(rhs=animatedY,other='')=>'export const duration=6;export function frameSVG(seconds){'+
  ' const height = '+rhs+'; return `<svg><rect id="ball" y="${height}" width="4" height="4"/>'+other+'</svg>` }';
test('a private numeric expression has editable operands and a read-only curve, but produces zero keyframes',async()=>{
  const source=equation();
  const state=await scene(source,{entry,t:2});
  const descriptor=state.property('y');
  assert.equal(descriptor.expressionText,animatedY);
  assert.equal(descriptor.canExpressionWrite,true);
  assert.deepEqual(descriptor.confirmedParams.map(p=>p.rawExpression),['300','3','20']);
  const curve=descriptor.calculation;
  assert.deepEqual([curve.start,curve.end,curve.time],[0,6,2]);
  assert.equal(curve.value,300+Math.sin(6)*20);
  assert.ok(curve.samples.length>=64);
  assert.equal(curve.samples[0],300);
  assert.equal(curve.samples.at(-1),300+Math.sin(18)*20);
  assert.deepEqual(state.read('property.inspect',{layerId:'n0'}).tracks,[]);
  const change=(range,expected,replacement)=>state.plan('property.editExpression',{layerId:'n0',propertyKey:'y',
    ...range,expected,replacement});
  const [base,freq,amp]=descriptor.confirmedParams.map(p=>p.sourceLocation);
  for (const [where,old,value] of [[base,'300','270'],[freq,'3','2.1'],[amp,'20','-0.1']]) {
    const adjusted=change(where,old,value);
    const expected=source.slice(0,where.start)+value+source.slice(where.end);
    assert.equal(state.apply(adjusted),expected);
    assert.deepEqual(adjusted.option.ranges,[{file:entry,start:where.start,end:where.end}]);
  }
  for (const value of ['1+1','1e500','42;','Math.random()','0x2a']) assert.equal(change(base,'300',value).option.ok,false);
  assert.equal(change({...base,start:source.indexOf('6'),end:source.indexOf('6')+1},'6','5').option.ok,false);
  const whole=change(descriptor.sourceLocation,animatedY,animatedY.replace('300','270'));
  assert.equal(state.apply(whole),source.replace('300','270'));
  assert.deepEqual(whole.option.ranges,[{file:entry,start:base.start,end:base.end}]);
});

test('a sampled curve cannot silently overwrite impulses or other uses of a shared binding',async()=>{
  const pulse='300 + (seconds>=2 && seconds<2.0001 ? 0.00001 : 0) + (seconds<3 ? seconds : 3)';
  const source=equation(pulse);
  const state=await scene(source,{entry,t:2.00005});
  const descriptor=state.property('y');
  assert.equal(descriptor.calculation.value,300+0.00001+2.00005);
  const base=descriptor.confirmedParams[0];
  const next=state.apply(state.plan('property.editExpression',{layerId:'n0',propertyKey:'y',...base.sourceLocation,
    expected:'300',replacement:'270'}));
  for (const t of [0,1.99,2,2.00009,2.0001,2.99999,3,5]) assert.equal(await render(next,t),await render(source.replace('300','270'),t));
  assert.equal(next,source.replace('300','270'));
  const other=await scene(equation(animatedY,'<circle cy="${height}"/>'),{entry,t:2});
  const shared=other.property('y');
  assert.equal(shared.expressionText,'height');
  assert.ok(!shared.confirmedParams.some(p=>p.editableLiteral));
  assert.equal(other.plan('property.editExpression',{layerId:'n0',propertyKey:'y',...base.sourceLocation,
    expected:'300',replacement:'270'}).option.ok,false);
});

test('numeric previews require the true root time, built-in math and finite results',async()=>{
  for (const source of [
    equation('300 + Math.random()*5'),
    equation().replace('const height', 'const Math={sin(x){return x}};const height'),
    equation('1/(seconds-3)'),equation('300 + String(seconds)'),
    equation().replace('const height','seconds=2;const height')
  ]) {
    const state=await scene(source,{entry,t:1});
    const descriptor=state.property('y');
    assert.ok(!descriptor.calculation);
    assert.ok(!descriptor.confirmedParams.some(p=>p.editableLiteral));
  }
});

test('preview a coefficient change against the observed clock without generating source or stops',async()=>{
  const source=equation();
  const state=await scene(source,{entry,t:3});
  const y=state.property('y'), base=y.confirmedParams[0].id;
  const read=values=>state.read('property.calculate',{layerId:'n0',propertyKey:'y',expected:animatedY,values});
  const preview=read({[base]:270});
  assert.equal(preview.value,270+Math.sin(9)*20);
  assert.equal(preview.samples[0],270);
  assert.equal(state.session.project.workspace.files[entry],source);
  assert.equal(state.property('y').calculation.value,300+Math.sin(9)*20);
  assert.throws(()=>read({bad:0}));
  assert.throws(()=>read({[base]:NaN}));
  assert.throws(()=>state.read('property.calculate',{layerId:'n0',propertyKey:'y',expected:'stale',values:{[base]:7}}));
});

test('manual offsets, clip moves, stretches and expression operands compose on one clock',async()=>{
  let src=equation();
  const inspectAt=t=>scene(src,{entry,t,duration:6});
  const add=async(t,y)=>{
    const view=await inspectAt(t);
    src=view.apply(view.plan('animation.editKeyframe',{layerId:'n0',propertyKey:'transform',
      action:'upsert',time:t,value:'translate(0 '+y+')'}));
  };
  const edit=async(t,action,values)=>{
    const view=await inspectAt(t);
    assert.equal(view.session.frame.intervals.length,1);
    const placementIds=view.session.frame.intervals.map(p=>p.id);
    src=view.apply(view.plan('timeline.edit',{action,placementIds,...values}));
  };
  await add(0,0);
  await add(2,-20);
  await edit(1,'trimEnd',{at:4});
  await edit(1,'move',{delta:1});
  await edit(2,'stretch',{at:3});
  const state=await inspectAt(1.5);
  const track=state.read('animation.inspect',{}).tracks[0];
  assert.ok(track.editable);
  assert.deepEqual(track.phase,{time:1.5,sourceTime:1,rate:2});
  const field=state.property('y');
  assert.equal(field.expressionText,animatedY);
  assert.equal(field.calculation.value,300+Math.sin(3)*20);
  assert.deepEqual([field.calculation.start,field.calculation.end],[1,3]);
  assert.equal(field.calculation.samples[0],300);
  src=state.apply(state.plan('property.editExpression',{layerId:'n0',propertyKey:'y',
    ...field.confirmedParams[0].sourceLocation,expected:'300',replacement:'270'}));
  await add(1.5,-18);
  const final=await inspectAt(1.5);
  assert.deepEqual(final.read('animation.inspect',{}).tracks[0].keyframes.map(k=>k.time/254016000000),[0,1,2]);
  for (const [t,local,dy] of [[1,0,0],[1.5,1,-18],[2,2,-20]]) {
    const svg=await render(src,t);
    assert.ok(svg.includes('y="'+(270+Math.sin(local*3)*20)+'"'),svg);
    assert.ok(svg.includes('transform="translate(0 '+dy+')"'),svg);
  }
  assert.equal((src.match(/function sampleMotion/g)??[]).length,1);
  assert.equal(await render(src,3),'<svg></svg>');
});

test('100 individual expression writes never regenerate the curve or the surrounding program',async()=>{
  let src=equation();
  for (let i=0;i<100;i++) {
    const state=await scene(src,{entry,t:2});
    const field=state.property('y'), base=field.confirmedParams[0];
    src=state.apply(state.plan('property.editExpression',{layerId:'n0',propertyKey:'y',
      ...base.sourceLocation,expected:base.rawExpression,replacement:i%2?'300':'270'}));
    assert.equal(src,i%2?equation():equation().replace('300','270'));
  }
});

test('a scripted transform retains its own movement, placement clock and original bytes after deleting the overlay',async()=>{
  const src=equation().replace('width="4"','transform="rotate(${seconds*10} 10 10)" width="4"');
  const current=await scene(src,{entry,t:1,duration:6});
  const input={layerId:'n0',propertyKey:'transform'};
  const first=current.apply(current.plan('animation.editKeyframe',{...input,action:'upsert',time:1,value:'translate(0 -25)'}));
  const adjusted=await scene(first,{entry,t:2,duration:6});
  assert.equal(adjusted.session.frame.intervals.length,1);
  assert.equal(adjusted.nodes[0].svgAttrs.transform,'translate(0 -25) rotate(20 10 10)');
  const [track]=adjusted.read('animation.inspect',{}).tracks;
  assert.ok(track.editable && track.keyframes.length===1);
  const restored=adjusted.apply(adjusted.plan('animation.editKeyframe',{...input,action:'delete',keyframeId:track.keyframes[0].id}));
  assert.equal(restored,src);
  const moved=adjusted.apply(adjusted.plan('timeline.edit',{action:'move',delta:1,
    placementIds:adjusted.session.frame.intervals.map(p=>p.id)}));
  assert.equal(await render(moved,3),await render(first,2));
  assert.equal(await render(moved,0),'<svg></svg>');
});

test('a retimed sibling never invalidates another layer’s independent direct adjustment',async()=>{
  const src=equation(animatedY,'<rect id="other" x="${seconds}"/>');
  const current=await scene(src,{entry,t:1,duration:6});
  const shifted=current.apply(current.plan('timeline.edit',{action:'move',delta:1,
    placementIds:[current.session.frame.intervals[0].id]}));
  const next=await scene(shifted,{entry,t:2,duration:6});
  const changed=next.apply(next.plan('animation.editKeyframe',{action:'upsert',layerId:'n1',propertyKey:'transform',
    value:'translate(0 2)',time:2}));
  const other=await scene(changed,{entry,t:3,duration:6});
  assert.equal(other.session.frame.intervals.length,2);
  const [track]=other.read('animation.inspect',{}).tracks;
  assert.ok(track.editable);
  assert.equal(track.phase.sourceTime,3);
});
