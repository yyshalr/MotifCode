'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {spawn}=require('node:child_process');
const readline=require('node:readline');

const original='<html><body><svg viewBox="0 0 100 100"><rect width="10" height="10"/></svg></body></html>';
const image=Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+j4ZkAAAAASUVORK5CYII=','base64');

async function project(t,validateEdits=false) {
  const temp=fs.mkdtempSync(path.join(os.tmpdir(),'motif-transaction-'));
  const root=path.join(temp,'project');
  fs.mkdirSync(root);
  const entry=path.join(root,'index.html');
  fs.writeFileSync(entry,original);
  const sourcePath=path.join(temp,'sample.png');
  fs.writeFileSync(sourcePath,image);
  const child=spawn(process.execPath,[path.join(__dirname,'../bridge.cjs')],{stdio:['pipe','pipe','inherit']});
  const closed=new Promise(resolve=>child.on('close',resolve));
  const lines=readline.createInterface({input:child.stdout})[Symbol.asyncIterator]();
  t.after(async()=>{
    child.stdin.end();
    await closed;
    fs.rmSync(temp,{recursive:true,force:true});
  });
  let id=0;
  const send=async(method,params={})=>{
    const serial=++id;
    child.stdin.write(JSON.stringify({id:serial,method,params})+'\n');
    const {value}=await lines.next();
    const reply=JSON.parse(value);
    assert.equal(reply.id,serial);
    return reply;
  };
  // This protocol-level test host explicitly accepts proposals. Tests that
  // exercise rejection or isolation use send() to control the receipt.
  const call=async(method,params={})=>{
    if (method==='source.setFile' && params.expectedText==null) {
      const snapshot=await call('project.snapshot');
      params={expectedText:snapshot.files[params.file],expectedRevision:snapshot.revision,...params};
    }
    if (method==='project.save' && !params.validationToken) {
      const prepared=await call('project.prepareSave');
      if (prepared.error) return prepared;
      params={validationToken:prepared.token,...params};
    }
    const reply=await send(method,params);
    if (reply.candidate) {
      const receipt=await send('transaction.resolve',{token:reply.candidate.token,accept:true});
      if (receipt.error) return {error:receipt.error};
    }
    return reply.error ? {error:reply.error} : reply.result;
  };
  assert.equal((await call('project.open',{path:root,appData:path.join(temp,'app-data'),validateEdits})).entry,'index.html');
  return {root,entry,call,send,sourcePath};
}

test('undo image import removes both the source edit and the pending asset',async t=>{
  const {root,entry,call,sourcePath}=await project(t);
  const imported=await call('asset.importImage',{sourcePath});
  assert.equal(imported.applied,true);
  const target=path.join(root,imported.assetPath);
  assert.equal((await call('history.undo')).applied,true);
  assert.equal((await call('project.save')).saved,true);
  assert.equal(fs.readFileSync(entry,'utf8'),original);
  assert.equal(fs.existsSync(target),false);
  assert.equal((await call('history.redo')).applied,true);
  assert.equal((await call('project.save')).saved,true);
  assert.deepEqual(fs.readFileSync(target),image);
  assert.match(fs.readFileSync(entry,'utf8'),/<image /);
});

test('obstructed asset save leaves authored source unchanged',async t=>{
  const {root,entry,call,sourcePath}=await project(t);
  assert.equal((await call('asset.importImage',{sourcePath})).applied,true);
  fs.writeFileSync(path.join(root,'assets'),'owner');
  assert.ok((await call('project.save')).error);
  assert.equal(fs.readFileSync(entry,'utf8'),original);
  assert.equal(fs.readFileSync(path.join(root,'assets'),'utf8'),'owner');
});

test('save refuses a validation token after a newer candidate edit',async t=>{
  const {entry,call,sourcePath}=await project(t);
  assert.equal((await call('asset.importImage',{sourcePath})).applied,true);
  const prepared=await call('project.prepareSave');
  assert.equal(typeof prepared.token,'string');
  await call('source.setFile',{file:'index.html',text:original+'<!--new-->'});
  assert.equal((await call('project.save',{validationToken:prepared.token})).error?.code,'STALE_MAPPING');
  assert.equal(fs.readFileSync(entry,'utf8'),original);
});

test('SVG dependencies travel with the source through undo, redo and save',async t=>{
  const {root,entry,call}=await project(t);
  const file='assets/svg-dependency.png';
  const imported=await call('vector.importSVG',{groupId:'embedded',
    markup:'<g id="embedded"><svg><image href="./assets/svg-dependency.png"/></svg></g>',
    resources:{[file]:image.toString('base64')}});
  assert.equal(imported.applied,true);
  assert.deepEqual((await call('project.prepareSave')).pendingAssets,{[file]:image.toString('base64')});
  assert.deepEqual((await call('history.undo')).pendingAssetPaths,[]);
  assert.deepEqual((await call('history.redo')).restoredAssets,{[file]:image.toString('base64')});
  assert.equal((await call('project.save')).saved,true);
  assert.deepEqual(fs.readFileSync(path.join(root,file)),image);
  assert.match(fs.readFileSync(entry,'utf8'),/svg-dependency.png/);
});

