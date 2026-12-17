'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {spawn}=require('node:child_process');
const readline=require('node:readline');
const {parseMarkup}=require('../runtime/engine/source-syntax.cjs');

const shots=[{id:'first',start:0,end:1},{id:'second',start:1,end:3}];
const entry='index.mjs';
const draw=async (code,time=0)=>(await import('data:text/javascript;base64,'+Buffer.from(code).toString('base64'))).frameSVG(time);

async function project(t,source) {
  const tmp=fs.mkdtempSync(path.join(os.tmpdir(),'motif-result-'));
  const root=path.join(tmp,'art');
  fs.mkdirSync(root);
  fs.writeFileSync(path.join(root,entry),source);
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
    if (reply.error) throw Object.assign(Error(reply.error.message),{code:reply.error.code});
    return reply;
  }
  const call=async(method,params)=>(await send(method,params)).result;
  async function open(originAliases) {
    const result=await call('project.open',{path:root,entry,appData:path.join(tmp,'app-data'),validateEdits:true,originAliases});
    assert.equal(result.error,null,result.error?.message);
    await call('project.setAuthorCues',{cues:shots});
    return result.files[entry];
  }
  async function bind(time=0) {
    const {revision,originTable,attribute,files}=await call('project.traceDraft');
    const output=await draw(files[entry],time);
    const nodes=[],keys={},markers=new Map();
    let root;
    function visit(node,elementPath) {
      const attrs=Object.fromEntries(node.attrs.map(a=>[a.name,a.value]));
      const marker=attrs[attribute];
      if (!elementPath.length && marker) {
        const [index,...callsiteIndices]=marker.split(':').map(Number);
        root={index,revision,callsiteIndices};
      } else if (elementPath.length) {
        const [index,...callsiteIndices]=marker.split(':').map(Number);
        const id=elementPath.join('.');
        keys[id]=[index,...callsiteIndices].map(i=>originTable[i].stableKey).join(':');
        const origin={index,revision,callsiteIndices};
        if (attrs[attribute+'-peer']) origin.iterationIndex=Number(attrs[attribute+'-peer']);
        if (!markers.has(marker)) markers.set(marker,[]);
        markers.get(marker).push(origin);
        nodes.push({id,permanentId:keys[id],tag:node.tagName,elementPath,origin,domId:attrs.id,runtime:true});
      }
      node.childNodes.forEach((child,i)=>visit(child,[...elementPath,i]));
    }
    visit(parseMarkup('frame.svg',output,(_,e)=>{throw Error(e);}).childNodes[0],[]);
    for (const group of markers.values()) if (group.length>1)
      group.forEach((o,i)=>Object.assign(o,{memberCount:group.length,memberIndex:i}));
      const {instances}=await call('project.bindFrame',{revision,time,nodes,timeTarget:{kind:"cue"},root});
    for (const {id,permanentId,callsite,definition} of instances) {
      assert.equal(permanentId,keys[id]);
      assert.ok(callsite.start<callsite.end && definition.start<definition.end);
    }
    return keys;
  }
  async function edit(method,params,expected) {
    const {result,candidate}=await send(method,params);
    assert.ok(result.applied,result.reason);
    const code=candidate.files[entry];
    for (const time of [0,0.5,1,2,0.25])
      assert.equal(await draw(code,time),time<1 ? expected(time) : await draw(source,time),method+' at '+time);
    assert.deepEqual(await call('transaction.resolve',{token:candidate.token,accept:true}),{accepted:true});
    return code;
  }
  async function reopen() {
    const prepared=await call('project.prepareSave');
    assert.ok((await call('project.save',{validationToken:prepared.token})).saved);
    const code=await open(prepared.originAliases);
    assert.equal(code,fs.readFileSync(path.join(root,entry),'utf8'));
    return code;
  }
  await open();
  return {call,bind,edit,reopen};
}

const shared='let n=0; function f(x){return `<g data-seq="${++n}"><circle r="${x+1}"/></g>`} '+
  'function g(){return `<rect x="${++n}"/>`} ';
