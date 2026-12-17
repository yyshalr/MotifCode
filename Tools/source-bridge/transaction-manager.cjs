'use strict';

const {createHash, randomUUID} = require('node:crypto');
const {applyRanges} = require('./source-translator.cjs');
const ledger = require('./origin-ledger.cjs');
const {isMutation}=require('./operation-planner.cjs');
const {threeProgram}=require('./runtime/engine/three.cjs');
const {mediaPlacements}=require('./placement-source.cjs');
const {verifyTiming}=require('./placement-edits.cjs');
const {referenceIssue}=require('./reference-graph.cjs');
const {buildChecks,boundaryTimes} = require('./validation-plan.cjs');
const {authorIdConflict,validateSource} = require('./runtime/engine/model.cjs');
const {references} = require('./runtime/engine/discovery.cjs');
const {diff} = require('./runtime/poc/workspace.cjs');

const failure = (code, message) => Object.assign(Error(message), {code});
const aliasState = (aliases={}) => JSON.stringify(Object.keys(aliases).sort().map(key=>[key,aliases[key]]));

// One history entry owns the source ranges, resource bytes and identity changes.
// A WebKit candidate is private until its token is resolved. History moves are
// also candidates, so a failed undo cannot advance either history cursor.
class TransactionManager {
  #undo = [];
  #redo = [];
  #committed = new Set();
  #savedAliases;
  // An anchor contains a file hash. Remember the file of each changed alias
  // so a tab discard can restore only that file's saved identity projection.
  #aliasFiles=new Map();
  #pending = null;
  #reviewedSave;
  #acceptDisk;
  #running = false;
  #ranges = [];
  #assetHashes = new WeakMap();
  // Equal bytes after undo, a repeated entry switch or a reopen do not
  // authorize late callbacks from an earlier publication.
  documentId = randomUUID();
  epoch = 0;
  renew() {
    this.epoch++;
    this.session.frame=null;
  }
  assets = new Map();

  constructor(session, refresh, trace) {
    this.session = session;
    this.#savedAliases = session.aliases;
    this.refresh = refresh;
    this.trace = trace;
  }