test('a GSAP tween exposes numeric arguments without replacing computed properties',async t=>{
  const {call}=await project(t);
  const text='<svg><rect id="tile"/></svg><script>gsap.to("#tile", {duration:2, opacity:0.2, x: computeX()})</script>';
  const changed=await call('source.setFile',{file:'index.html',text});
  const property=changed.model.properties.find(p=>p.name==='gsap.opacity');
  assert.ok(property);
  assert.equal(changed.model.properties.some(p=>p.name==='gsap.x'),false);
  const request={file:property.file,start:property.start,end:property.end,expected:property.value};
  assert.equal((await call('edit.literal',{...request,replacement:'2'})).error?.code,'INVALID_VALUE');
  const edit=await call('edit.literal',{...request,replacement:'0.6'});
  assert.equal(edit.patchedFiles['index.html'],text.replace('0.2','0.6'));
  assert.equal((await call('edit.literal',{...request,replacement:'0.3'})).error?.code,'STALE_MAPPING');
});

async function bindRect(call,{untraced=false}={}) {
  const {revision,originTable}=await call('project.traceDraft');
  const locate=tag=>({revision,index:originTable.find(x=>x.tag===tag).index});
  const node={runtime:true,tag:'rect',id:'anonymous',permanentId:'first'};
  if (!untraced) node.origin=locate('rect');
  assert.deepEqual(await call('project.bindFrame',{revision,time:0,root:locate('svg'),nodes:[node]}),{instances:[]});
}

test('in-flight edit, validation refusal and mismatched resolution never leak draft or history',async t=>{
  const {call,send,entry}=await project(t,true);
  await bindRect(call);
  const first={layerId:'anonymous',key:'width',value:'14'};
  const [a,b]=await Promise.all([send('property.set',first),send('property.set',{...first,value:'17'})]);
  assert.equal(a.result.applied,true);
  assert.equal(a.candidate.files['index.html'],original.replace('width="10"','width="14"'));
  assert.equal(b.error.code,'SAVE_BUSY');
  assert.equal((await call('transaction.resolve',{token:'stale',accept:true})).error.code,'STALE_MAPPING');
  assert.equal((await call('project.prepareSave')).error.code,'SAVE_BUSY');
  await call('transaction.resolve',{token:a.candidate.token,accept:false});
  assert.equal((await call('project.prepareSave')).files['index.html'],original);
  assert.equal((await call('history.undo')).applied,false);
  const retry=await send('property.set',first);
  assert.equal(retry.result.applied,true);
  await call('transaction.resolve',{token:retry.candidate.token,accept:true});
  assert.equal((await call('property.set',{...first,value:'18'})).error.code,'STALE_MAPPING');
  const undo=await send('history.undo');
  assert.equal(undo.candidate.files['index.html'],original);
  await call('transaction.resolve',{token:undo.candidate.token,accept:false});
  assert.equal((await call('project.prepareSave')).files['index.html'],retry.candidate.files['index.html']);
  assert.equal(fs.readFileSync(entry,'utf8'),original);
});

test('unbound runtime node never obtains an implicit transform scope from a source ID',async t=>{
  const {call,send}=await project(t,true);
  const {revision}=await call('project.traceDraft');
  const manual=await send('source.setFile',{file:'index.html',text:original.replace('<rect ','<rect id="anonymous" '),
    expectedRevision:revision,expectedText:original});
  await call('transaction.resolve',{token:manual.candidate.token,accept:true});
  await bindRect(call,{untraced:true});
  const scope=await call('edit.scope',{objectId:'anonymous'});
  assert.equal(scope.canGlobal,false);
  assert.equal(scope.canLocal,false);
  const edit=await call('edit.transform',{objectId:'anonymous',delta:{dx:4}});
  assert.equal(edit.previewOnly,true);
  assert.equal(edit.applied,false);
  assert.equal((await call('history.undo')).label,'Edit index.html');
});

test('a newly created node must be present at the proposed frame, not only in source',async t=>{
  const {call,send}=await project(t,true);
  await bindRect(call);
  const edit=await send('vector.createShape',{tag:'circle',layerId:'new-circle',attributes:{r:4}});
  assert.deepEqual(edit.candidate.validation.checks[0],{id:'new-circle',time:0});
  await call('transaction.resolve',{token:edit.candidate.token,accept:false});
  assert.equal((await call('project.prepareSave')).files['index.html'],original);
});

test('the manager reserves the draft synchronously before yielding to the editor',async()=>{
  const {TransactionManager}=require('../transaction-manager.cjs');
  const manager=new TransactionManager({project:{assets:{digest:""},workspace:{checkpoint:()=>()=>{}}}},()=>{},()=>{});
  let done;
  const first=manager.run('layer.delete',()=>new Promise(resolve=>{done=resolve;}));
  const second=manager.run('layer.reorder',()=>({applied:false}));
  await assert.rejects(second,{code:'SAVE_BUSY'});
  done({applied:false});
  await first;
});

