'use strict';
const {command}=require('../operation-planner.cjs');
const {inspectLayerProperties}=require('../operation-planner.cjs');

const {test}=require('node:test');
const assert=require('node:assert/strict');
const acorn=require('../runtime/node_modules/acorn');
const postcss=require('../runtime/node_modules/postcss');
const {applyRanges}=require('../source-translator.cjs');
const {validateSource,parseMarkup}=require('../runtime/engine/source-syntax.cjs');
const {instrumentSnapshotFiles}=require('../runtime/poc/origin-tracer.cjs');
const {traceDocument,bindFrame}=require('../frame-evidence.cjs');
const {inspectAnimations}=require('../frame-evidence.cjs');
const {planEditAnimationKeyframe}=require('../operation-planner.cjs');
require('../layer-ops.cjs').setTemplateParser(acorn);

const matrix='matrix(1 0 0 1 5 6)';
const css={matchedStyles:{transform:'important'},computedStyles:{transform:'matrix(1, 0, 0, 1, 12, 8)'}};

function inspect(src,node={},entry='scene.html') {
  const files={[entry]:src};
  const draft=entry.endsWith('.mjs') ? instrumentSnapshotFiles(files,'data-test') : {files:{...files},originTable:[]};
  if (!entry.endsWith('.mjs')) traceDocument(draft,entry,'data-test');
  const session={project:{entry,workspace:{files,revision:1}},originTable:draft.originTable};
  const {index}=draft.originTable.find(o=>o.tag==='rect');
  const target={id:'anon',permanentId:'one',runtime:true,tag:'rect',origin:{revision:1,index},...node};
  bindFrame(session,{revision:1,time:1,nodes:[target]});
  const {frame}=session,context={files,entry,acorn,postcss,frame};
  const payload=command(session,'animation.editKeyframe',{layerId:target.id,permanentId:target.permanentId});
  const animations=inspectAnimations(context);
  payload.evidence.driven=new Set([...animations.rawTracks,...animations.smilEffects].map(t=>t.propertyKey.split('.')[0]));
  const result=inspectLayerProperties({...context,...payload,animations});
  for (const {capabilities:caps} of result.properties)
    assert.equal(caps.createTrack,typeof caps.firstValue==='string' && caps.firstValue.length>0);
  const property=result.properties.find(p=>p.propertyKey==='transform');
  const plan=params=>planEditAnimationKeyframe({...context,payload:{...payload,frame,action:'upsert',time:1,
    propertyKey:'transform',valueType:property.valueType,...params}});
  const edit=params=>{
    const next=plan(params);
    assert.ok(next.ok,next.reason);
    return applyRanges(src,next.edits,entry);
  };
  return {property,caps:property.capabilities,tracks:animations.rawTracks,effects:animations.smilEffects,plan,edit};
}

test('the planner supplies the actual first stop, separate from the authored base matrix',()=>{
  const src='<svg xmlns="http://www.w3.org/2000/svg"><rect transform="'+matrix+'"/></svg>';
  const node={svgAttrs:{transform:matrix}};
  const first=inspect(src,node,'scene.svg');
  assert.equal(first.property.currentValue,matrix);
  assert.ok(first.caps.createTrack && first.caps.additiveTransform);
  assert.equal(first.caps.firstValue,'translate(0 0)');
  const after=first.edit({value:first.caps.firstValue});
  assert.ok(after.includes('transform="'+matrix+'"'));
  assert.match(after,/<animateTransform attributeName="transform" type="translate" additive="sum" values="0 0"/);
  const next=inspect(after,node,'scene.svg');
  assert.equal(next.caps.firstValue,undefined);
  assert.ok(next.caps.editTrack && !next.caps.createTrack);
  assert.deepEqual(next.tracks[0].keyframes.map(k=>[k.time,k.rawValue]),[[1,'translate(0 0)']]);
});

for (const [name,src,node] of [
  ['matched CSS','<style>.box{transform:translate(12px,8px)!important}</style><svg><rect class="box" transform="'+matrix+'"/></svg>',
    {...css,svgAttrs:{class:'box',transform:matrix}}],
  ['inline CSS','<svg><rect style="fill:blue;transform:translate(12px,8px)"/></svg>',{}],
  ['script-created DOM','<style>rect{transform:translate(12px,8px)!important}</style><svg></svg>'+
    '<script>const box=document.createElementNS("http://www.w3.org/2000/svg","rect");document.querySelector("svg").append(box);</script>',css],
  ['unmapped WebKit animation','<svg><rect/></svg>',
    {runtimeAnimations:[{kind:'Animation',keyframes:[{properties:{transform:'translate(12px,8px)'}}]}]}]
]) {
  test(name+' preserves the base transform and round-trips a native additive translation',()=>{
    const read=source=>inspect(source,node);
    const first=read(src);
    assert.ok(first.caps.createTrack && first.caps.additiveTransform && first.caps.persist);
    assert.equal(first.caps.firstValue,'translate(0 0)');
    if (node.matchedStyles) {
      assert.equal(first.caps.modify,false);
      assert.equal(first.property.currentValue,css.computedStyles.transform);
    }
    for (const value of ['rotate(10)','scale(1.2)',matrix,'translate(3 4) rotate(10)'])
      assert.equal(first.plan({value}).ok,false);
    const one=first.edit({value:first.caps.firstValue});
    assert.match(one,/<animateMotion [^>]*additive="sum"[^>]*values="0 0"[^>]*calcMode="linear"/);
    assert.doesNotMatch(one,/animateTransform|keyTimes=/);
    if (src.includes(matrix)) assert.ok(one.includes(matrix));
    if (src.includes('style="')) assert.ok(one.includes('style="fill:blue;transform:translate(12px,8px)"'));
    const second=read(one);
    assert.ok(second.caps.editTrack && !second.caps.createTrack && second.caps.firstValue===undefined);
    const [track]=second.tracks;
    assert.equal(track.propertyKey,'transform');
    assert.deepEqual(track.keyframes.map(k=>[k.time,k.rawValue]),[[1,'translate(0 0)']]);
    const target={mechanism:track.mechanism,sourceLocation:track.sourceLocation};
    assert.equal(second.plan({...target,time:2,value:'rotate(15)'}).ok,false);
    const two=second.edit({...target,time:2,value:'translate(20)'});
    assert.match(two,/values="0 0;20 0"/);
    assert.match(two,/keyTimes="0;1"/);
    const reopened=read(two);
    const keys=reopened.tracks[0].keyframes;
    assert.deepEqual(keys.map(k=>[k.time,k.rawValue]),[[1,'translate(0 0)'],[2,'translate(20 0)']]);
    const curved=read(reopened.edit({action:'setEase',keyframeId:keys[0].id,outInterp:'bezier'}));
    assert.equal(curved.tracks[0].calcMode,'spline');
    assert.equal(curved.tracks[0].keyframes[1].rawValue,'translate(20 0)');
    const removed=reopened.edit({action:'delete',keyframeIds:keys.map(k=>k.id)});
    assert.doesNotMatch(removed,/animateMotion/);
    assert.equal(read(removed).tracks.length,0);
  });
}

