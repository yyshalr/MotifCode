'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {EngineProject}=require('../runtime/engine/project.cjs');

test('native SVG and explicitly selected JavaScript can be analyzed without a frameSVG contract',t=>{
  const temp=fs.mkdtempSync(path.join(os.tmpdir(),'motif-open-'));
  t.after(()=>fs.rmSync(temp,{recursive:true,force:true}));
  const root=path.join(temp,'project'), appData=path.join(temp,'journal');
  fs.mkdirSync(root);
  fs.writeFileSync(path.join(root,'art.svg'),'<svg xmlns="http://www.w3.org/2000/svg"><rect id="object"/></svg>');
  fs.writeFileSync(path.join(root,'main.mjs'),'document.body.textContent = "native";');
  for(const [selection,entry] of [[path.join(root,'art.svg'),'art.svg'],[path.join(root,'main.mjs'),'main.mjs'],[root,'main.mjs']]){
    const project=new EngineProject(selection,{entry,appData,watch:false});
    assert.equal(project.entry,entry);
    assert.ok(project.workspace.files[entry]);
    project.close();
  }
});

test('directory entry discovery requires no analysis or named export and keeps large dependencies readable',t=>{
  const temp=fs.mkdtempSync(path.join(os.tmpdir(),'motif-open-'));
  t.after(()=>fs.rmSync(temp,{recursive:true,force:true}));
  const root=path.join(temp,'project');
  fs.mkdirSync(root);
  fs.writeFileSync(path.join(root,'scene.mjs'),'document.body.append("native");');
  fs.writeFileSync(path.join(root,'vendor.js'),' '.repeat(8*1024*1024+1));
  const project=new EngineProject(root,{appData:path.join(temp,'journal'),watch:false,deferAnalysis:true});
  assert.equal(project.entry,'scene.mjs');
  assert.ok(project.assets.stamps['vendor.js']);
  assert.ok(!project.workspace.files['vendor.js']);
  project.close();
});

for (const [basis,request] of [
  ['theme.json',"fetch('./theme.json')"],
  ['theme.json',"window.fetch(new URL('./theme.json',document.baseURI))"],
  ['lib/theme.json',"fetch(new URL('./theme.json',import.meta.url))"]
]) test('single document resolves a nested module request on its actual URL base: '+request,t=>{
  const temp=fs.mkdtempSync(path.join(os.tmpdir(),'motif-relative-'));
  t.after(()=>fs.rmSync(temp,{recursive:true,force:true}));
  const root=path.join(temp,'page'), entry=path.join(root,'index.html');
  fs.mkdirSync(path.join(root,'lib'),{recursive:true});
  fs.writeFileSync(entry,'<script type="module" src="./lib/main.mjs"></script>');
  fs.writeFileSync(path.join(root,'lib/main.mjs'),"import './child.mjs'");
  fs.writeFileSync(path.join(root,'lib/child.mjs'),'export const p='+request);
  fs.writeFileSync(path.join(root,'lib/theme.json'),'{"color":"purple"}');
  fs.writeFileSync(path.join(root,'theme.json'),'{"color":"pink"}');
  const project=new EngineProject(entry,{appData:path.join(temp,'journal'),watch:false,deferAnalysis:true});
  t.after(()=>project.close());
  assert.deepEqual(project.assetFiles,[basis]);
  fs.writeFileSync(path.join(root,basis==='theme.json'?'lib/theme.json':'theme.json'),'{}');
  assert.deepEqual(project.scan({preserveDraft:true}),[]);
  assert.equal(project.externalError,null);
});