test('source literals use exact anonymous spans and shared definitions require explicit scope',async t=>{
  const {call}=await project(t);
  const file='index.html';
  const text='<style>.accent{fill:#112233}</style><svg><rect class="accent" width="8" style="opacity:.3"/><circle class="accent" r="4"/></svg>';
  const {model}=await call('source.setFile',{file,text});
  function literal(name) {
    const p=model.properties.find(item=>item.name===name);
    assert.ok(p?.editable);
    return {file,start:p.start,end:p.end,expected:p.raw??p.value,shared:p.confirmShared};
  }
  const shared=literal('fill');
  assert.equal(shared.shared,true);
  assert.equal(literal('width').shared,false);
  assert.equal(literal('opacity').shared,false);
  const request={...shared,replacement:'#445566'};
  assert.equal((await call('edit.literal',request)).error.code,'SHARED_SCOPE_REQUIRED');
  assert.equal((await call('edit.literal',{...request,expected:undefined,scope:'global'})).error.code,'STALE_MAPPING');
  const edited=await call('edit.literal',{...request,scope:'global'});
  assert.equal(edited.patchedFiles[file],text.replace('#112233','#445566'));
  const local=await call('edit.literal',{...literal('opacity'),replacement:'.7'});
  assert.equal(local.patchedFiles[file],text.replace('#112233','#445566').replace('.3','.7'));
});

test('P0-05 external adoption rejects old editor text even with the latest revision',async t=>{
  const {call,entry}=await project(t);
  const fresh=original.replace('width="10"','width="27"');
  fs.writeFileSync(entry,fresh);
  const save=await call('project.save');
  assert.ok(save.saved);
  const stale=await call('source.setFile',{file:'index.html',expectedRevision:save.revision,
    expectedText:original,text:original+'<!--author-->'});
  assert.equal(stale.error?.code,'STALE_MAPPING');
  const current=await call('project.prepareSave');
  assert.equal(current.files['index.html'],fresh);
  const changed=await call('source.setFile',{file:'index.html',expectedRevision:save.revision,
    expectedText:fresh,text:fresh+'<!--author-->'});
  assert.equal(changed.applied,true);
  assert.ok((await call('project.save')).saved);
  assert.equal(fs.readFileSync(entry,'utf8'),fresh+'<!--author-->');
});

test('P0-05 clean save returns adopted workspace text and invalidates obsolete history',async t=>{
  const {call,entry}=await project(t);
  const file='index.html';
  await call('source.setFile',{file,text:original+'<!--old-->'});
  await call('project.save');
  const fresh=original.replace('width="10"','width="42"');
  fs.writeFileSync(entry,fresh);
  const save=await call('project.save');
  assert.equal(save.snapshot?.files[file],fresh);
  assert.equal(save.snapshot.revision,save.revision);
  assert.equal((await call('history.undo')).applied,false);
  assert.equal(fs.readFileSync(entry,'utf8'),fresh);
});

test('manual source edits need WebKit acceptance before moving the history cursor',async t=>{
  const {call,send,entry}=await project(t,true);
  const file='index.html';
  const {revision}=await call('project.traceDraft');
  const tryText=text=>send('source.setFile',{file,text,expectedText:original,expectedRevision:revision});
  const invalid=await tryText(original+'<script>throw Error("validation sentinel")</script>');
  assert.ok(invalid.candidate?.requiresValidation);
  await call('transaction.resolve',{token:invalid.candidate.token,accept:false});
  assert.equal((await call('project.prepareSave')).files[file],original);
  assert.equal((await call('history.undo')).applied,false);
  const next=await tryText(original+'<!--ok-->');
  assert.ok(next.candidate?.requiresValidation);
  await call('transaction.resolve',{token:next.candidate.token,accept:true});
  const undo=await send('history.undo');
  assert.equal(undo.candidate.files[file],original);
  await call('transaction.resolve',{token:undo.candidate.token,accept:true});
  assert.equal((await call('project.prepareSave')).dirty,false);
  assert.equal(fs.readFileSync(entry,'utf8'),original);
});

test('HTML review includes staged image bytes before saving and excludes undone assets',async t=>{
  const {call,sourcePath,entry}=await project(t);
  const imported=await call('asset.importImage',{sourcePath});
  assert.equal(imported.applied,true);
  async function review(name) {
    const outputPath=path.join(path.dirname(sourcePath),name+'.html');
    const result=await call('export.htmlReview',{outputPath});
    assert.equal(result.error,undefined);
    return fs.readFileSync(outputPath,'utf8');
  }
  assert.ok((await review('pending')).includes(image.toString('base64')));
  assert.equal(fs.readFileSync(entry,'utf8'),original);
  assert.ok((await call('history.undo')).applied);
  assert.ok(!(await review('restored')).includes(image.toString('base64')));
  await call('history.redo');
  await call('project.save');
  assert.ok((await review('saved')).includes(image.toString('base64')));
});

test('a change during validation cannot commit the prior candidate or advance undo',async t=>{
  const {call,send,entry}=await project(t,true);
  await bindRect(call);
  const {candidate}=await send('property.set',{layerId:'anonymous',key:'width',value:'39'});
  assert.ok(candidate);
  const external=original.replace('width="10"','width="44"');
  fs.writeFileSync(entry,external);
  const result=await call('transaction.resolve',{token:candidate.token,accept:true});
  assert.equal(result.error?.code,'EXTERNAL_CONFLICT');
  assert.equal((await call('history.undo')).applied,false);
  assert.equal((await call('project.prepareSave')).files['index.html'],external);
});