test('native motion paths, implicit pacing and unsupported coordinates are not reinterpreted as translation stops',()=>{
  for (const extra of ['path="M0 0 L10 0"','keyPoints="0;1"','rotate="auto"','accumulate="sum"',
      'calcMode="paced"','calcMode="spline"','keyTimes="0;bad;1"','keyTimes="1;0"',
      'values="1 2;3px 4"','values="1 2;3"','', 'mpath']) {
    const values=extra.startsWith('values=')?'':' values="1 2;3 4"';
    const timing=!extra || extra.startsWith('calcMode=')?'':' calcMode="linear"';
    const end=extra==='mpath'?'><mpath href="#route"/></animateMotion>':' '+extra+'/>';
    const source='<svg><rect><animateMotion dur="1s" additive="sum"'+values+timing+end+'</rect></svg>';
    const state=inspect(source);
    assert.equal(state.tracks.length,0,extra);
    assert.equal(state.effects[0].propertyKey,'motionPath');
  }
});

test('an event-triggered SMIL transform remains authored, and explicit stops stay on their own track',()=>{
  const animation='<animateTransform attributeName="transform" type="rotate" begin="click" values="0;15" dur="2s"/>';
  const src='<svg><rect transform="'+matrix+'">'+animation+'</rect></svg>';
  const state=inspect(src);
  assert.equal(state.tracks.length,0);
  assert.ok(state.caps.createTrack && !state.caps.modify && !state.caps.editTrack);
  const after=state.edit({value:state.caps.firstValue});
  assert.ok(after.includes(animation));
  const [added]=inspect(after).tracks;
  assert.deepEqual(added.keyframes.map(k=>k.rawValue),['translate(0 0)']);
  const existing=inspect(src.replace('begin="click"','begin="1s"'));
  assert.ok(existing.caps.createTrack);
  const withTranslation=inspect(existing.edit({value:existing.caps.firstValue}));
  assert.equal(withTranslation.tracks.length,2);
  assert.ok(withTranslation.tracks.find(track=>track.propertyKey==='transform.rotation').editable);
  assert.ok(withTranslation.caps.editTrack && !withTranslation.caps.createTrack);
  assert.equal(existing.tracks[0].propertyKey,'transform.rotation');
});

for (const entry of ['scene.html','scene.svg']) {
  test(entry+' keeps animation source inside SVG script text and removes the inserted CDATA on deletion',()=>{
    const script='const box=document.createElementNS("http://www.w3.org/2000/svg","rect");'+
      'document.querySelector("svg").append(box);';
    for (const content of [script,'<![CDATA['+script+']]>']) {
      const src='<svg xmlns="http://www.w3.org/2000/svg"><script>'+content+'</script></svg>';
      const first=inspect(src,css,entry);
      const after=first.edit({value:first.caps.firstValue});
      validateSource(entry,after);
      assert.equal(after.split('<![CDATA[').length,2);
      function isMarkup(node) {
        return node.tagName==='animateMotion' || node.childNodes?.some(isMarkup);
      }
      assert.ok(!isMarkup(parseMarkup(entry,after,()=>{})));
      const reopened=inspect(after,css,entry);
      const removed=reopened.edit({action:'delete',keyframeId:reopened.tracks[0].keyframes[0].id});
      validateSource(entry,removed);
      assert.doesNotMatch(removed,/animateMotion|insertAdjacentHTML/);
      assert.equal(removed.includes('<![CDATA['),content!==script);
    }
  });
}

test('opaque CSS in a JavaScript template cannot claim a working SVG transform overlay',async()=>{
  const entry='art.mjs';
  const src='export function frameSVG(phase){return `<svg><rect transform="translate(${phase} 0)"/></svg>`}';
  const state=inspect(src,css,entry);
  assert.ok(state.caps.runtime && !state.caps.createTrack && !state.caps.modify);
  assert.match(state.property.reason,/CSS/);
  assert.equal(state.plan({value:'translate(0 0)'}).ok,false);
  const normal=inspect(src,{},entry);
  assert.equal(normal.caps.firstValue,'translate(0 0)');
  const after=normal.edit({value:normal.caps.firstValue});
  const {frameSVG}=await import('data:text/javascript,'+encodeURIComponent(after));
  assert.equal(frameSVG(2),'<svg><rect transform="translate(0 0) translate(2 0)"/></svg>');
});
