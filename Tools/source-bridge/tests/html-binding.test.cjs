'use strict';

const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const os=require('node:os');
const {spawn}=require('node:child_process');
const readline=require('node:readline');
const {htmlNS,normalizeHTMLValue}=require('../html-ops.cjs');
const {parseMarkup}=require('../runtime/engine/source-syntax.cjs');

const entry='scene.html';
const source='<!DOCTYPE html><title>Draft</title><section><script>const a=1</script>'+
  '<DIV class="plate" STYLE=\'--key: "keep"; position:absolute; opacity:.25 !important; transform:rotate(10deg)\'>A</DIV>'+
  '<div>B</div></section>';

async function project(t,content=source) {
  const tmp=fs.mkdtempSync(path.join(os.tmpdir(),'motif-html-bind-'));
  const root=path.join(tmp,'root');
  fs.mkdirSync(root);
  fs.writeFileSync(path.join(root,entry),content);
  const child=spawn(process.execPath,[require.resolve('../bridge.cjs')],{stdio:['pipe','pipe','inherit']});
  const closed=new Promise(resolve=>child.once('close',resolve));
  const lines=readline.createInterface({input:child.stdout})[Symbol.asyncIterator]();
  t.after(async()=>{
    child.stdin.end();
    await closed;
    fs.rmSync(tmp,{recursive:true,force:true});
  });
  let id=0;
  async function send(method,params={}) {
    child.stdin.write(JSON.stringify({id:++id,method,params})+'\n');
    const reply=JSON.parse((await lines.next()).value);
    assert.equal(reply.id,id);
    if (reply.error) throw Object.assign(Error(reply.error.message),reply.error);
    return reply;
  }
  const call=async(method,params)=>(await send(method,params)).result;
  await call('project.open',{entry,path:root,appData:path.join(tmp,'data'),validateEdits:true});
  async function bind(customize=()=>{}) {
    const {originTable,revision}=await call('project.traceDraft');
    const targets=originTable.filter(o=>o.html && o.tag==='div');
    const nodes=targets.map((o,i)=>({
      id:'live'+i,tag:o.tag,permanentId:o.stableKey,runtime:true,namespaceURI:htmlNS,
      elementPath:o.elementPath,origin:{revision,index:o.index},svgParentMatrix:[2,0,0,2,10,20],
      computedStyles:{position:'absolute',display:'block','transform-origin':'5px 8px',opacity:'0.25',width:'30px'},
      matchedStyles:{color:'important'}
    }));
    const body=originTable.find(o=>o.tag==='body');
    customize(nodes);
    await call('project.bindFrame',{time:0,revision,nodes,root:body && {revision,index:body.index}});
    return nodes;
  }
  async function edit(method,params,accept=false) {
    const {result,candidate}=await send(method,params);
    assert.ok(result.applied,result.reason);
    await call('transaction.resolve',{token:candidate.token,accept});
    return candidate.files[entry];
  }
  return {bind,call,edit};
}

function divStyle(content) {
  const index=require('../html-ops.cjs').htmlElements(parseMarkup(entry,content,()=>{}));
  return [...index.values()].find(n=>n.node.tagName==='div').attrs.style;
}