test('pending resources, history and reader revisions are a single snapshot',async t=>{
  const {call,sourcePath}=await project(t);
  const audio=path.join(path.dirname(sourcePath),'score.wav');
  fs.writeFileSync(audio,'RIFFexample');
  const before=await call('project.traceDraft');
  const added=await call('asset.importAudio',{sourcePath:audio});
  assert.ok(added.applied);
  const after=await call('project.traceDraft');
  assert.notEqual(after.revision,before.revision);
  assert.equal(added.revision,after.revision);
  assert.equal(after.pendingAssets[added.assetPath],Buffer.from('RIFFexample').toString('base64'));
  const stale=await call('source.setFile',{file:'index.html',text:original+'<!--old-->',expectedText:original,
    expectedRevision:before.revision});
  assert.equal(stale.error?.code,'STALE_MAPPING');
  const undo=await call('history.undo');
  assert.equal(undo.revision,before.revision);
  assert.ok(undo.snapshot.epoch>after.epoch);
  assert.deepEqual(undo.snapshot.pendingAssets,{});
  const redo=await call('history.redo');
  assert.equal(redo.revision,after.revision);
  assert.ok(redo.snapshot.epoch>undo.snapshot.epoch);
  assert.deepEqual(redo.snapshot.pendingAssets,after.pendingAssets);
});

test('syntax errors never advance the accepted source history even without a WebKit client',async t=>{
  const {call}=await project(t);
  const file='index.html',good=original+'<!--ok-->';
  const change=await call('source.setFile',{file,text:good});
  const invalid=await call('source.setFile',{file,text:original+'<script>const = 1;</script>'});
  assert.equal(invalid.error?.code,'SYNTAX_ERROR');
  assert.equal((await call('project.prepareSave')).revision,change.revision);
  assert.equal((await call('history.undo')).patchedFiles[file],original);
  assert.equal((await call('history.redo')).patchedFiles[file],good);
});

test('reverting an import drops its unsaved bytes and undo restores the same source and resource',async t=>{
  const {call,sourcePath}=await project(t);
  const {assetPath}=await call('asset.importImage',{sourcePath});
  const previous=await call('project.prepareSave');
  const revert=await call('source.revertFile',{file:'index.html'});
  assert.ok(revert.reverted);
  assert.equal(revert.dirty,false);
  assert.deepEqual(revert.snapshot.pendingAssets,{});
  const undo=await call('history.undo');
  assert.deepEqual(undo.snapshot.files,previous.files);
  assert.equal(undo.snapshot.pendingAssets[assetPath],image.toString('base64'));
});

test('X1 rejects stale input and frame tokens when undo restores identical bytes',async t=>{
  const {call}=await project(t);
  const file='index.html';
  const old=await call('project.traceDraft');
  await call('source.setFile',{file,text:original+'<!--ok-->'});
  const undo=await call('history.undo');
  assert.equal(undo.snapshot.files[file],original);
  assert.equal(undo.revision,old.revision);
  assert.equal(undo.snapshot.documentId,old.documentId);
  assert.equal(undo.snapshot.epoch,old.epoch+2);
  const staleFrame=await call('project.bindFrame',{revision:old.revision,expectedEpoch:old.epoch,time:0,nodes:[]});
  assert.equal(staleFrame.error?.code,'STALE_MAPPING');
  const stale=await call('source.setFile',{file,text:original+'<!--late-->',expectedText:original,expectedRevision:old.revision,expectedEpoch:old.epoch});
  assert.equal(stale.error?.code,'STALE_MAPPING');
  assert.equal((await call('project.prepareSave')).historyState.canRedo,true);
});

test('discarding unaccepted input returns a complete unchanged workspace and analysis',async t=>{
  const {call}=await project(t);
  const res=await call('source.revertFile',{file:'index.html'});
  assert.equal(res.reverted,true);
  assert.equal(res.instrumentedFile,original);
  assert.ok(Array.isArray(res.originTable));
  assert.equal(res.snapshot.historyState.canUndo,false);
});

test('candidates stay isolated until acceptance and duplicate receipts cannot publish twice',async t=>{
  const {send,call}=await project(t);
  const originalView=await call('project.snapshot');
  const text=original+'<!--candidate-->';
  const params={file:'index.html',text,expectedRevision:originalView.revision,expectedText:original};
  const proposal=await send('source.setFile',params);
  assert.ok(proposal.candidate?.token,'opening without validation options must not skip the candidate');
  const read=await call('project.snapshot');
  assert.deepEqual(read,originalView);
  const token=proposal.candidate.token;
  await call('transaction.resolve',{token,accept:true});
  const accepted=await call('project.snapshot');
  assert.equal(accepted.files['index.html'],text);
  assert.equal(accepted.historyState.count,1);
  assert.equal((await call('transaction.resolve',{token,accept:false})).error.code,'STALE_MAPPING');
  assert.deepEqual(await call('project.snapshot'),accepted);
});

