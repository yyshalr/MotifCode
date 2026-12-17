'use strict';

const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {execFileSync}=require('node:child_process');
const {EngineProject}=require('../runtime/engine/project.cjs');
const {SaveJournal}=require('../runtime/engine/save-journal.cjs');

const before='<svg xmlns="http://www.w3.org/2000/svg"><rect width="10"/></svg>';
const after=before.replace('10','20');
const asset='assets/shape.png';

function fixture(t) {
  const temp=fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(),'motif-recover-')));
  t.after(()=>fs.rmSync(temp,{recursive:true,force:true}));
  const root=path.join(temp,'工程 copy'), appData=path.join(temp,'Application Support','MotifCode','SourceBridge');
  const legacy=path.join(temp,'motif-code-swift-appdata');
  fs.mkdirSync(root);
  const source=path.join(root,'art.svg');
  const request=(method,selection=root)=>{
    const params={path:selection,appData};
    const input=JSON.stringify({id:1,method,params})+'\n';
    return JSON.parse(execFileSync(process.execPath,[require.resolve('../bridge.cjs')],
      {input,encoding:'utf8',env:{...process.env,TMPDIR:temp}}));
  };
  // Interrupt the real source + asset promotion immediately before or after the
  // durable decision. Only suppress the cleanup which a process death would skip.
  function interrupt(profile,committed=false) {
    fs.writeFileSync(source,before);
    const project=new EngineProject(root,{appData:profile,watch:false});
    const {journal,workspace}=project;
    workspace.replaceTransactionFiles({'art.svg':after});
    const commit=journal.commit.bind(journal);
    journal.commit=stages=>{
      if (committed) commit(stages);
      throw Object.assign(Error('interrupted'),{code:'RECOVERY_REQUIRED'});
    };
    assert.throws(()=>project.saveExplicitly(workspace.revision,new Map([[asset,Buffer.from('image')]])),
      {code:'RECOVERY_REQUIRED',message:'interrupted'});
    project.close();
    assert.equal(fs.readFileSync(source,'utf8'),after);
    assert.ok(fs.existsSync(journal.lock));
    assert.ok(fs.existsSync(path.join(root,asset)));
    return journal;
  }
  return {root,appData,legacy,source,request,interrupt};
}

test('preflight cleans a pending lock before file discovery even without an entry',t=>{
  const {root,appData,request}=fixture(t);
  const journal=new SaveJournal(root,appData);
  journal.exclusive(()=>journal.begin());
  assert.deepEqual(request('project.recover'),{id:1,result:root});
  assert.deepEqual(fs.readdirSync(root),[]);
  assert.equal(fs.existsSync(journal.manifest),false);
});

test('legacy prepared save with a missing lock rolls back before the first workspace read',t=>{
  const {root,source,legacy,request,interrupt}=fixture(t);
  const journal=interrupt(legacy);
  fs.unlinkSync(journal.lock);
  assert.deepEqual(request('project.recover',source),{id:1,result:root});
  assert.equal(fs.readFileSync(source,'utf8'),before);
  assert.deepEqual(fs.readdirSync(root),['art.svg']);
  assert.equal(fs.existsSync(journal.manifest),false);
  assert.equal(request('project.open',source).result.files['art.svg'],before);
});

test('stable journal keeps committed source and assets after restart and cleans staging',t=>{
  const {root,appData,source,request,interrupt}=fixture(t);
  const journal=interrupt(appData,true);
  assert.deepEqual(request('project.recover'),{id:1,result:root});
  assert.equal(fs.readFileSync(source,'utf8'),after);
  assert.equal(fs.readFileSync(path.join(root,asset),'utf8'),'image');
  assert.deepEqual(fs.readdirSync(root).sort(),['art.svg','assets']);
  assert.equal(fs.existsSync(journal.manifest),false);
  assert.equal(request('project.open').result.files['art.svg'],after);
});

test('a direct open also recognizes legacy recovery and preserves concurrent external edits',t=>{
  const {legacy,source,request,interrupt}=fixture(t);
  const journal=interrupt(legacy);
  fs.writeFileSync(source,'<svg/>');
  for (const method of ['project.recover','project.open']) {
    assert.equal(request(method).error.code,'RECOVERY_REQUIRED');
    assert.equal(fs.readFileSync(source,'utf8'),'<svg/>');
    assert.ok(fs.existsSync(journal.manifest));
    assert.ok(fs.existsSync(journal.lock));
  }
});

test('two journals cannot claim the same interrupted save',t=>{
  const {root,legacy,appData,source,request,interrupt}=fixture(t);
  const journal=interrupt(legacy);
  const current=new SaveJournal(root,appData);
  fs.copyFileSync(journal.manifest,current.manifest);
  assert.equal(request('project.recover').error.code,'RECOVERY_REQUIRED');
  assert.equal(fs.readFileSync(source,'utf8'),after);
  assert.ok(fs.existsSync(journal.manifest));
  assert.ok(fs.existsSync(current.manifest));
});

test('recovery does not take over an active legacy writer or an orphaned project lock',t=>{
  const {root,legacy,request}=fixture(t);
  const journal=new SaveJournal(root,legacy);
  journal.exclusive(()=>{
    journal.begin();
    assert.equal(request('project.recover').error.code,'SAVE_BUSY');
    assert.ok(fs.existsSync(journal.manifest));
    journal.abort();
  });
  fs.writeFileSync(journal.lock,'unknown owner');
  assert.equal(request('project.recover').error.code,'SAVE_BUSY');
  assert.equal(fs.readFileSync(journal.lock,'utf8'),'unknown owner');
});
