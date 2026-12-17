'use strict';
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {createHash}=require('node:crypto');
const {EventEmitter}=require('node:events');
const {Workspace,diff}=require('../poc/workspace.cjs');
const {versionWithResources}=require('../poc/resources.cjs');
const {discover,selectedRoot,stamp,isMotifPath,dependencyPath}=require('./discovery.cjs');
const {SaveJournal}=require('./save-journal.cjs');
const hash=bytes=>createHash('sha256').update(bytes).digest('hex');
const fail=(code,message,details={})=>Object.assign(Error(message),{code,...details});
const equal=(a,b)=>a?.hash===b?.hash && a?.id===b?.id && a?.type===b?.type;
const under=(p,dir)=>p===dir || p.startsWith(dir.endsWith(path.sep)?dir:dir+path.sep);
function defaultEntry({entries,records}) {
  const index=entries.find(file=>/^index\.html?$/i.test(file));
  if (index) return index;
  const rank=file=>{
    if (/\.html?$/i.test(file)) return 3;
    if (/\.svg$/i.test(file)) return 2;
    const text=records.get(file)?.text??'';
    if (!/\bexport\s+(?:async\s+)?(?:function|const|let|var)\s+frameSVG\b/.test(text)) return 0;
    return 4+2*Number(/\bexport\s+(?:const|let|var)\s+duration\b/.test(text))+
      Number(/\bexport\s+(?:const|let|var)\s+(?:cuts|shots|timeline)\b/.test(text));
  };
  return entries.map(file=>({file,rank:rank(file)})).sort((a,b)=>b.rank-a.rank)[0]?.file;
}
function canonicalDestination(dir) {
  const p=path.resolve(dir);
  return fs.existsSync(p) ? fs.realpathSync(p) : path.join(canonicalDestination(path.dirname(p)),path.basename(p));
}

function recoverJournal(root,appData) {
  const home=canonicalDestination(appData);
  if (under(home,root) || under(root,home)) throw fail('UNSAFE_PATH','Project and application data must be separate');
  // A previous release kept its journal in the per-user temporary directory. Finish
  // that transaction with its original SQLite writer lock; never move a live manifest.
  const legacy=path.join(canonicalDestination(os.tmpdir()),'motif-code-swift-appdata');
  const previous=SaveJournal.manifestPath(root,legacy);
  if (home!==legacy && fs.existsSync(previous)) {
    if (under(legacy,root) || under(root,legacy) || fs.realpathSync(previous)!==previous ||
        fs.lstatSync(previous).uid!==process.getuid() || fs.existsSync(SaveJournal.manifestPath(root,home)))
      throw fail('RECOVERY_REQUIRED','Untrusted or conflicting save transactions');
    new SaveJournal(root,legacy).exclusive(()=>{});
  }
  const journal=new SaveJournal(root,home);
  journal.exclusive(()=>{});
  return journal;
}