test('X1 text-only save publishes a new epoch and each reviewed save token can be consumed only once',async t=>{
  const {call}=await project(t,true);
  const edit=await call('source.setFile',{file:'index.html',text:original+'<!--author-->'});
  const ticket=await call('project.prepareSave');
  const save=()=>call('project.save',{validationToken:ticket.token});
  const saved=await save();
  const replayed=await save();
  assert.equal(saved.snapshot.revision,edit.snapshot.revision);
  assert.ok(saved.snapshot.epoch>edit.snapshot.epoch);
  assert.equal(saved.snapshot.dirty,false);
  assert.equal(replayed.error?.code,'STALE_MAPPING');
  const clean=await call('project.prepareSave');
  await call('project.save',{validationToken:clean.token});
  assert.equal((await call('project.save',{validationToken:clean.token})).error?.code,'STALE_MAPPING');
});

test('P0-02 changing the shot table invalidates a previously valid bound frame',async t=>{
  const {call,send}=await project(t,true);
  await bindRect(call);
  await call('project.setAuthorCues',{cues:[{id:'later',start:1,end:3}]});
  const request=await send('property.set',{layerId:'anonymous',key:'width',value:'33'});
  assert.equal(request.candidate,undefined);
  assert.equal(request.error?.code,'STALE_MAPPING');
});

test('P0-05 discarding a conflicted source requires the reviewed disk version and preserves another dirty document',async t=>{
  const {call,entry,send,root}=await project(t,true);
  fs.writeFileSync(path.join(root,'other.html'),original);
  await call('project.scan');
  await call('source.setFile',{file:'index.html',text:original+'<!--draft-->'});
  const second=original+'<!--second-->';
  await call('source.setFile',{file:'other.html',text:second});
  const external=original+'<!--outside-->';
  fs.writeFileSync(entry,external);
  assert.equal((await call('project.scan')).conflicts.length,1);
  const revert=()=>send('source.revertFile',{file:'index.html'});
  const first=await revert();
  assert.equal(first.candidate?.files['index.html'],external);
  fs.writeFileSync(entry,external+' ');
  const stale=await call('transaction.resolve',{accept:true,token:first.candidate.token});
  assert.ok(stale.error);
  assert.equal((await call('project.scan')).snapshot.files['index.html'],original+'<!--draft-->');
  const accepted=await call('source.revertFile',{file:'index.html'});
  assert.equal(accepted.snapshot.files['index.html'],external+' ');
  assert.equal(accepted.snapshot.files['other.html'],second);
  assert.deepEqual(accepted.snapshot.dirtyFiles,['other.html']);
  assert.equal(fs.readFileSync(entry,'utf8'),external+' ');
  assert.equal((await call('project.save')).saved,true);
  assert.equal(fs.readFileSync(path.join(root,'other.html'),'utf8'),second);
});

test('P0-04 source literals honor SVG reference owners even outside the current frame',async t=>{
  const {call,send}=await project(t,true);
  const file='index.html';
  const text='<svg><circle id="dot" fill="#ff0000"/><use id="a" href="#dot"/><use id="b" href="#dot"/></svg>';
  const {model}=await call('source.setFile',{file,text});
  const field=model.properties.find(p=>p.name==='fill');
  const request={file,start:field.start,end:field.end,expected:field.value,replacement:'#0000ff'};
  const result=await send('edit.literal',request);
  assert.equal(result.candidate,undefined);
  assert.equal(field.confirmShared,true);
  assert.equal(result.error?.code,'SHARED_SCOPE_REQUIRED');
});


for (const external of [false,true]) test('X1 discard after visual edit also retires its identity changes, external='+external,async t=>{
  const {entry,call}=await project(t,true);
  const baseline=await call('project.snapshot');
  await bindRect(call);
  const res=await call('property.set',{layerId:'anonymous',key:'opacity',value:'0.5'});
  assert.equal(res.applied,true);
  const disk=external?original+'<!--outside-->':original;
  if (external) fs.writeFileSync(entry,disk);
  const discarded=await call('source.revertFile',{file:'index.html'});
  assert.equal(discarded.error?.message,undefined);
  assert.equal(discarded.snapshot.files['index.html'],disk);
  assert.deepEqual(discarded.snapshot.originAliases,baseline.originAliases);
  assert.equal(discarded.snapshot.dirty,false);
  if (external) assert.equal(discarded.snapshot.historyState.canUndo,false);
  else {
    const undo=await call('history.undo');
    assert.deepEqual(undo.snapshot.originAliases,res.snapshot.originAliases);
    assert.equal(undo.snapshot.files['index.html'],res.snapshot.files['index.html']);
  }
});