const scene=body=>shared+'export function frameSVG(seconds){n=0;return '+body+'}';
const template='`<svg>${f(seconds)}${g()}${f(8)}</svg>`';
const first=t=>'<g data-seq="1"><circle r="'+(t+1)+'"/></g>';
const second='<rect x="2"/>';
const third='<g data-seq="3"><circle r="9"/></g>';
const svg=content=>'<svg>'+content+third+'</svg>';
const original=t=>svg(first(t)+second);
const reversed=t=>svg(second+first(t));

for (const [name,body] of [['template',template],['concatenation','"<svg>"+f(seconds)+g()+f(8)+"</svg>"']]) {
  test(name+' changes paint order, never call order, and transports both identities through save and re-edit',async t=>{
    const {bind,edit,reopen}=await project(t,scene(body));
    const before=await bind();
    const code=await edit('layer.reorder',{layerId:'0',direction:'up'},reversed);
    assert.ok(code.includes(shared));
    const moved={'0':before['1'],'1':before['0'],'1.0':before['0.0'],'2':before['2'],'2.0':before['2.0']};
    assert.deepEqual(await bind(),moved);
    assert.deepEqual(await bind(1),before);
    await edit('history.undo',{},original);
    assert.deepEqual(await bind(),before);
    await edit('history.redo',{},reversed);
    assert.equal(await reopen(),code);
    assert.deepEqual(await bind(),moved);
    await edit('layer.reorder',{layerId:'1',direction:'down'},original);
    assert.deepEqual(await bind(),before);
    await edit('layer.delete',{layerIds:['0']},()=>svg(second));
    assert.equal((await bind())['1'],before['2']);
  });
}

test('grouping keeps the anonymous descendants and new group independently addressable',async t=>{
  const {bind,edit}=await project(t,scene(template));
  const before=await bind();
  const group=inside=>svg('<g id="pair">'+inside+'</g>');
  const grouped=time=>group(first(time)+second);
  await edit('layer.group',{layerIds:['0','1'],groupId:'pair'},grouped);
  const keys=await bind();
  assert.equal(keys['0.0'],before['0']);
  assert.equal(keys['0.0.0'],before['0.0']);
  assert.equal(keys['0.1'],before['1']);
  assert.ok(!Object.values(before).includes(keys['0']));
  await edit('layer.ungroup',{groupId:'0'},original);
  await edit('history.undo',{},grouped);
  await bind();
  await edit('layer.delete',{layerIds:['0.0']},()=>group(second));
});

test('a new child is inserted only in the selected return and shot, with its own editable origin',async t=>{
  const {bind,edit}=await project(t,scene(template));
  const before=await bind();
  const inserted=(time,x)=>svg(first(time).replace('</g>','<path id="line" d="M'+x+' 2"/></g>')+second);
  await edit('vector.createShape',{parentId:'0',tag:'path',layerId:'line',attributes:{d:'M1 2'}},time=>inserted(time,1));
  const keys=await bind();
  assert.equal(keys['0'],before['0']);
  assert.equal(keys['0.0'],before['0.0']);
  assert.ok(keys['0.1']);
  await edit('vector.replacePath',{objectId:'0.1',pathD:'M4 2'},time=>inserted(time,4));
  await bind();
  await edit('layer.create',{parentId:'0',tag:'g',layerId:'nested'},
    time=>inserted(time,4).replace('</g>','<g id="nested">\n</g></g>'));
});

test('a group disappears and reappears with its sole optional member',async t=>{
  const src='const dot=x=>x<0.3?"<circle/>":""; export const frameSVG=phase=>"<svg>"+dot(phase)+"</svg>"';
  const {bind,edit}=await project(t,src);
  await bind();
  await edit('layer.group',{layerIds:['0'],groupId:'optional'},time=>time<0.3 ?
    '<svg><g id="optional"><circle/></g></svg>' : '<svg></svg>');
});

