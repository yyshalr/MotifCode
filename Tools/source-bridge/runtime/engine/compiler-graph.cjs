'use strict';

const {references}=require('./discovery.cjs');

function link(index,key,value) {
  if (!index.has(key)) index.set(key,new Set());
  index.get(key).add(value);
}

// Dependency reachability describes work to refresh, never permission to
// write. A known interval is a lower bound on the time points to check.
class CompilerGraph {
  constructor() { this.rebuild(); }
  rebuild({files={},model,sourceGraph=model?.sourceGraph,instances=[],entry,revision}={}) {
    this.entry=entry;
    this.revision=revision;
    this.fileInstances=new Map();
    this.importers=new Map();
    this.definitions=new Map();
    this.instances=new Map();
    for (const [file,source] of files instanceof Map?files:Object.entries(files)) {
      const text=typeof source==='string'?source:source?.text;
      if (typeof text==='string') for (const imported of references(file,text,entry))
        link(this.importers,imported,file);
    }
    this.globalFiles=new Set([entry,...(sourceGraph?.symbols??[])
      .filter(s=>s.semanticRoles?.includes('render-infra')).map(s=>s.file)]);
    for (const object of model?.objects??[]) {
      const def=object.definition, call=object.callsite;
      if (!call?.file && !def?.file) continue;
      this.observe({id:JSON.stringify([object.id,call?.file,call?.start,def?.file,def?.start]),
        file:call?.file,definitions:def?[def]:[],calls:call?[call]:[]});
    }
    for (const instance of instances) this.observe(instance);
    return this;
  }

  observe({id,file,calls=[],definitions=[],assets=[],intervals=[],time}) {
    if (!id) return;
    if (!this.instances.has(id)) this.instances.set(id,{intervals:new Map(),observations:new Set()});
    const facts=this.instances.get(id);
    if (file) link(this.fileInstances,file,id);
    for (const item of definitions) {
      if (!item.file) continue;
      const symbol=item.symbol??item.label??item.file+':'+item.start;
      link(this.definitions,symbol,item.file);
      link(this.fileInstances,item.file,id);
    }
    for (const call of calls) if (call.file) link(this.fileInstances,call.file,id);
    for (const asset of assets) link(this.fileInstances,asset,id);
    for (const {start,end} of intervals) if (start>=0 && end>start && Number.isFinite(end))
      facts.intervals.set(JSON.stringify([start,end]),{start,end});
    // Keep bounded observations separate from inferred source intervals.
    if (Number.isFinite(time) && time>=0) {
      facts.observations.add(time);
      if (facts.observations.size>8) facts.observations.delete(facts.observations.values().next().value);
    }
  }

  impactOfFiles(changes) {
    const changed=new Set(), dirty=new Set(), affectedDefinitions=new Set();
    let fullInvalidation=false;
    for (const change of changes) {
      const file=typeof change==='string'?change:change?.file??change?.definitionId;
      if (!file || typeof file!=='string') throw Object.assign(Error('Missing dependency'),{code:'INVALID_ARGUMENT'});
      changed.add(file);
      const pending=[...(this.definitions.get(file)??[file])], visited=new Set();
      let known=false;
      while (pending.length) {
        const path=pending.pop();
        if (visited.has(path)) continue;
        visited.add(path);
        if (this.globalFiles.has(path)) fullInvalidation=true;
        for (const id of this.fileInstances.get(path)??[]) { dirty.add(id); known=true; }
        for (const importer of this.importers.get(path)??[]) {
          // An import of a local consumer by the entry doesn't make other
          // siblings its consumers. Unresolved imports invalidate broadly.
          if (importer!==this.entry) pending.push(importer);
        }
      }
      for (const [name,files] of this.definitions) if ([...files].some(f=>visited.has(f))) affectedDefinitions.add(name);
      if (!known) fullInvalidation=true;
    }
    const ids=[...this.instances.keys()];
    const affectedInstances=ids.filter(id=>fullInvalidation||dirty.has(id));
    const windows=new Map(), samples=new Set();
    for (const id of affectedInstances) {
      const facts=this.instances.get(id);
      for (const [key,interval] of facts.intervals) windows.set(key,interval);
      for (const t of facts.observations) samples.add(t);
    }
    return {changedFiles:[...changed],affectedDefinitions:[...affectedDefinitions],affectedInstances,
      unaffectedInstances:ids.filter(id=>!fullInvalidation&&!dirty.has(id)),
      intervals:[...windows.values()],observations:[...samples],fullInvalidation,
      reason:fullInvalidation?'unresolved-scope':changed.size?'dependencies':'no-changes'};
  }
}

module.exports={CompilerGraph};