test('literal planning ties the exact value and all shared uses to the bound frame',async t=>{
  const {call,send}=await project(t,true);
  const file='index.html',text='<svg><circle id="dot" fill="#ff0000"/><use id="a" href="#dot"/><use id="b" href="#dot"/></svg>';
  const {model}=await call('source.setFile',{file,text});
  const {revision,originTable}=await call('project.traceDraft');
  const bind=locked=>call('project.bindFrame',{revision,time:0,nodes:originTable.filter(o=>['circle','use'].includes(o.tag)).map((o,i)=>({
    runtime:true,tag:o.tag,id:['dot','a','b'][i],locked:locked && i===2,origin:{index:o.index,revision}
  }))});
  await bind(false);
  const {start,end,value}=model.properties.find(p=>p.name==='fill');
  const method='edit.literal',params={file,start,end,expected:value,replacement:'#0000ff',scope:'global'};
  const inspect=()=>call('operation.inspect',{method,params});
  const plan=await inspect();
  assert.equal(plan.ok,true);
  assert.deepEqual(plan.targets.sort(),['a','b','dot']);
  assert.equal(plan.scopeInfo.requiresChoice,true);
  assert.equal((await send(method,params)).error?.code,'SHARED_SCOPE_REQUIRED');
  assert.equal((await send(method,{...params,replacement:'#ffffff',planDigest:plan.digest})).error?.code,'STALE_MAPPING');
  await bind(true);
  assert.equal((await inspect()).error.code,'LOCKED');
  await bind(false);
  assert.equal((await send(method,{...params,planDigest:plan.digest})).error?.code,'STALE_MAPPING');
  const accepted=await call(method,{...params,planDigest:(await inspect()).digest});
  assert.equal(accepted.snapshot.files[file],text.replace('#ff0000','#0000ff'));
});


test('a validated save token does not authorize a mismatched input epoch or document',async t=>{
  const {call,entry}=await project(t);
  const current=await call('source.setFile',{file:'index.html',text:original+'<!--edit-->'});
  for (const stale of [{expectedEpoch:current.snapshot.epoch-1},{expectedDocumentId:'different-workspace'},
    {expectedRevision:'different-content'}]) {
    const view=await call('project.prepareSave');
    const response=await call('project.save',{validationToken:view.token,...stale});
    assert.equal(response.error?.code,'STALE_MAPPING');
    assert.equal(fs.readFileSync(entry,'utf8'),original);
    assert.equal((await call('project.snapshot')).dirty,true);
  }
  assert.equal((await call('project.save')).saved,true);
});

test('closed response pipe ends the child without a second reply or broken pipe crash',async t=>{
  const child=spawn(process.execPath,[path.join(__dirname,'../bridge.cjs')]);
  const exited=new Promise(resolve=>child.once('close',resolve));
  t.after(()=>{if (child.exitCode==null) child.kill()});
  let log='';
  child.stderr.setEncoding('utf8').on('data',chunk=>{log+=chunk});
  child.stdout.destroy();
  child.stdin.end('{"id":1,"method":"ping"}\n');
  assert.equal(await exited,0,log);
  assert.doesNotMatch(log,/EPIPE/);
});

test('single-file dependency admission is path controlled and refreshes just the accepted revision',async t=>{
  const {call,root,entry,sourcePath}=await project(t);
  const files={'colors.json':'{"v":3}','module.js':"export {a} from './child.mjs'",'child.mjs':'export const a=42',
    'unrelated.js':'throw 3','before.json':'{}'};
  for (const [file,text] of Object.entries(files)) fs.writeFileSync(path.join(root,file),text);
  fs.symlinkSync(sourcePath,path.join(root,'alias.png'));
  fs.linkSync(sourcePath,path.join(root,'hard.png'));
  const base=await call('project.open',{path:entry});
  const admit=file=>call('project.requestResource',{file});
  for (const file of ['../sample.png','/foo','alias.png','hard.png','.motif/meta.json','node_modules/x.js','a/../colors.json','x\\y']) {
    assert.ok((await admit(file)).error,file);
  }
  assert.equal((await call('project.snapshot')).epoch,base.epoch);
  const a=await admit('colors.json');
  assert.ok(a.snapshot,a.error?.message);
  assert.notEqual(a.snapshot.revision,base.revision);
  assert.deepEqual(a.snapshot.assetFiles,['colors.json']);
  assert.deepEqual(Object.keys(a.snapshot.files),['index.html']);
  assert.equal((await admit('colors.json')).snapshot.epoch,a.snapshot.epoch);
  const edit=await call('source.setFile',{file:'index.html',text:original+'<!--x-->'});
  const b=await admit('module.js');
  assert.deepEqual(Object.keys(b.snapshot.files).sort(),['child.mjs','index.html','module.js']);
  assert.equal(b.snapshot.files['index.html'],edit.snapshot.files['index.html']);
  assert.ok((await call('history.undo')).applied);
  assert.deepEqual((await call('project.prepareSave')).assetFiles,['colors.json']);
  fs.writeFileSync(path.join(root,'colors.json'),'{"v":7}');
  assert.equal((await admit('before.json')).error?.code,'EXTERNAL_CONFLICT');
});

