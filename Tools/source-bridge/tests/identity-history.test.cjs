'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {spawn}=require('node:child_process');
const readline=require('node:readline');

const artwork='<svg xmlns="http://www.w3.org/2000/svg"><rect width="10"/><rect width="10"/></svg>';

async function project(t) {
  const tmp=fs.mkdtempSync(path.join(os.tmpdir(),'motif-identity-history-'));
  const root=path.join(tmp,'project');
  fs.mkdirSync(root);
  for (const name of ['art.svg','other.svg']) fs.writeFileSync(path.join(root,name),artwork);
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
  async function call(method,params) {
    return (await send(method,params)).result;
  }
  const open=originAliases=>call('project.open',{path:root,entry:'art.svg',
    appData:path.join(tmp,'app-data'),validateEdits:true,originAliases});
  async function bind() {
    const {revision,originTable}=await call('project.traceDraft');
    const rects=originTable.filter(item=>item.tag==='rect');
    assert.equal(rects.length,2);
    const nodes=rects.map((item,i)=>({id:'slot'+i,tag:item.tag,permanentId:item.stableKey,
      runtime:true,origin:{revision,index:item.index}}));
    assert.deepEqual(await call('project.bindFrame',{revision,time:0,nodes}),{instances:[]});
    return rects.map(item=>item.stableKey);
  }
  async function edit(method,params,accept=true) {
    const {result,candidate}=await send(method,params);
    assert.ok(result.applied,result.reason);
    assert.deepEqual(await call('transaction.resolve',{token:candidate.token,accept}),{accepted:accept});
    return result;
  }
  const swap=(accept=true)=>edit('layer.reorder',{layerId:'slot0',direction:'up'},accept);
  await open();
  return {root,open,bind,call,edit,swap};
}

test('swapping equal fragments changes the save token and participates in undo and redo across save',async t=>{
  const {root,open,bind,call,swap,edit}=await project(t);
  const [a,b]=await bind(), initial=await call('project.prepareSave');
  const moved=await swap(), changed=await call('project.prepareSave');
  assert.deepEqual(changed.files,initial.files);
  assert.deepEqual(changed.originAliases,{[a]:b,[b]:a});
  assert.equal(moved.dirty,true);
  assert.deepEqual(await call('project.diff'),{dirty:true,files:[]});
  assert.equal(changed.requiresValidation,true);
  assert.notEqual(changed.token,initial.token);
  await assert.rejects(call('project.save',{validationToken:initial.token}),{code:'STALE_MAPPING'});
  assert.equal((await edit('history.undo')).dirty,false);
  assert.deepEqual(await bind(),[a,b]);
  const reverted=await call('project.prepareSave');
  assert.notEqual(reverted.token,initial.token);
  assert.deepEqual(reverted.originAliases,initial.originAliases);
  assert.equal((await edit('history.redo')).dirty,true);
  assert.deepEqual(await bind(),[b,a]);
  await assert.rejects(call('project.save',{validationToken:changed.token}),{code:'STALE_MAPPING'});
  const restored=await call('project.prepareSave');
  assert.deepEqual(restored.originAliases,changed.originAliases);
  const saved=await call('project.save',{validationToken:restored.token});
  assert.ok(saved.saved);
  assert.deepEqual(saved.files,[]);
  assert.equal(fs.readFileSync(path.join(root,'art.svg'),'utf8'),artwork);
  assert.equal((await call('project.diff')).dirty,false);
  assert.equal((await edit('history.undo')).dirty,true);
  assert.equal((await edit('history.redo')).dirty,false);
  await open({[b]:a,[a]:b});
  assert.deepEqual(await bind(),[b,a]);
  const reopened=await call('project.prepareSave');
  assert.notEqual(reopened.token,changed.token);
  assert.deepEqual(reopened.originAliases,changed.originAliases);
  assert.equal((await swap()).dirty,true);
  assert.deepEqual((await call('project.prepareSave')).originAliases,{});
});

test('a rejected swap preserves the live binding, an accepted one requires rebinding before the next edit',async t=>{
  const {root,bind,call,swap,edit}=await project(t);
  const [a,b]=await bind();
  await swap(false);
  assert.equal((await call('project.diff')).dirty,false);
  assert.equal((await call('history.undo')).applied,false);
  await swap();
  const width={layerId:'slot0',key:'width',value:'20'};
  await assert.rejects(call('property.set',width),{code:'STALE_MAPPING'});
  assert.deepEqual(await bind(),[b,a]);
  await edit('history.undo');
  await assert.rejects(call('property.set',width),{code:'STALE_MAPPING'});
  await edit('history.redo');
  assert.deepEqual(await bind(),[b,a]);
  const result=await edit('property.set',{...width,layerId:'slot1'});
  const edited=artwork.replace('10"/></svg>','20"/></svg>');
  assert.equal(result.patchedFiles['art.svg'],edited);
  const pending=await call('project.prepareSave');
  assert.deepEqual((await call('project.save',{validationToken:pending.token})).files,['art.svg']);
  assert.equal(fs.readFileSync(path.join(root,'art.svg'),'utf8'),edited);
  assert.equal((await edit('history.undo')).dirty,true);
  assert.deepEqual(await bind(),[b,a]);
  assert.equal((await edit('history.redo')).dirty,false);
  assert.deepEqual(await bind(),[b,a]);
});

test('changing a second entry preserves aliases beyond its trace and reversing both swaps restores a clean draft',async t=>{
  const {bind,call,swap}=await project(t);
  const [a,b]=await bind();
  await swap();
  await call('project.selectEntry',{entry:'other.svg'});
  const [c,d]=await bind();
  await swap();
  assert.deepEqual((await call('project.prepareSave')).originAliases,{[a]:b,[b]:a,[c]:d,[d]:c});
  assert.deepEqual(await bind(),[d,c]);
  assert.equal((await swap()).dirty,true);
  await call('project.selectEntry',{entry:'art.svg'});
  assert.deepEqual(await bind(),[b,a]);
  assert.equal((await swap()).dirty,false);
  assert.deepEqual((await call('project.prepareSave')).originAliases,{});
});