test('moving across an implicit object coercion cannot delay side effects',async t=>{
  const src='const prefix={toString(){n++;return "<svg>"}}; '+scene('prefix+f(seconds)+g()+"</svg>"');
  const {bind,call}=await project(t,src);
  await bind();
  await assert.rejects(call('layer.reorder',{layerId:'0',direction:'up'}),{code:'UNBOUND_STRUCTURE'});
  assert.equal((await call('project.diff')).dirty,false);
});

test('a branch-specific deletion keeps the other call, even at the same position',async t=>{
  const src=scene('`<svg>${seconds<0.3?f(seconds):f(4)}${g()}${f(8)}</svg>`');
  const {bind,edit}=await project(t,src);
  await bind();
  await edit('layer.delete',{layerIds:['0']},time=>time<0.3?svg(second):svg(first(4)+second));
});

test('a single evaluation feeds distinct, persistent original and copy references',async t=>{
  const {bind,edit,reopen,call}=await project(t,scene(template));
  const before=await bind();
  await edit('layer.duplicate',{layerIds:['0']},time=>svg(first(time)+first(time)+second));
  const keys=await bind();
  assert.equal(keys['0'],before['0']);
  assert.equal(keys['0.0'],before['0.0']);
  assert.notEqual(keys['1'],keys['0']);
  assert.notEqual(keys['1.0'],keys['0.0']);
  assert.equal(keys['2'],before['1']);
  assert.deepEqual(await bind(1),before);
  await reopen();
  assert.deepEqual(await bind(),keys);
  const named=time=>first(time).replace('1">','1" data-label="original">');
  const copied=(time,opacity)=>svg(named(time)+first(time).replace('1">','1" opacity="'+opacity+'">')+second);
  await edit('layer.rename',{layerId:'0',newLabel:'original'},time=>svg(named(time)+first(time)+second));
  await bind();
  const key={action:'upsert',propertyKey:'opacity',layerId:'1'};
  await edit('animation.editKeyframe',{...key,time:0,value:0.2},time=>copied(time,0.2));
  await bind(0.5);
  await edit('animation.editKeyframe',{...key,time:0.5,value:0.8},time=>copied(time,time===0?0.2:time===0.25?0.5:0.8));
  await reopen();
  assert.deepEqual(await bind(),keys);
  assert.deepEqual((await call('animation.inspect')).tracks.map(t=>[t.layerId,t.keyframes.length]),[['1',2]]);
  await edit('layer.delete',{layerIds:['1']},time=>svg(named(time)+second));
  const after=await bind();
  assert.equal(after['0'],before['0']);
  assert.equal(after['0.0'],before['0.0']);
});

test('a copy cannot duplicate an authored descendant ID',async t=>{
  const {bind,call}=await project(t,scene(template).replace('<circle r=', '<circle id="shared" r='));
  await bind();
  await assert.rejects(call('layer.duplicate',{layerIds:['0']}),{code:'UNBOUND_STRUCTURE'});
  assert.equal((await call('project.diff')).dirty,false);
});

test('unproved children and non-contiguous siblings do not change the source',async t=>{
  const {bind,call}=await project(t,scene(template));
  await bind();
  for (const [method,params] of [
    ['layer.delete',{layerIds:['0.0']}],['layer.group',{layerIds:['0','2']}],
    ['layer.reorder',{layerId:'0',targetParentId:'2'}],
    ['vector.createShape',{parentId:'1',layerId:'new',tag:'rect'}]
  ]) await assert.rejects(call(method,params),{code:'UNBOUND_STRUCTURE'});
  assert.equal((await call('project.diff')).dirty,false);
});