test('unconfirmed single-file dependencies stay private and are rechecked after validation',async t=>{
  const {call,send,root,entry}=await project(t,true);
  const pathName=path.join(root,'data.json');
  fs.writeFileSync(pathName,'{}');
  const base=await call('project.open',{path:entry});
  const text=original+"<script>fetch('data.json')</script>";
  const propose=()=>send('source.setFile',{file:'index.html',text,expectedRevision:base.revision,expectedText:original});
  for (const accept of [false,true]) {
    const {candidate}=await propose();
    assert.deepEqual(candidate.assetFiles,['data.json']);
    assert.deepEqual((await call('project.snapshot')).assetFiles,[]);
    if (accept) fs.writeFileSync(pathName,'{"changed":true}');
    const result=await call('transaction.resolve',{token:candidate.token,accept});
    if (accept) assert.equal(result.error?.code,'EXTERNAL_CONFLICT');
    const current=await call('project.snapshot');
    assert.deepEqual(current.assetFiles,[]);
    assert.equal(current.revision,base.revision);
    assert.equal(current.historyState.canUndo,false);
  }
  const committed=await call('source.setFile',{file:'index.html',text});
  assert.equal(committed.applied,true);
  assert.equal((await call('project.save')).saved,true);
  assert.equal(fs.readFileSync(entry,'utf8'),text);
})

test('single-file history releases provisional dependencies and checks their bytes before redo',async t=>{
  const {call,root,entry}=await project(t,true);
  fs.writeFileSync(path.join(root,'data.json'),'{"current":1}');
  const base=await call('project.open',{path:entry});
  const text=original+"<script>fetch('data.json')</script>";
  const change=await call('source.setFile',{file:'index.html',text});
  const undo=await call('history.undo');
  assert.equal(undo.snapshot.revision,base.revision);
  assert.deepEqual(undo.snapshot.assetFiles,[]);
  assert.equal((await call('history.redo')).snapshot.revision,change.revision);
  await call('history.undo');
  fs.writeFileSync(path.join(root,'data.json'),'{"current":2}');
  assert.equal((await call('history.redo')).error?.code,'EXTERNAL_CONFLICT');
  assert.equal((await call('project.snapshot')).revision,base.revision);
});

test('single-file removing a static module can be saved and undone without rewriting the module',async t=>{
  const {call,root,entry}=await project(t,true);
  const initial=original+'<script src="palette.js"></script>', module='const tone="gray"';
  fs.writeFileSync(entry,initial);
  fs.writeFileSync(path.join(root,'palette.js'),module);
  await call('project.open',{path:entry});
  const edit=await call('source.setFile',{file:'index.html',text:original});
  assert.equal(edit.applied,true);
  const saved=await call('project.save');
  assert.equal(saved.saved,true,saved.error?.message);
  assert.equal(fs.readFileSync(path.join(root,'palette.js'),'utf8'),module);
  assert.equal(fs.readFileSync(entry,'utf8'),original);
  assert.equal((await call('history.undo')).applied,true);
  assert.equal((await call('project.save')).saved,true);
  assert.equal(fs.readFileSync(entry,'utf8'),initial);
});

for (const through of [false,true]) test('redo checks a previously released module even after fresh runtime admission: '+through,async t=>{
  const {call,root,entry}=await project(t,true);
  const color=path.join(root,'tone.mjs');
  fs.writeFileSync(color,"export const color='red'");
  fs.writeFileSync(path.join(root,'palette.mjs'),"export {color} from './tone.mjs'");
  const first=through?'palette.mjs':'tone.mjs';
  const text=original+'<script type="module" src="'+first+'"></script>';
  const base=await call('project.open',{path:entry});
  assert.equal((await call('source.setFile',{file:'index.html',text})).applied,true);
  assert.equal((await call('history.undo')).snapshot.revision,base.revision);
  fs.writeFileSync(color,"export const color='tan'");
  const seen=await call('project.requestResource',{file:'tone.mjs'});
  assert.equal(seen.snapshot.historyState.canRedo,true);
  assert.equal((await call('history.redo')).error?.code,'EXTERNAL_CONFLICT');
  assert.deepEqual(await call('project.snapshot'),seen.snapshot);
});

test('locally saved module edits remain undoable through first admission and redo',async t=>{
  const {call,root,entry}=await project(t,true);
  const tone="export const color='red'", next="export const color='tan'";
  fs.writeFileSync(path.join(root,'tone.mjs'),tone);
  const text=original+'<script type="module" src="tone.mjs"></script>';
  await call('project.open',{path:entry});
  await call('source.setFile',{file:'index.html',text});
  await call('source.setFile',{file:'tone.mjs',text:next});
  assert.equal((await call('project.save')).saved,true);
  assert.equal((await call('history.undo')).snapshot.files['tone.mjs'],tone);
  assert.equal((await call('history.undo')).snapshot.files['index.html'],original);
  const redo=await call('history.redo');
  assert.equal(redo.snapshot?.files['index.html'],text,redo.error?.message);
  assert.equal(redo.snapshot.files['tone.mjs'],tone);
  assert.equal((await call('history.redo')).snapshot.files['tone.mjs'],next);
})