  get history() {
    return {canUndo:this.#undo.length>0,canRedo:this.#redo.length>0,count:this.#undo.length};
  }

  get dirtyFiles() {
    const ws=this.session.project.workspace;
    return Object.keys(ws.files).filter(file=>ws.files[file]!==ws.baseline.files[file]);
  }

  get dirty() {
    return this.session.project.workspace.dirty || this.assets.size>0 ||
      aliasState(this.#savedAliases)!==aliasState(this.session.aliases);
  }

  get manifest() {
    return Object.fromEntries([...this.assets].map(([file,bytes])=>[file,bytes.toString('base64')]));
  }

  get revision() {
    const {project,aliases}=this.session;
    const hash=createHash('sha256').update(JSON.stringify([
      project.entry,project.workspace.revision,project.assets.digest,aliasState(aliases)
    ]));
    for (const file of [...this.assets.keys()].sort()) {
      const bytes=this.assets.get(file);
      if (!this.#assetHashes.has(bytes)) this.#assetHashes.set(bytes,createHash('sha256').update(bytes).digest('hex'));
      hash.update(JSON.stringify([file,bytes.length,this.#assetHashes.get(bytes)]));
    }
    return hash.digest('hex');
  }

  get version() {
    return {documentId:this.documentId,epoch:this.epoch,revision:this.revision};
  }

  snapshot() {
    const {project}=this.session;
    return {
      root:project.root,entry:project.entry,entries:project.entries,...this.version,originAliases:this.session.aliases,
      media:mediaPlacements(project.workspace.files,project.entry),three:threeProgram(project.workspace.files),
      files:project.workspace.files,assetFiles:[...new Set([...project.assetFiles,...this.assets.keys()])].sort(),
      resourceStamps:project.assets.stamps,pendingAssets:this.manifest,dirty:this.dirty,
      dirtyFiles:this.dirtyFiles,historyState:this.history
    };
  }

  exportSnapshot() {
    const {project}=this.session;
    if (project.workspace.error) throw failure('SYNTAX_ERROR',project.workspace.error.message);
    project.assertCurrent();
    const resourceData=new Map(this.assets);
    return {...project.version(),root:project.root,id:this.revision,files:project.workspace.files,
      media:mediaPlacements(project.workspace.files,project.entry),resourceData,resourcePaths:[...project.assetFiles,...resourceData.keys()]};
  }

  scan() {
    const sess=this.session, {project}=sess, previous=project.workspace, assets=project.assets;
    project.scan({preserveDraft:this.dirty});
    if (previous!==project.workspace || assets!==project.assets) {
      // History belongs to the old baseline. In particular an old undo must
      // never reinstate text from before an external reload.
      this.#undo.length=this.#redo.length=0;
      this.#committed.clear();
      this.renew();
      this.refresh(sess);
      return true;
    }
    return false;
  }

  requestResource(file) {
    const sess=this.session;
    if (!sess.project.single) throw failure('UNTRACKED','Only a single-file project may extend its dependency list');
    const rollback=this.#checkpoint();
    try {
      if (sess.project.admit([file],{required:true}).length) {
        this.renew();
        this.refresh(sess);
      }
      return this.snapshot();
    } catch (error) {
      rollback();
      throw error;
    }
  }

  apply(edits,label,{assets=[],sources={},manual=false,revert=false,audioAssetPath,requested=[]}={}) {
    const sess=this.session;
    let ws=sess.project.workspace;
    const previous=ws.files, oldTable=sess.trace?.originTable;
    if (this.#ranges.length) throw failure('INVALID_PLAN','单次指令只能生成一个补丁集');
    this.#ranges=manual ? [] : edits.map(edit=>({...edit,before:previous[edit.file]?.slice(edit.start,edit.end),
      after:edit.after ?? edit.replacement ?? edit.text ?? ''}));
    const groups=new Map(), before={}, after={};
    for (const edit of edits) {
      if (!groups.has(edit.file)) groups.set(edit.file,[]);
      groups.get(edit.file).push(edit);
    }
    for (const [file,ranges] of groups) {
      if (typeof previous[file]!=='string') throw failure('UNTRACKED','Unknown file: '+file);
      before[file]=previous[file];
      after[file]=applyRanges(previous[file],ranges,file);
    }
    const additions=Object.keys(sources);
    const claimed=new Set([...Object.keys(previous),...this.assets.keys(),...sess.project.assetFiles]);
    for (const file of [...additions,...assets.map(([file])=>file)]) {
      if (claimed.has(file)) throw failure('CONFLICT','Planned file already exists: '+file);
      claimed.add(file);
    }
    for (const file of additions) {
      validateSource(file,sources[file]);
      after[file]=sources[file];
      this.#ranges.push({file,start:0,end:0,before:'',after:sources[file]});
    }
    const identityMove = oldTable && edits.some(e=>Number.isSafeInteger(e.movedFrom));
    if (!assets.length && !identityMove && Object.keys(after).every(f=>after[f]===before[f]))
      return {applied:false,reason:'内容未变化'};
    const oldKeys=sess.aliases;
    if (manual) {
      try { for (const [file,text] of Object.entries(after)) validateSource(file,text); }
      catch (error) { throw failure('SYNTAX_ERROR',error.message); }
    }
    const links=[];
    if (sess.project.single) {
      if (requested.length) links.push(...sess.project.admit(requested,{required:true}));
      const dependencies=Object.entries(after).flatMap(([file,text])=>references(file,text,sess.project.entry));
      if (dependencies.length) links.push(...sess.project.admit(dependencies.filter(file=>!claimed.has(file))));
      ws=sess.project.workspace;
    }
    ws.replaceTransactionFiles(after,{allowInvalid:true,additions});
    if (ws.error && manual) throw failure('SYNTAX_ERROR',ws.error.message);
    if (ws.error) return {applied:false,rolledBack:true,reason:'候选源码无效，已撤销修改。'+ws.error.message};
    const conflict=!manual && (groups.size || additions.length) && (authorIdConflict(before,after) ||
      referenceIssue(previous,ws.files,sess.project.entry));
    if (conflict) return {applied:false,rolledBack:true,reason:conflict};
    const removedAssets=revert ? this.#removeUnusedAssets(Object.keys(after)) : [];
    for (const [file,bytes] of assets) this.assets.set(file,bytes);
    this.renew();
    const result=this.refresh(sess);
    if (oldTable && !manual && groups.size) {
      const table=this.trace(sess).originTable;
      sess.aliases=ledger.rebase(oldTable,table,previous,groups,oldKeys);
      for (const list of [oldTable,table]) for (const item of list) {
        if (item.anchor && oldKeys[item.anchor]!==sess.aliases[item.anchor])
          this.#aliasFiles.set(item.anchor,item.file);
      }
    }
    if (revert) for (const file of groups.keys()) sess.aliases=this.#discardKeys(sess.aliases,file);
    this.#undo.push({before,after,additions,oldKeys,newKeys:sess.aliases,label,assets,removedAssets,identityMove,audioAssetPath,links});
    this.#redo.length=0;
    const diffs=Object.fromEntries(Object.keys(after).map(file=>[file,diff(ws.baseline.files[file]??'',ws.files[file])]));
    return {...result,applied:true,dirty:this.dirty,patchedFiles:after,diffs,historyState:this.history};
  }

  move(redo) {
    const sess=this.session;
    const entry=(redo ? this.#redo : this.#undo).pop();
    if (!entry) return {applied:false,reason:redo?'Nothing to redo':'Nothing to undo'};
    if (entry.links?.length) sess.project.moveDependencies(entry.links,redo);
    const ws=sess.project.workspace;
    const patchedFiles={...(redo ? entry.after : entry.before)};
    const expected=redo ? entry.before : entry.after;
    const additions=entry.additions?.filter(file=>!Object.hasOwn(ws.baseline.files,file))??[];
    // Undo removes private additions. A saved file belongs to the user
    // and may be used independently, even after its first use is undone.
    for (const file of entry.additions??[]) if (!additions.includes(file)) delete patchedFiles[file];
    if (Object.keys(expected).some(file=>ws.files[file]!==expected[file]))
      throw failure('STALE_MAPPING','历史记录对应的源码已变化');
    ws.replaceTransactionFiles(patchedFiles,{allowInvalid:true,additions:redo?additions:[],release:redo?[]:additions});
    if (ws.error) throw failure('SYNTAX_ERROR',ws.error.message);
    sess.aliases=redo ? entry.newKeys : entry.oldKeys;
    this.renew();
    const restoredAssets={};
    for (const [file,bytes] of [...entry.assets,...entry.removedAssets]) {
      if (this.#committed.has(file)) continue;
      if (redo!==entry.removedAssets.some(([removed])=>removed===file)) {
        this.assets.set(file,bytes);
        restoredAssets[file]=bytes.toString('base64');
      } else this.assets.delete(file);
    }
    (redo ? this.#undo : this.#redo).push(entry);
    return {...this.refresh(sess),applied:true,label:entry.label,historyState:this.history,
      pendingAssetPaths:[...this.assets.keys()],restoredAssets,patchedFiles,audioAssetPath:entry.audioAssetPath};
  }

  #removeUnusedAssets(files) {
    const removed=[];
    for (const entry of this.#undo) {
      if (entry.audioAssetPath || !files.some(file=>Object.hasOwn(entry.after,file))) continue;
      for (const [file,bytes] of entry.assets) {
        if (this.assets.get(file)!==bytes || Object.values(this.session.project.workspace.files).some(text=>text.includes(file))) continue;
        this.assets.delete(file);
        removed.push([file,bytes]);
      }
    }
    return removed;
  }

  #discardKeys(aliases,file) {
    const result={...aliases};
    for (const key of new Set([...Object.keys(aliases),...Object.keys(this.#savedAliases)])) {
      if (this.#aliasFiles.get(key)!==file) continue;
      if (Object.hasOwn(this.#savedAliases,key)) result[key]=this.#savedAliases[key];
      else delete result[key];
    }
    return result;
  }

  discardConflict(file) {
    const {project}=this.session;
    const draft=project.prepareDiscard(file);
    if (!draft) return;
    const before=project.workspace.files[file];
    project.workspace=draft.workspace;
    this.#acceptDisk=draft.accept;
    this.#removeUnusedAssets([file]);
    // Entries referring to the old disk baseline must never restore it.
    this.session.aliases=this.#discardKeys(this.session.aliases,file);
    this.#undo=this.#undo.filter(e=>!Object.hasOwn(e.after,file)).map(e=>({
      ...e,oldKeys:this.#discardKeys(e.oldKeys,file),newKeys:this.#discardKeys(e.newKeys,file)
    }));
    this.#redo=[];
    this.renew();
    const text=draft.workspace.files[file];
    return {...this.refresh(this.session),applied:true,dirty:this.dirty,patchedFiles:{[file]:text},
      diffs:{[file]:diff(before,text)},historyState:this.history,reverted:true,file,text};
  }

  #checkpoint() {
    const sess=this.session, workspace=sess.project.workspace, restore=workspace.checkpoint();
    const restoreDependencies=sess.project.single ? sess.project.captureDependencies() : null;
    const undo=this.#undo.slice(), redo=this.#redo.slice(), assets=new Map(this.assets);
    const {aliases,trace,originTable,frame,compilerGraph}=sess;
    const aliasFiles=new Map(this.#aliasFiles);
    const epoch=this.epoch;
    return (publish=false)=>{
      restoreDependencies?.(publish);
      sess.project.workspace=workspace;
      restore();
      this.epoch=epoch;
      this.#undo=undo;
      this.#redo=redo;
      this.assets=assets;
      this.#aliasFiles=aliasFiles;
      sess.aliases=aliases;
      this.refresh(sess);
      Object.assign(sess,{trace,originTable,frame,compilerGraph});
    };
  }

  async run(method,operation,expectedRevision,expectedEpoch,expectedDocumentId) {
    if (this.#running || (this.#pending && !['transaction.resolve','project.close','project.snapshot'].includes(method)))
      throw failure('SAVE_BUSY','A WebKit validation is in progress');
    const history=method==='history.undo' || method==='history.redo';
    const manual=method==='source.setFile' || method==='source.revertFile';
    const mutation=isMutation(method);
    const pinned=!['project.open','project.recover','project.close','project.scan','transaction.resolve','ping'].includes(method);
    if (pinned && (expectedRevision!=null && expectedRevision!==this.revision ||
        expectedEpoch!=null && expectedEpoch!==this.epoch || expectedDocumentId!=null && expectedDocumentId!==this.documentId))
      throw failure('STALE_MAPPING','操作依赖的工作区修订已经改变');
    if (!mutation && !history && !manual) return {result:await operation()};
    const rollback=this.#checkpoint();
    this.#ranges=[];
    this.#running=true;
    try {
      const frame=this.session.frame;
      const base={files:this.session.project.workspace.files,assetPaths:[...this.assets.keys()],...this.version};
      let command;
      const result=await operation(bound=>{command=bound;});
      if (result.rolledBack) {
        rollback();
        return {result};
      }
      const sess=this.session;
      if (result.applied || result.unchanged) {
        const snapshot=this.snapshot();
        Object.assign(result,{revision:snapshot.revision,snapshot});
      }
      if (result.applied && !result.error) {
        const token=randomUUID();
        const candidate=this.#candidate(token,Object.keys(result.patchedFiles??{}),true,result.impact);
        const timing=method==='timeline.edit'?verifyTiming(this.trace(sess),frame,result.timing):undefined;
        if (timing) {
          timing.revision=candidate.revision;
          // Only the verified candidate knows the new half's source anchor.
          result.timingChanges=timing.changes;
        }
        candidate.validation=buildChecks({method,command,frame,result,base,timing,edits:this.#ranges,authorCues:sess.authorCues});
        // Capture the proposed state, then restore the published one before
        // returning to the event loop. A reader sees only accepted history.
        const publish=this.#checkpoint();
        rollback();
        const timeout=setTimeout(()=>{ if (this.#pending?.token===token) this.#pending=null; },120000);
        timeout.unref();
        this.#pending={token,publish,base,timeout,acceptDisk:this.#acceptDisk};
        return {result,candidate};
      }
      return {result};
    } catch (error) {
      this.#pending=null;
      rollback();
      throw error;
    } finally {
      this.#acceptDisk=null;
      this.#ranges=[];
      this.#running=false;
    }
  }

  resolve({token,accept}) {
    if (!this.#pending || this.#pending.token!==token) throw failure('STALE_MAPPING','Invalid candidate');
    const {publish,base,timeout,acceptDisk}=this.#pending;
    clearTimeout(timeout);
    this.#pending=null;
    if (accept===true) {
      if (base.revision!==this.revision || base.epoch!==this.epoch || base.documentId!==this.documentId)
        throw failure('STALE_MAPPING','待验证的工程内容已变化');
      if (acceptDisk) acceptDisk();
      else this.session.project.assertCurrent();
      publish(true);
    }
    return {accepted:accept===true};
  }

  #candidate(token,files,requiresValidation,previous) {
    const {compilerGraph}=this.session;
    const impact=compilerGraph.impactOfFiles(files);
    const checkpoints=[...new Set([impact,previous].filter(Boolean).flatMap(facts=>[
      ...facts.observations,...facts.intervals.flatMap(boundaryTimes)]))];
    return {token,...this.snapshot(),checkpoints,requiresValidation};
  }

  prepareSave() {
    const {project,aliases}=this.session;
    if (project.conflicts?.length) throw failure('EXTERNAL_CONFLICT','Resolve external changes before saving');
    if (project.externalError) throw project.externalError;
    if (project.workspace.error) throw failure('SYNTAX_ERROR',project.workspace.error.message);
    const token=randomUUID();
    this.#reviewedSave={token,...this.version};
    return {...this.#candidate(token,this.dirtyFiles,this.dirty),originAliases:aliases};
  }

  save(validationToken) {
    const {project}=this.session;
    const reviewed=this.#reviewedSave;
    this.#reviewedSave=null;
    if (project.conflicts?.length) throw failure('EXTERNAL_CONFLICT','Resolve external changes before saving');
    if (project.externalError) throw project.externalError;
    if (!reviewed || validationToken!==reviewed.token || reviewed.revision!==this.revision || reviewed.epoch!==this.epoch)
      throw failure('STALE_MAPPING','Draft or resources changed during WebKit validation');
    project.assertCurrent();
    const changed=this.dirty;
    const ws=project.workspace, files=[...this.dirtyFiles,...this.assets.keys()];
    const result=files.length ? project.saveExplicitly(ws.revision,this.assets,project.version().id) : undefined;
    this.#savedAliases=this.session.aliases;
    if (files.length && project.single) {
      const written=new Set(files);
      for (const entry of [...this.#undo,...this.#redo]) {
        if (entry.links?.length) entry.links=project.savedLinks(entry.links,written);
      }
    }
    for (const file of this.assets.keys()) this.#committed.add(file);
    if (changed) this.renew();
    this.assets.clear();
    const snapshot=this.snapshot();
    return {saved:true,files,revision:snapshot.revision,dirty:this.dirty,result,snapshot};
  }
}
module.exports={TransactionManager};