class EngineProject extends EventEmitter {
  #selection; #disk; #pendingDisk; #analyze; #watcher; #timer; #poll; #stamps; #reviewed=new Map();
  #saving=false;
  #deferAnalysis;
  static recover(selection,{appData}) {
    const {root}=selectedRoot(selection);
    recoverJournal(root,appData);
    return root;
  }
  constructor(selection,{appData,analyze,entry,watch=true,deferAnalysis=false}={}) {
    super();
    this.#selection={...selectedRoot(selection),explicitEntry:entry};
    this.root=this.#selection.root;
    this.selected=this.#selection.selected;
    this.journal=recoverJournal(this.root,appData);
    this.#disk=discover(this.#selection);
    this.journal.assertAvailable();
    this.#stamps=this.#disk.stamps;
    this.entry=entry ?? this.#selection.single ?? defaultEntry(this.#disk);
    if (!this.#disk.entries.includes(this.entry)) throw fail('NO_ENTRY','No admitted project entry');
    const model=require('./model.cjs');
    this.#deferAnalysis=deferAnalysis;
    this.#analyze=files=>this.#deferAnalysis ? {objects:[],properties:[]} :
      (analyze??model.analyze)(files,{entry:this.entry});
    this.workspace=this.#workspace(this.#disk);
    this.conflicts=[];
    this.externalError=null;
    this.closed=false;
    if (watch) {
      try {
        this.#watcher=fs.watch(this.root,{recursive:true,persistent:false},(_event,file)=>{
          if (isMotifPath(file)) return;
          clearTimeout(this.#timer);
          this.#timer=setTimeout(()=>{ if (!this.closed) this.scan(); },60);
          this.#timer.unref();
        });
        this.#watcher.on('error',()=>this.#watcher.close());
      } catch (error) {
        if (!['ERR_FEATURE_UNAVAILABLE_ON_PLATFORM','ENOSPC','EPERM','EACCES'].includes(error.code)) throw error;
      }
      // FSEvents and network volumes can drop notifications. Re-read bytes only on a stat change.
      this.#poll=setInterval(()=>{
        try {
          for (const [name,previous] of this.#stamps) if (stamp(name)!==previous) {this.scan();break;}
        } catch (error) {this.#notifyError(error);}
      },750);
      this.#poll.unref();
      this.scan(); // Close the gap between the baseline read and watch registration.
    }
  }
  #workspace(disk) {
    return Workspace.open(this.root,[...disk.records.keys()],this.#analyze,{records:disk.records,
      allowInvalid:true,revisionScope:()=>this.entry});
  }
  analyze() {
    if (!this.#deferAnalysis) return;
    this.#deferAnalysis=false;
    this.workspace.refresh();
  }
  // Check all input identities again after WebKit validation, including
  // undo, resource-only changes and files outside the current patch.
  assertCurrent() {
    this.journal.assertAvailable();
    if (this.conflicts.length || this.externalError) throw fail('EXTERNAL_CONFLICT','需要先处理外部文件变动');
    for (const [name,previous] of this.#stamps) {
      if (stamp(name)===previous) continue;
      this.scan({preserveDraft:true});
      if (this.externalError) throw this.externalError;
      if (this.conflicts.length) throw fail('EXTERNAL_CONFLICT','验证期间工程文件已变化，已撤销本次修改');
      break;
    }
  }
  get single() {return !!this.#selection.single;}

  // A single entry starts with its static dependencies. Only a concrete
  // WebKit request or a new source reference can extend that set. Adding a
  // file must never double as accepting changes to the old disk baseline.
  admit(files,{required=false}={}) {
    if (!this.single || !files.length) return [];
    const pending=new Set();
    for (const file of files) {
      if (!dependencyPath(file)) {
        if (required) throw fail('UNSAFE_PATH','Invalid dependency path');
        continue;
      }
      if (!this.#disk.files.has(file)) pending.add(file);
      else if (required && this.#disk.files.get(file).type==='blocked') throw fail('UNSAFE_PATH','Unsupported file');
    }
    if (!pending.size) return [];
    this.assertCurrent();
    const additionalAssets=new Set([...(this.#selection.additionalAssets??[]),...pending]);
    const disk=discover({...this.#selection,additionalAssets});
    this.journal.assertAvailable();
    for (const [name,base] of this.#disk.files)
      if (!equal(base,disk.files.get(name))) throw fail('EXTERNAL_CONFLICT','A project file changed during discovery');
    for (const file of pending) {
      if (!['source','asset'].includes(disk.files.get(file)?.type)) {
        if (required) throw fail('UNSAFE_PATH','Missing or blocked dependency: '+file);
        additionalAssets.delete(file);
      }
    }
    const added=[...disk.files].filter(([file])=>!this.#disk.files.has(file));
    if (!added.length) return [];
    this.#switchDependencies(disk,additionalAssets,added.some(([file])=>disk.records.has(file)));
    return added;
  }

  // Remember the precise files introduced by a source edit. Membership can
  // also have grown independently through later live requests. Recompute the
  // closure so undo cannot remove a module still imported by another root.
  moveDependencies(added,redo) {
    if (!added?.length) return;
    if (redo) {
      const absent=added.filter(([file])=>!this.#disk.files.has(file));
      this.admit(absent.map(([file])=>file),{required:true});
      // A later WebKit request can have reopened one of the paths after
      // undo. Its presence alone cannot authorize the older edit.
      for (const [file,record] of added) {
        if (!equal(record,this.#disk.files.get(file))) throw fail('EXTERNAL_CONFLICT','A dependency changed before redo: '+file);
      }
      return;
    }
    this.assertCurrent();
    const additionalAssets=new Set(this.#selection.additionalAssets);
    for (const [file] of added) if (file!==this.entry) additionalAssets.delete(file);
    const disk=discover({...this.#selection,additionalAssets});
    const release=new Set(added.map(([file])=>file));
    for (const [name,base] of this.#disk.files) {
      if (release.has(name) && !disk.files.has(name) && this.workspace.files[name]===this.workspace.baseline.files[name]) continue;
      if (!equal(base,disk.files.get(name))) throw fail('EXTERNAL_CONFLICT','A dependency changed before undo: '+name);
    }
    this.#switchDependencies(disk,additionalAssets,disk.records.size!==this.#disk.records.size);
  }

  #switchDependencies(disk,additionalAssets,sourceChanged) {
    if (sourceChanged) {
      const ws=this.#workspace(disk);
      const additions=Object.keys(this.workspace.files).filter(file=>!this.#disk.records.has(file));
      const draft=Object.fromEntries(Object.entries(this.workspace.files).filter(([file,text])=>
        additions.includes(file) || disk.records.has(file) && text!==ws.files[file]));
      ws.setAutoUpdate(this.workspace.autoUpdate);
      ws.replaceTransactionFiles(draft,{allowInvalid:true,additions});
      this.workspace=ws;
    }
    this.#selection={...this.#selection,additionalAssets};
    this.#disk=disk;
    this.#stamps=disk.stamps;
  }

  // Update fingerprints only for files replaced by our own successful save.
  savedLinks(links,written) {
    return links.map(([file,previous])=>[file,written.has(file) ? this.#disk.files.get(file) : previous]);
  }

  // The transaction publishes this index with the corresponding Workspace.
  // Recheck the private additions before replacing the public projection.
  captureDependencies() {
    const selection=this.#selection,disk=this.#disk,stamps=this.#stamps;
    return (publish=false)=>{
      if (this.#selection===selection) return;
      if (publish) for (const [location,previous] of stamps) {
        if (stamp(location)!==previous) throw fail('EXTERNAL_CONFLICT','A dependency changed during validation');
      }
      this.#selection=selection;
      this.#disk=disk;
      this.#stamps=stamps;
    };
  }
  get assets() {return this.#disk.assets;}
  get assetFiles() {return [...this.#disk.files].filter(([,file])=>file.type==='asset').map(([name])=>name);}
  get tree() {return this.#disk.tree;}
  conflictText(file) {return this.#pendingDisk?.records.get(file)?.text??null;}
  get entries() {return this.#disk.entries;}
  version(source=this.workspace.snapshot()) {
    const version=versionWithResources(source,this.assets);
    return Object.freeze({...version,entry:this.entry,id:hash(JSON.stringify([version.id,this.entry])),
      resourcePaths:this.assetFiles});
  }
  selectEntry(entry) {
    if (!this.entries.includes(entry)) throw fail('NO_ENTRY','Unknown project entry');
    if (entry!==this.entry) {
      this.entry=entry;
      this.workspace.reanalyze();
    }
    return this.entry;
  }
  #notifyError(error) {
    this.externalError=error;
    this.emit('external',{type:'error',code:error.code??'IO',message:error.message,file:error.file});
  }
  #differences(disk) {
    const conflicts=[];
    for (const file of new Set([...this.#disk.files.keys(),...disk.files.keys()])) {
      const base=this.#disk.files.get(file),other=disk.files.get(file);
      if (equal(base,other)) continue;
      const before=this.#disk.records.get(file),after=disk.records.get(file);
      const draft=this.workspace.files[file],isSource=(base??other).type==='source';
      const diskDiff=isSource&&before&&after ? [before.bom===after.bom?'':after.bom?'+ UTF-8 BOM':'- UTF-8 BOM',
        diff(before.text,after.text)].filter(Boolean).join('\n') : '';
      conflicts.push({file,kind:isSource?'source':'asset',baseHash:base?.hash??null,diskHash:other?.hash??null,
        draftHash:isSource&&typeof draft==='string'?hash((before?.bom?'\uFEFF':'')+draft):base?.hash??null,
        diskDiff:diskDiff||(!base?'[added]':!other?'[removed or blocked]':other.type==='blocked'?'[non UTF-8 source]':base.id!==other.id?'[file replaced]':'[asset bytes changed]'),
        draftDiff:isSource&&before?diff(before.text,draft):'',choices:isSource&&after&&before?['disk','draft','merge']:['disk']});
    }
    return conflicts;
  }
  #adopt(disk,choices,changes) {
    const auto=this.workspace.autoUpdate;
    const changedSource=changes.some(c=>c.kind==='source' || disk.records.has(c.file));
    if (!disk.entries.includes(this.entry)) {
      this.entry=defaultEntry(disk);
    }
    if (changedSource) {
      const ws=this.#workspace(disk);
      if (this.workspace.dirty) this.workspace.rebase(ws,choices);
      else {this.workspace=ws;this.workspace.setAutoUpdate(auto);}
    }
    this.#disk=disk;
    this.conflicts=[];this.#reviewed.clear();this.#pendingDisk=undefined;
    this.externalError=this.entry?null:fail('NO_ENTRY','Project entry removed');
    this.emit('external',{type:'reload',conflicts:[]});
  }
  scan({preserveDraft=false}={}) {
    if (this.closed) return [];
    let disk;
    try {this.journal.assertAvailable();disk=discover(this.#selection);this.journal.assertAvailable();}
    catch (error) {if (error.code!=='SAVE_BUSY') this.#notifyError(error);return this.conflicts;}
    const changes=this.#differences(disk);
    this.#stamps=disk.stamps;
    if (!changes.length && JSON.stringify(disk.tree)===JSON.stringify(this.tree)) {
      const stale=this.conflicts.length || this.externalError;
      this.conflicts=[];this.externalError=this.entry?null:fail('NO_ENTRY','Project entry removed');this.#reviewed.clear();this.#pendingDisk=undefined;
      if (stale) this.emit('external',{type:'reload',conflicts:[]});
      return [];
    }
    this.externalError=null;
    if (!changes.length) {
      this.#disk=disk;this.conflicts=[];this.#reviewed.clear();this.#pendingDisk=undefined;
      this.emit('external',{type:'reload',conflicts:[]});
    } else if (!preserveDraft && !this.workspace.dirty) this.#adopt(disk,new Map(),changes);
    else {
      const previous=JSON.stringify(this.conflicts);
      this.#pendingDisk=disk;
      this.conflicts=this.#reviewChanges(disk,changes);
      if (JSON.stringify(changes)!==previous) this.emit('external',{type:'conflict',conflicts:changes});
    }
    return this.conflicts;
  }
  #reviewChanges(disk,changes=this.#differences(disk)) {
    const pending=new Set(changes.map(c=>c.file));
    for (const file of this.#reviewed.keys()) if (!pending.has(file)) this.#reviewed.delete(file);
    for (const c of changes) {
      const review=this.#reviewed.get(c.file);
      if (review && equal(review.identity,disk.files.get(c.file)) && review.draftHash===c.draftHash) c.reviewed=review.choice;
      else this.#reviewed.delete(c.file);
    }
    return changes;
  }
  // Preview a one-file discard on the newly observed baseline. Keep the
  // published workspace and all other unsaved sources until validation.
  prepareDiscard(file) {
    const conflicts=this.scan({preserveDraft:true});
    if (this.externalError) throw this.externalError;
    if (!conflicts.length) return null;
    const change=conflicts.find(c=>c.file===file);
    const disk=this.#pendingDisk;
    if (conflicts.length!==1 || change?.kind!=='source' || !disk?.records.has(file) || !this.#disk.records.has(file))
      throw fail('EXTERNAL_CONFLICT','需要先处理其他外部变更，未放弃任何草稿');
    const workspace=this.#workspace(disk);
    const keep=Object.fromEntries(Object.entries(this.workspace.files).filter(([name,text])=>
      name!==file && text!==this.workspace.baseline.files[name]));
    workspace.replaceTransactionFiles(keep);
    workspace.setAutoUpdate(this.workspace.autoUpdate);
    if (workspace.error) throw workspace.error;
    const accept=()=>{
      this.journal.assertAvailable();
      const fresh=discover(this.#selection);
      this.journal.assertAvailable();
      const changes=this.#differences(fresh);
      if (changes.length!==1 || changes[0].file!==file || !equal(fresh.files.get(file),disk.files.get(file)))
        throw fail('EXTERNAL_CONFLICT','验证期间磁盘再次变化，请重新检查');
      this.#disk=fresh;
      this.#stamps=fresh.stamps;
      this.conflicts=[];
      this.#reviewed.clear();
      this.#pendingDisk=undefined;
    };
    return {workspace,accept};
  }
  resolve({file,diskHash,choice,text}) {
    this.journal.assertAvailable();
    const recorded=this.conflicts.find(c=>c.file===file);
    const disk=discover(this.#selection),changes=this.#differences(disk);
    const current=changes.find(c=>c.file===file);
    if (!current || !recorded || recorded.diskHash!==diskHash || current.diskHash!==diskHash ||
        !equal(this.#pendingDisk?.files.get(file),disk.files.get(file)))
      throw fail('STALE_CONFLICT','Disk changed after conflict review',{conflicts:changes});
    if (!current.choices.includes(choice) || (choice==='merge' && (typeof text!=='string' || text.includes('\0') || !text.isWellFormed())))
      throw fail('INVALID_VALUE','Invalid conflict resolution');
    this.#reviewed.set(file,{choice,text,identity:disk.files.get(file),draftHash:current.draftHash});
    this.#pendingDisk=disk;
    this.conflicts=this.#reviewChanges(disk,changes);
    const remaining=this.conflicts.filter(c=>!c.reviewed);
    if (!remaining.length) this.#adopt(disk,this.#reviewed,changes);
    return remaining;
  }
  saveExplicitly(revision,assets=new Map(),validatedVersion) {
    if (this.#saving) throw fail('SAVE_BUSY','Save already running');
    this.#saving=true;
    try {
      this.scan({preserveDraft:assets.size>0});
      if (this.externalError) throw this.externalError;
      if (this.conflicts.length) throw fail('CONFLICT','Resolve external changes before saving',{conflicts:this.conflicts});
      const ws=this.workspace;
      if (ws.revision!==revision) throw fail('STALE_MAPPING','Draft changed before save');
      for (const [file,record] of this.#disk.records) {
        if (ws.files[file]!==record.text) require('./model.cjs').validateSource(file,ws.files[file]);
      }
      ws.refresh();
      if (ws.error) throw ws.error;
      const snapshot=this.version();
      if (validatedVersion!==undefined && validatedVersion!==snapshot.id)
        throw fail('STALE_MAPPING','Project changed after validation');
      // A removed import is still an input to the undo record. Keep the
      // previously verified file available until the document is reopened.
      const retained=new Set(this.#selection.additionalAssets);
      for (const name of Object.keys(ws.files)) if (!this.#disk.records.has(name)) retained.add(name);
      if (this.single) for (const [file,record] of this.#disk.files) {
        if (record.type==='source' || record.type==='asset') retained.add(file);
      }
      let savedDisk;
      const dependencies=(current,added)=>{
        const additionalAssets=new Set([...retained,...(added?.keys()??[])]);
        const disk=discover({...this.#selection,additionalAssets}),issues=this.#differences(disk).filter(change=>{
          const asset=added?.get(change.file), liveAsset=asset && disk.files.get(change.file);
          if (liveAsset?.type==='asset' && liveAsset.id===asset.stat.dev+':'+asset.stat.ino) return false;
          const expected=current?.get(change.file),live=disk.records.get(change.file);
          return !expected || !live || live.hash!==expected.hash || live.stat.ino!==expected.stat.ino || live.stat.dev!==expected.stat.dev;
        });
        if (issues.length) throw fail('CONFLICT','Project dependencies changed during save',{conflicts:issues});
        savedDisk=disk;
      };
      ws.save(this.journal,dependencies,assets);
      this.#selection.additionalAssets=new Set([...retained,...assets.keys()]);
      this.#disk=savedDisk;
      this.#stamps=savedDisk.stamps;
      return snapshot;
    } finally {this.#saving=false;}
  }
  close() {
    this.closed=true;
    clearTimeout(this.#timer);
    clearInterval(this.#poll);
    this.#watcher?.close();
  }
}
module.exports={EngineProject};