test('a reusable source with ESM dependencies is one editable workspace transaction',async t=>{
  const {call,send,entry,root,sourcePath}=await project(t);
  const module=path.join(path.dirname(sourcePath),'spark.js');
  fs.writeFileSync(path.join(path.dirname(sourcePath),'shade.js'),'export const tint="red"; // authored');
  fs.writeFileSync(module,'import {tint} from "./shade.js";\nexport const glow=t=>`<circle cx="${t}" fill="${tint}"/>`;');
  const baseline=await call('project.snapshot');
  const refused=await send('asset.add',{sourcePath:module});
  assert.ok(refused.candidate,JSON.stringify(refused));
  assert.deepEqual(await call('project.snapshot'),baseline);
  await call('transaction.resolve',{token:refused.candidate.token,accept:false});
  assert.deepEqual(await call('project.snapshot'),baseline);
  const added=await call('asset.add',{sourcePath:module});
  assert.equal(added.applied,true,JSON.stringify(added));
  const {files,historyState}=added.snapshot;
  assert.equal(historyState.count,1);
  assert.equal(Object.keys(files).length,3);
  assert.equal(files['index.html'],original);
  assert.equal(fs.existsSync(path.join(root,'assets')),false);
  const shade=Object.keys(files).find(file=>files[file].includes('// authored'));
  assert.ok(shade);
  assert.ok(files[added.assetPath].includes('./'+path.basename(shade)));
  const duplicate=await call('asset.add',{sourcePath:module});
  assert.ok(!duplicate.applied);
  assert.equal((await call('project.snapshot')).historyState.count,1);
  const undo=await call('history.undo');
  assert.deepEqual(undo.snapshot.files,baseline.files);
  assert.equal(undo.snapshot.dirty,false);
  const redo=await call('history.redo');
  assert.deepEqual(redo.snapshot.files,files);
  const replacement=files[shade].replace('"red"','"navy"');
  assert.equal((await call('source.setFile',{file:shade,text:replacement})).applied,true);
  const saved=await call('project.save');
  assert.ok(saved.saved,JSON.stringify(saved));
  assert.equal(fs.readFileSync(path.join(root,shade),'utf8'),replacement);
  assert.equal(fs.readFileSync(entry,'utf8'),original);
  assert.equal((await call('project.scan')).dirty,false);
  const originalShade=await call('history.undo');
  assert.equal(originalShade.snapshot.files[shade],files[shade]);
  await call('history.undo');
  assert.ok(fs.existsSync(path.join(root,shade)),'undo must not silently delete saved files');
});

test('unadmitted dependency, traversal, links and a collision before save cannot publish over user bytes',async t=>{
  const {root,sourcePath,call}=await project(t);
  const dir=path.join(path.dirname(sourcePath),'pack');
  fs.mkdirSync(dir);
  const source=path.join(dir,'page.js');
  fs.symlinkSync(sourcePath,path.join(dir,'image.png'));
  fs.linkSync(sourcePath,path.join(dir,'link.png'));
  const base=await call('project.snapshot');
  for (const ref of ['./absent.js','../sample.png','./image.png','./link.png','file:///tmp/scene.js','https://invalid.example/base.js']) {
    fs.writeFileSync(source,`import "${ref}";`);
    const result=await call('asset.add',{sourcePath:source});
    assert.ok(!result.applied && (result.reason || result.error),ref);
    assert.deepEqual(await call('project.snapshot'),base);
  }
  fs.writeFileSync(source,'export const value = 1;');
  const put=await call('asset.add',{sourcePath:source});
  assert.ok(put.applied,JSON.stringify(put));
  fs.mkdirSync(path.join(root,'assets'));
  const collision=path.join(root,put.assetPath);
  fs.writeFileSync(collision,'// somebody else');
  assert.ok((await call('project.save')).error);
  assert.equal(fs.readFileSync(collision,'utf8'),'// somebody else');
});

test('preview a retime from the actual plan without publishing a candidate, touching history or writing files',async t=>{
  const {root,send,call}=await project(t,true);
  const folder=path.join(path.dirname(root),'gesture');
  fs.mkdirSync(folder);
  const source='export const duration=12;export function frameSVG(t){return `<svg>${t>=2 && t<8 ? `<rect x="${t-2}"/>` : ""}</svg>`}';
  const file=path.join(folder,'scene.js');
  fs.writeFileSync(file,source);
  await call('project.open',{path:folder,appData:path.join(path.dirname(root),'app-data'),validateEdits:true});
  const initial=await call('project.snapshot');
  const {revision,placements}=await call('project.traceDraft',{duration:12});
  await call('project.bindFrame',{revision,nodes:[],timeTarget:{kind:'instance'},time:0,duration:12});
  const params={action:'stretchStart',at:5,placementIds:[placements[0].id]};
  const preview=await send('timeline.preview',params);
  assert.ok(preview.result?.files,preview.error?.message??preview.result?.reason);
  assert.equal(preview.candidate,undefined);
  assert.ok((await import('data:text/javascript,'+encodeURIComponent(preview.result.files['scene.js']))).frameSVG(6).includes('x="2"'));
  assert.deepEqual(await call('project.snapshot'),initial);
  assert.equal((await call('history.undo')).applied,false);
  const rejected=await call('timeline.preview',{...params,lockedPlacementIds:params.placementIds});
  assert.ok(rejected.reason && !rejected.files);
  assert.equal(fs.readFileSync(file,'utf8'),source);
  const actual=await send('timeline.edit',params);
  assert.equal(actual.candidate?.files['scene.js'],preview.result.files['scene.js']);
  await call('transaction.resolve',{token:actual.candidate.token,accept:false});
});
