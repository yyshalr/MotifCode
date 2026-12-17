'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {spawn}=require('node:child_process');
const readline=require('node:readline');
const layer=require('../layer-ops.cjs');
const {applyRanges}=require('../source-translator.cjs');
layer.setTemplateParser(require('../runtime/node_modules/acorn'));

const svg=body=>'<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">'+body+'</svg>';
const entry='scene.svg';

async function bind(t,source) {
  const dir=fs.mkdtempSync(path.join(os.tmpdir(),'motif-structure-'));
  const root=path.join(dir,'project');
  fs.mkdirSync(root);
  fs.writeFileSync(path.join(root,entry),source);
  const child=spawn(process.execPath,[require.resolve('../bridge.cjs')],{stdio:['pipe','pipe','inherit']});
  const result=readline.createInterface({input:child.stdout})[Symbol.asyncIterator]();
  const closed=new Promise(resolve=>child.once('close',resolve));
  t.after(async()=>{
    child.stdin.end();
    await closed;
    fs.rmSync(dir,{recursive:true,force:true});
  });
  let id=0;
  async function send(method,params={}) {
    child.stdin.write(JSON.stringify({id:++id,method,params})+'\n');
    const reply=JSON.parse((await result.next()).value);
    assert.equal(reply.id,id);
    if (reply.error) throw Object.assign(Error(reply.error.message),reply.error);
    return reply;
  }
  await send('project.open',{path:root,entry,appData:path.join(dir,'app-data'),validateEdits:true});
  const {revision,originTable}=(await send('project.traceDraft')).result;
  const group=originTable.find(o=>o.tag==='g');
  const nodes=[{id:'runtime',permanentId:group.stableKey,tag:'g',runtime:true,elementPath:[0],origin:{revision,index:group.index}}];
  const index=originTable.find(o=>o.tag==='svg').index;
  await send('project.bindFrame',{revision,time:0,nodes,root:{revision,index}});
  return async(method,params)=>{
    const reply=await send(method,params);
    assert.ok(reply.result.applied,reply.result.reason);
    await send('transaction.resolve',{token:reply.candidate.token,accept:true});
    return reply.candidate.files[entry];
  };
}

test('bridge copy isolates defs and links, retaining author metadata and external references',async t=>{
  const group='<g data-layer="hero" data-group="team" data-custom-id="original" aria-labelledby="title outside">'+
    '<title id="title">id="untouched"</title><defs><linearGradient id="ink"/></defs>'+
    '<path id="mark" style="fill:url( \'#ink\' );stroke:url(#outside)" data-note="url(#mark)"/>'+
    '<use href="#mark"/><use xlink:href="#mark"/><animate begin="mark.click; outside.end" dur="1s"/></g>';
  const source=svg(group+'<path id="ink-copy"/>');
  const edit=await bind(t,source);
  const next=await edit('layer.duplicate',{layerIds:['runtime']});
  assert.ok(next.startsWith(source.slice(0,source.indexOf('</g>')+4)));
  const copy=next.slice(next.indexOf('</g>')+4).trimStart();
  assert.ok(copy.startsWith('<g data-layer="hero" data-group="team" data-custom-id="original" aria-labelledby="title-copy outside">'));
  assert.ok(copy.includes('<title id="title-copy">id="untouched"</title>'));
  assert.ok(copy.includes('id="ink-copy-2"'));
  assert.ok(copy.includes('id="mark-copy" style="fill:url( \'#ink-copy-2\' );stroke:url(#outside)" data-note="url(#mark)"'));
  assert.ok(copy.includes('<use href="#mark-copy"/><use xlink:href="#mark-copy"/>'));
  assert.ok(copy.includes('begin="mark-copy.click; outside.end"'));
  assert.equal(await edit('history.undo'),source);
  assert.equal(await edit('history.redo'),next);
});