test('implicit body tracks real children indices and updates one inline declaration',async t=>{
  const {bind,edit}=await project(t);
  const nodes=await bind();
  assert.deepEqual(nodes.map(n=>n.elementPath),[[0,1],[0,2]]);
  for (const [key,value,expected] of [
    ['opacity','.55',/opacity:\s*\.55\s*!important/],
    ['color','#abcdef',/color:\s*#abcdef\s*!important/],
    ['background-color','rgb(0, 1, 2)',/background-color:\s*rgb\(0, 1, 2\)/],
    ['border-radius','20%',/border-radius:\s*20%/],
    ['width','21',/width:\s*21px/],['height','40px',/height:\s*40px/],
    ['left','-15',/left:\s*-15px/],['top','0',/top:\s*0px/]
  ]) {
    const next=await edit('property.set',{layerId:'live0',key,value});
    const style=divStyle(next);
    assert.match(style,expected);
    assert.match(style,/--key: "keep"/);
    assert.match(style,/transform:rotate\(10deg\)/);
    assert.ok(next.endsWith('<div>B</div></section>'));
  }
});

test('HTML drag composes CSS in local pixels and cannot invent a matrix for a 3D scene',async t=>{
  const {bind,edit,call}=await project(t);
  await bind(nodes=>delete nodes[0].namespaceURI);
  const next=await edit('edit.transform',{layerId:'live0',delta:{dx:20,dy:10}});
  assert.match(divStyle(next),/transform:matrix\(1, 0, 0, 1, 10, 5\) rotate\(10deg\)/);
  const scale=await edit('edit.transform',{layerId:'live0',delta:{scaleX:2,scaleY:2,pivot:{x:20,y:36}}});
  assert.match(divStyle(scale),/matrix\(2, 0, 0, 2, 0, 0\) rotate\(10deg\)/);
  await bind(nodes=>delete nodes[0].svgParentMatrix);
  assert.equal((await call('edit.transform',{layerId:'live0',delta:{dx:5}})).previewOnly,true);
});

test('HTML structure uses full closing ranges, preserves author attributes, and rejects SVG insertion',async t=>{
  const {bind,edit,call}=await project(t);
  const before=await bind();
  assert.match(await edit('layer.rename',{layerId:'live1',newLabel:'A & B'}),/<div data-label="A &amp; B">B<\/div>/);
  assert.ok((await edit('layer.duplicate',{layerIds:['live1']})).endsWith('<div>B</div><div>B</div></section>'));
  assert.equal(await edit('layer.delete',{layerIds:['live0']}),source.replace(/<DIV.*<\/DIV>/,''));
  for (const [method,params] of [
    ['layer.group',{layerIds:['live0','live1']}],['layer.create',{parentId:'live0',tag:'rect'}],
    ['vector.createShape',{tag:'circle'}],['vector.replacePath',{objectId:'live1',pathD:'M1 1'}]
  ]) await assert.rejects(call(method,params),{code:'UNBOUND_STRUCTURE'});
  const moved=await edit('layer.reorder',{layerId:'live0',direction:'up'},true);
  assert.match(moved,/<\/script><div>B<\/div><DIV class="plate"/);
  assert.deepEqual((await bind()).map(n=>n.permanentId),before.map(n=>n.permanentId).reverse());
  assert.equal(await edit('history.undo',{},true),source);
});

test('explicit body, unique ID references and stale path rejection',async t=>{
  const {bind,edit,call}=await project(t,'<body><div id="box"><span id="a"></span><a href="#a">ref</a></div></body>');
  await bind();
  assert.match(await edit('layer.duplicate',{layerIds:['live0']}),/<div id="box-copy"><span id="a-copy"><\/span><a href="#a-copy">/);
  await assert.rejects(call('layer.create',{tag:'rect'}),{code:'UNBOUND_STRUCTURE'});
  await bind(nodes=>nodes[0].elementPath=[2]);
  assert.equal((await call('property.set',{layerId:'live0',key:'opacity',value:'.5'})).applied,false);
  await assert.rejects(bind(nodes=>nodes[0].namespaceURI='http://www.w3.org/2000/svg'),{code:'STALE_MAPPING'});
});

test('HTML never accepts an arbitrary declaration list or SVG-only transform syntax',()=>{
  assert.equal(normalizeHTMLValue('color','red;display:none'),null);
  assert.equal(normalizeHTMLValue('transform','translate(10 20)'),null);
  assert.equal(normalizeHTMLValue('transform','translate(10px, 20px) scale(2)'),'translate(10px, 20px) scale(2)');
});

test('the insertion planner verifies the namespace even for source-only commands',()=>{
  const {resolveInsertionPoint}=require('../layer-ops.cjs');
  const files={[entry]:'<body><a id="html"></a><svg><a id="svg"></a></svg></body>'};
  assert.throws(()=>resolveInsertionPoint({files,entry,parentId:'html'}),{code:'UNBOUND_STRUCTURE'});
  assert.equal(resolveInsertionPoint({files,entry,parentId:'svg'}).ok,true);
});

test('HTML capabilities keep layout, preview, persistence and animation independent',async t=>{
  const {bind,call}=await project(t);
  await bind(nodes=>{
    nodes[0].computedStyles.left='auto';
    nodes[0].computedStyles.position='static';
    nodes[0].computedStyles['background-color']='rgb(0, 0, 0)';
    nodes[0].computedStyles.transform='matrix(1, 0, 0, 1, 0, 0)';
  });
  const inspect=async()=>{
    const {properties}=await call('property.inspect',{layerId:'live0'});
    return Object.fromEntries(properties.map(p=>[p.propertyKey,p.capabilities]));
  };
  const caps=await inspect();
  assert.equal(caps.fill,undefined);
  assert.equal(caps.left.runtime,false);
  assert.equal(caps.left.persist,false);
  assert.equal(caps.opacity.modify,true);
  assert.equal(caps.opacity.createTrack,false);
  assert.equal(caps['background-color'].modify,true);
  assert.equal(caps['background-color'].createTrack,true);
  assert.equal(caps.transform.additiveTransform,false);
  await bind(nodes=>delete nodes[0].origin);
  const preview=await inspect();
  assert.equal(preview.opacity.runtime,true);
  assert.equal(preview.opacity.persist,false);
});

test('unverified bases and active HTML subtrees do not get flattened or copied',async t=>{
  const {bind,call}=await project(t,'<body><div><script>const n=1</script></div></body>');
  await bind(nodes=>nodes[0].computedStyles.transform='matrix(1, 0, 0, 1, 20, 0)');
  assert.equal((await call('edit.transform',{layerId:'live0',delta:{dx:20}})).previewOnly,true);
  await assert.rejects(call('layer.duplicate',{layerIds:['live0']}),{code:'UNBOUND_STRUCTURE'});
  assert.equal((await call('project.diff')).dirty,false);
});

test('moving or removing the first querySelector match cannot hand a script to its copy',async t=>{
  const {bind,edit,call}=await project(t,'<div class="box"></div><script>document.querySelector(".box")?.animate([{opacity:1}],500)</script>');
  await bind();
  const copied=await edit('layer.duplicate',{layerIds:['live0']},true);
  assert.equal(copied.match(/class="box"/g).length,2);
  await bind();
  await assert.rejects(call('layer.delete',{layerIds:['live0']}),{code:'UNBOUND_STRUCTURE'});
  await assert.rejects(call('layer.reorder',{layerId:'live1',direction:'down'}),{code:'UNBOUND_STRUCTURE'});
  assert.equal((await edit('layer.delete',{layerIds:['live1']})).match(/class="box"/g).length,1);
});

test('do not bake script-created inline values when editing another property',async t=>{
  const {bind,edit,call}=await project(t,'<div></div>');
  await bind(nodes=>nodes[0].svgAttrs={style:'opacity: 0.6; transform: translate(23px)'});
  const plan=await call('property.set',{layerId:'live0',key:'opacity',value:'0.35'});
  assert.equal(plan.previewOnly,true);
  const next=await edit('property.set',{layerId:'live0',key:'color',value:'red'});
  assert.match(next,/color:\s*red/);
  assert.doesNotMatch(next,/opacity|transform/);
});

test('a DOM move cannot be reported as a compositing change across incompatible CSS levels',async t=>{
  const {bind,call}=await project(t);
  for (const field of ['order','z-index']) {
    await bind(nodes=>nodes.forEach((n,i)=>n.computedStyles={position:'absolute',[field]:String(3-i)}));
    const result=await call('layer.reorder',{layerId:'live0',direction:'up'});
    assert.equal(result.applied,false);
    assert.match(result.reason,/CSS/);
  }
});