for (const [name,source] of [
  ['multiple roots','function f(){return "<circle/><rect/>"} export const frameSVG=s=>`<svg>${f()}</svg>`'],
  ['shadowed producer','function f(){return "<circle/>"} function a(){return "<path/>"} function b(){return "<rect/>"} '+
    'export function frameSVG(s){const f=s<0.5?a:b; return "<svg>"+f()+"</svg>"}'],
  ['mutable producer','function f(){return "<circle/>"} function g(){return "<rect/>"} '+
    'export function frameSVG(s){if(s>0.2) f=g; return "<svg>"+f()+"</svg>"}'],
  ['multiple return branches','function f(s){return s<1?"<circle/>":"<rect/>"} export const frameSVG=s=>`<svg>${f(s)}</svg>`'],
  ['loop members',scene('`<svg>${Array.from({length:2},(_,i)=>g(i)).join("")}</svg>`')],
  ['shared nested producers',shared+'function twice(){return g()+g()} export function frameSVG(sec){return `<svg>${twice()}${twice()}</svg>`}']
]) test(name+' cannot be deleted by removing a shared call',async t=>{
  const {bind,call}=await project(t,source);
  await bind();
  await assert.rejects(call('layer.delete',{layerIds:['0']}),{code:'UNBOUND_STRUCTURE'});
  assert.equal((await call('project.diff')).dirty,false);
});

test('a returned scene keeps one render, ordered additions, editable children and a half-open shot',async t=>{
  const original='let n=0; function draw(local){return `<svg><circle cx="${local}" r="${++n}"/></svg>`} ';
  const src=original+'export function frameSVG(seconds){n=0;const result=draw(seconds+7);return result}';
  const {bind,edit,reopen}=await project(t,src);
  const before=await bind();
  const svgAt=(time,children)=>'<svg><circle cx="'+(time+7)+'" r="1"/>'+children+'</svg>';
  const path=d=>'<path id="line" d="'+d+'"/>\n';
  const group='<g id="labels">\n</g>\n';
  const added=await edit('vector.createShape',{tag:'path',layerId:'line',attributes:{d:'M1 2'}},time=>svgAt(time,path('M1 2')));
  assert.ok(added.startsWith(original));
  const keys=await bind(0.5);
  assert.equal(keys['0'],before['0']);
  assert.ok(keys['1']);
  await edit('layer.create',{tag:'g',layerId:'labels'},time=>svgAt(time,path('M1 2')+group));
  const updated=await bind();
  assert.equal(updated['1'],keys['1']);
  await edit('vector.replacePath',{objectId:'1',pathD:'M4 2'},time=>svgAt(time,path('M4 2')+group));
  const final=await reopen();
  assert.equal(await draw(final,0.25),svgAt(0.25,path('M4 2')+group));
  assert.equal(await draw(final,1),await draw(src,1));
  assert.equal((await bind(0.25))['1'],keys['1']);
});

test('a root returned by a loop is never patched at its shared definition',async t=>{
  const source='function scene(i){return `<svg><circle r="${i}"/></svg>`} '+
    'export function frameSVG(time){let value;for(let i=0;i<=time+1;i++)value=scene(i);return value}';
  const {call,bind}=await project(t,source);
  await bind();
  const added=await call('vector.createShape',{layerId:'new',tag:'circle',attributes:{r:4}});
  assert.equal(added.applied,false);
  assert.equal((await call('project.diff')).dirty,false);
});

test('root additions leave non-render uses of a returned string and both final outputs intact',async t=>{
  const source='function draw(){return "<svg><rect/></svg>"} '+
    'export function frameSVG(s){const __sceneChild=1, result=draw();'+
    'if(result.includes("line"))throw Error("changed intermediate value");'+
    'if(s<.5)return result;return result.replace("</svg>","<circle/></svg>")}';
  const {bind,edit,reopen}=await project(t,source);
  await bind();
  const appended=(time,d)=>'<svg><rect/>'+(time<.5?'':'<circle/>')+'<path id="line" d="'+d+'"/>\n</svg>';
  const code=await edit('vector.createShape',{tag:'path',layerId:'line',attributes:{d:'M1 2'}},time=>appended(time,'M1 2'));
  assert.equal(code.split('id="line"').length,2);
  const keys=await bind(0);
  assert.equal((await bind(.5))['2'],keys['1']);
  await edit('vector.replacePath',{objectId:'2',pathD:'M4 2'},time=>appended(time,'M4 2'));
  const final=await reopen();
  assert.equal(await draw(final,0.25),appended(0.25,'M4 2'));
  assert.equal(await draw(final,0.5),appended(0.5,'M4 2'));
});