test('bridge ungroup composes only direct children and respects child paint',async t=>{
  const source=svg('<g id="shape" transform="translate(20 10)" fill="red" style="stroke:blue">'+
    '<path transform="scale(2)" fill="green"/><g><rect/></g></g>');
  const edit=await bind(t,source);
  const next=await edit('layer.ungroup',{groupId:'runtime'});
  assert.equal(next,svg('<path transform="translate(20 10) scale(2)" fill="green" stroke="blue"/>'+
    '<g transform="translate(20 10)" fill="red" stroke="blue"><rect/></g>'));
  assert.equal(await edit('history.undo'),source);
});

test('forward references in multiple selections follow only the selected target',()=>{
  const source=svg('<use id="ref" href="#icon"/><path id="icon"/>');
  const files={[entry]:source};
  const plan=layer.planDuplicateLayers({files,layerIds:['ref','icon']});
  const next=applyRanges(source,plan.edits,entry);
  assert.match(next,/<use id="ref-copy" href="#icon-copy"\/>/);
  assert.match(next,/<path id="icon-copy"\/>/);
  assert.match(layer.planDuplicateLayers({files,layerIds:['ref']}).edits[0].after,/href="#icon"/);
});

test('active copies, referenced wrappers and group-only compositing demand preview',()=>{
  for (const inner of ['<script>run()</script>','<rect onclick="run()"/>','<style>rect{fill:red}</style>']) {
    assert.throws(()=>layer.planDuplicateLayers({files:{[entry]:svg('<g id="a">'+inner+'</g>')},layerIds:['a']}),
      {code:'UNBOUND_STRUCTURE'});
  }
  for (const body of ['<g id="a"><animate attributeName="opacity" dur="1s"/><rect/></g>',
    '<g id="a" opacity=".5"><rect/><circle/></g>', '<g id="a" mask="url(#mask)"><rect/></g>',
    '<g id="a"><path/></g><use href="#a"/>','<g id="a" transform="translate(3)"><rect style="transform:rotate(30deg)"/></g>']) {
    assert.throws(()=>layer.planUngroupLayer({files:{[entry]:svg(body)},groupId:'a'}),{code:'UNBOUND_STRUCTURE'});
  }
});

test('a script elsewhere and numeric interpolation do not block a static SVG copy',async()=>{
  const code='const unrelated=()=>1; export const frameSVG=sec=>`<svg><rect id="r" x="${sec+2}"/></svg>`';
  const file='art.mjs';
  const plan=layer.planDuplicateLayers({files:{[file]:code},layerIds:['r']});
  const next=applyRanges(code,plan.edits,file);
  const {frameSVG}=await import('data:text/javascript;base64,'+Buffer.from(next).toString('base64'));
  assert.match(frameSVG(3),/<rect id="r" x="5"\/>\s*<rect id="r-copy" x="5"\/>/);
});

test('copying neither re-executes user functions nor loses ID-specific CSS',()=>{
  const file='art.mjs';
  for (const src of [
    'export const frameSVG=t=>`<svg><rect id="a" x="${next(t)}"/></svg>`',
    'export const frameSVG=t=>`<svg><g id="a">${children(t)}</g></svg>`',
    'export const frameSVG=t=>`<svg><style>#a {fill:red}</style><rect id="a"/></svg>`'
  ]) assert.throws(()=>layer.planDuplicateLayers({files:{[file]:src},layerIds:['a']}),{code:'UNBOUND_STRUCTURE'});
});

test('SMIL copies must retarget an explicitly addressed animation to a selected copy',()=>{
  for (const href of ['href','xlink:href']) {
    const markup=svg('<rect id="external"/><g id="wrapper"><animate '+href+'="#external" attributeName="opacity" dur="1s"/></g>');
    const files={[entry]:markup};
    assert.throws(()=>layer.planDuplicateLayers({files,layerIds:['wrapper']}),{code:'UNBOUND_STRUCTURE'});
    const plan=layer.planDuplicateLayers({files,layerIds:['wrapper','external']});
    const result=applyRanges(markup,plan.edits,entry);
    assert.ok(result.includes('<g id="wrapper-copy"><animate '+href+'="#external-copy"'));
    assert.ok(result.includes('<rect id="external-copy"/>'));
  }
});
