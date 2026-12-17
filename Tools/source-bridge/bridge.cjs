#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const readline = require('node:readline');
const { randomUUID } = require('node:crypto');

const ENGINE_ROOT = path.join(__dirname, 'runtime');
const { EngineProject } = require(path.join(ENGINE_ROOT, 'engine/project.cjs'));
const frameEvidence = require('./frame-evidence.cjs');
const planner = require('./operation-planner.cjs');
const { projectionTiming } = require('./placement-source.cjs');
const { CompilerGraph } = require(path.join(ENGINE_ROOT, 'engine/compiler-graph.cjs'));
const { exportHtmlReview } = require(path.join(ENGINE_ROOT, 'engine/export-html.cjs'));
const { diff } = require(path.join(ENGINE_ROOT, 'poc/workspace.cjs'));
const { instrumentSnapshotFiles } = require(path.join(ENGINE_ROOT, 'poc/origin-tracer.cjs'));
const { traceConversions } = require('./source-translator.cjs');
const { TransactionManager } = require('./transaction-manager.cjs');
const ledger = require('./origin-ledger.cjs');
let session = null;

function serializeGraphSummary(graph) {
  if (!graph) return null;
  const mapToObj = (m) => {
    if (!m) return {};
    if (m instanceof Map) {
      const out = Object.create(null);
      for (const [k, v] of m.entries()) {
        if (v !== undefined && v !== null) out[k] = v instanceof Set ? [...v] : v instanceof Map ? mapToObj(v) : v;
      }
      return out;
    }
    return m;
  };
  return {
    modeDefinitions: mapToObj(graph.modeDefinitions),
    modeCandidates: mapToObj(graph.modeCandidates),
    patternDefinitions: mapToObj(graph.patternDefinitions),
    patternCandidates: mapToObj(graph.patternCandidates),
    textLiterals: mapToObj(graph.textLiterals),
    textCandidates: mapToObj(graph.textCandidates),
    actorCandidates: mapToObj(graph.actorCandidates),
    dynamicGenerators: mapToObj(graph.dynamicGenerators),
    sharedCallsites: mapToObj(graph.sharedCallsites),
    callsiteUses: mapToObj(graph.callsiteUses),
    objectSemantics: mapToObj(graph.objectSemantics),
    modeObjects: mapToObj(graph.modeObjects)
  };
}

function serializeModelSummary(model) {
  if (!model) return null;
  const literals=model.properties?.length ? planner.literalIndex(session) : null;
  return {
    objects: (model.objects || []).map(o => ({
      id: o.id,
      label: o.label || o.id,
      kind: o.kind || 'object',
      selector: o.selector || null,
      file: o.file || null,
      start: o.start ?? null,
      end: o.end ?? null,
      callsite: o.callsite || null,
      definition: o.definition || null
    })),
    properties: (model.properties || []).map(p => ({
      id: p.id,
      objectId: p.objectId || null,
      name: p.name,
      kind: p.kind,
      value: p.value,
      raw: p.raw,
      unit: p.unit || '',
      min: p.min ?? null,
      max: p.max ?? null,
      step: p.step ?? null,
      file: p.file,
      start: p.start,
      end: p.end,
      confirmShared: literals.get(p).shared,
      editable: p.editable !== false
    })),
    variables: model.variables || [],
    keyframes: model.keyframes || [],
    diagnostics: model.diagnostics || []
  };
}

function traceDraft(sess) {
  if (!sess.trace) {
    const attribute = 'data-source-' + randomUUID();
    const traced = instrumentSnapshotFiles(sess.project.workspace.files, attribute, sess.project.entry, sess.duration, sess.sceneTable);
    frameEvidence.traceDocument(traced, sess.project.entry, attribute);
    traceConversions(traced,attribute);
    frameEvidence.traceEffects(traced,sess.project.workspace.files);
    ledger.anchors(traced.originTable,sess.project.workspace.files,sess.aliases);
    const timing = projectionTiming(sess.project.workspace.files, sess.project.entry, traced.originTable);
    sess.trace = { ...traced, attribute, projectionTiming:timing };
    sess.originTable = traced.originTable;
  }
  return sess.trace;
}

function syncDerivedState(sess) {
  const ws = sess.project.workspace;
  const files = ws.files;
  const model = ws.model || null;
  const graph = model?.sourceGraph || null;
  const error = ws.error ? { code: ws.error.code || 'SYNTAX_ERROR', message: ws.error.message, file: ws.error.file || null } : null;

  sess.trace = null;
  sess.originTable = [];
  const {files:instrumentedFiles, originTable} = sess.includeTrace
    ? traceDraft(sess) : {files:{},originTable:[]};

  const prevFiles = sess.lastFiles;
  let impact = null;
  const changed = prevFiles ? [...new Set([...Object.keys(files), ...Object.keys(prevFiles)])]
    .filter(f => files[f] !== prevFiles[f]) : [];
  if (changed.length) impact = sess.compilerGraph.impactOfFiles(changed);
  const entry = sess.project.entry;
  if (!prevFiles || changed.length || sess.compilerGraph.entry !== entry) {
    sess.compilerGraph=new CompilerGraph().rebuild({ entry, files, model, sourceGraph: graph, revision:sess.transactions.revision });
  }
  sess.lastFiles = { ...files };
  return { model, graph, error, instrumentedFiles, originTable, impact };
}

function currentDraft(sess) {
  const {model,graph,error,instrumentedFiles,originTable,impact}=syncDerivedState(sess);
  return {
    ...sess.transactions.version,dirty:sess.transactions.dirty,dirtyFiles:sess.transactions.dirtyFiles,
    sourceGraph:serializeGraphSummary(graph),model:serializeModelSummary(model),error,
    instrumentedFiles,originTable,impact
  };
}

function currentAnalysis(sess) {
  const {model,error}=sess.project.workspace;
  return {model:serializeModelSummary(model),sourceGraph:serializeGraphSummary(model?.sourceGraph),
    error:error ? {code:error.code??'SYNTAX_ERROR',message:error.message,file:error.file??null} : null};
}

function scanProject(sess) {
  sess.transactions.scan();
  return {conflicts:sess.project.conflicts || [],dirty:sess.transactions.dirty,dirtyFiles:sess.transactions.dirtyFiles,
    snapshot:sess.transactions.snapshot(),...currentAnalysis(sess)};
}

function editSource(file,text,label,revert=false,requested=[]) {
  const ws=session.project.workspace;
  if (!Object.hasOwn(ws.files,file)) throw Object.assign(Error('Unknown file: '+file),{code:'UNTRACKED'});
  if (ws.files[file]===text) {
    const current=currentDraft(session);
    return {...current,unchanged:true,historyState:session.transactions.history,
      instrumentedFile:current.instrumentedFiles[file]??text};
  }
  const result=session.transactions.apply([{file,start:0,end:ws.files[file].length,before:ws.files[file],after:text}],label,{manual:true,revert,requested});
  return {...result,instrumentedFile:result.instrumentedFiles[file]??text};
}

const handlers = {
  async ping() {
    return { ok: true, engineRoot: ENGINE_ROOT, nodeVersion: process.version };
  },

  async 'project.recover'(params) {
    return EngineProject.recover(params.path, {appData:params.appData});
  },

  async 'project.open'(params) {
    const projectPath = params?.path;
    if (!projectPath) throw new Error('Missing params.path');
    if (session?.project) {
      try { session.project.close(); } catch {}
    }
    const appData = params.appData || path.join(os.tmpdir(), 'motif-code-swift-appdata');
    fs.mkdirSync(appData, { recursive: true });
    const project = new EngineProject(projectPath, { appData, entry: params.entry || undefined, watch: false, deferAnalysis:params.deferAnalysis===true });
    const compilerGraph = new CompilerGraph();
    session = {
      project,
      compilerGraph,
      authorCues: [],
      aliases: params.originAliases ?? {},
      requiresFrame: params.deferAnalysis === true,
      requireEffectTrace: params.deferAnalysis === true,
      includeTrace: params.includeTrace === true,
      originTable: [],
      lastFiles: null
    };
    session.transactions=new TransactionManager(session,currentDraft,traceDraft);
    const state = syncDerivedState(session);
    return {
      ...session.transactions.snapshot(),
      instrumentedFiles: state.instrumentedFiles,
      originTable: state.originTable,
      tree: project.tree,
      single: project.single,
      sourceGraph: serializeGraphSummary(state.graph),
      model: serializeModelSummary(state.model),
      error: state.error
    };
  },

  async 'project.analyze'() {
    session.project.analyze();
    session.lastFiles=null;
    return {entry:session.project.entry,...currentDraft(session)};
  },

  async 'project.selectEntry'(params) {
    if (!session) throw new Error('No project open');
    const entry = session.project.selectEntry(params.entry);
    session.transactions.renew();
    const state = syncDerivedState(session);
    return {
      entry,
      revision: session.transactions.revision,
      snapshot:session.transactions.snapshot(),
      instrumentedFiles: state.instrumentedFiles,
      originTable: state.originTable,
      sourceGraph: serializeGraphSummary(state.graph),
      model: serializeModelSummary(state.model),
      error: state.error
    };
  },

  async 'project.setAuthorCues'({cues}) {
    if (!session) throw new Error('No project open');
    if (!Array.isArray(cues) || cues.some(c=>!c || typeof c.id!=='string' || !Number.isFinite(c.start) ||
        !Number.isFinite(c.end) || !(0<=c.start && c.start<c.end)))
      throw Object.assign(Error('Invalid author interval'),{code:'INVALID_ARGUMENT'});
    if (JSON.stringify(session.authorCues)!==JSON.stringify(cues)) session.frame=null;
    session.authorCues=cues;
    return {ok:true};
  },

  async 'project.requestResource'({file}) {
    const snapshot=session.transactions.requestResource(file);
    return {snapshot,conflicts:[],dirty:snapshot.dirty,dirtyFiles:snapshot.dirtyFiles,...currentAnalysis(session)};
  },

  async 'source.setFile'({file,text,expectedRevision,expectedText,requested}) {
    if ((expectedRevision==null || expectedText==null) ||
        (expectedRevision!=null && expectedRevision!==session.transactions.revision) ||
        (expectedText!=null && expectedText!==session.project.workspace.files[file]))
      throw Object.assign(Error('源码已变化，请核对编辑内容后重试'),{code:'STALE_MAPPING'});
    if (requested!=null && !Array.isArray(requested)) throw Object.assign(Error('Expected requested paths'),{code:'UNSAFE_PATH'});
    return editSource(file,text,'Edit '+file,false,requested);
  },

  async 'operation.inspect'({method,params}) {
    return planner.inspect(session,method,params??{}).option;
  },

  // Pointer motion only needs a disposable copy of the edited files. Never
  // open a transaction, replace the accepted frame or advance the ledger.
  async 'timeline.preview'(params) {
    const {plan,option}=planner.inspect(session,'timeline.edit',params);
    if (!plan.ok) return {reason:plan.reason};
    const {applyRanges}=require('./source-translator.cjs');
    const files=Object.create(null);
    for (const file of new Set(plan.edits.map(e=>e.file)))
      files[file]=applyRanges(session.project.workspace.files[file],plan.edits.filter(e=>e.file===file),file);
    return {version:option.version,files};
  },

  async 'source.revertFile'({file}) {
    const discarded=session.transactions.discardConflict(file);
    if (discarded) return {...discarded,instrumentedFile:discarded.instrumentedFiles[file]??discarded.text};
    const files=session.project.workspace.baseline.files;
    if (!Object.hasOwn(files,file)) throw Object.assign(Error('Unknown baseline file: '+file),{code:'UNTRACKED'});
    return {...editSource(file,files[file],'Revert '+file,true),reverted:true,file,text:files[file]};
  },

  async 'history.undo'() {
    return session.transactions.move(false);
  },

  async 'history.redo'() {
    return session.transactions.move(true);
  },

  async 'project.diff'() {
    if (!session) throw new Error('No project open');
    const ws = session.project.workspace;
    const dirty = session.transactions.dirtyFiles;
    return {
      dirty: session.transactions.dirty,
      files: dirty.map(file => ({
        file,
        diff: diff(ws.baseline.files[file] ?? '', ws.files[file] ?? '')
      })).concat([...session.transactions.assets].map(([file,data])=>({file,diff:`+ ${data.length} bytes`})))
    };
  },

  async 'project.scan'() {
    if (!session) throw new Error('No project open');
    return scanProject(session);
  },

  async 'project.close'() {
    session?.project.close();
    session = null;
    return { closed: true };
  },

  async 'project.bindFrame'(params) {
    return frameEvidence.bindFrame(session,params);
  },

  async 'project.traceDraft'({duration,sceneTable,attribute}={}) {
    if (!session) throw new Error('No project open');
    if (sceneTable!=null) {
      if (!session.trace?.sceneProbe || attribute!==session.trace.attribute || typeof sceneTable!=='string' || sceneTable.length>2000000)
        throw Object.assign(Error('场景来源已变化'),{code:'STALE_MAPPING'});
      session.sceneTable=sceneTable;
      session.trace=null;
      session.frame=null;
    }
    if (Number.isFinite(duration) && duration>0 && duration!==session.duration) {
      session.duration=duration;
      session.trace=null;
    }
    return {
      root:session.project.root, entry:session.project.entry,
      ...traceDraft(session), ...session.transactions.version,resourceStamps:session.project.assets.stamps,
      placements:session.trace.placements.map(p=>({...p,id:session.originTable[p.originIndex].stableKey})),
      pendingAssets:session.transactions.manifest
    };
  },

  async 'transaction.resolve'(params) {
    return session.transactions.resolve(params);
  },

  async 'project.snapshot'({expectedRevision}) {
    if (expectedRevision!=null && expectedRevision!==session.transactions.revision)
      throw Object.assign(Error('工作区修订已变化'),{code:'STALE_MAPPING'});
    session.project.assertCurrent();
    return session.transactions.snapshot();
  },

  async 'project.prepareSave'() {
    session.transactions.scan();
    return session.transactions.prepareSave();
  },

  async 'project.save'(params) {
    try {
      session.transactions.scan();
      const saved=session.transactions.save(params.validationToken);
      return {...saved,...currentAnalysis(session)};
    } catch (error) {
      const code = ['CONFLICT', 'EXTERNAL_CONFLICT'].includes(error.code) ? 'EXTERNAL_CONFLICT'
        : ['SYNTAX', 'SYNTAX_ERROR'].includes(error.code) ? 'SYNTAX_ERROR'
        : ['STALE_MAPPING','RECOVERY_REQUIRED','SAVE_BUSY'].includes(error.code) ? error.code : 'SAVE_FAILED';
      throw Object.assign(new Error(error.message), { code });
    }
  },

  async 'export.htmlReview'(params) {
    if (!session) throw new Error('No project open');
    if (params.expectedRevision!=null && params.expectedRevision!==session.transactions.revision)
      throw Object.assign(Error('导出的工作区修订已变化'),{code:'STALE_MAPPING'});
    return await exportHtmlReview({
      snapshot: {...session.transactions.exportSnapshot(),mixedAudio:params.mixedAudio,requestedData:params.requestedData,requestedModules:params.requestedModules},
      meta:{duration:params.duration,fps:params.fps,shots:session.authorCues},
      config: {
        outputPath: params.outputPath, packageMode: params.mode || 'single-file',
        title: params.title || 'Motif Code Review', inTime: params.inTime, outTime: params.outTime,
        includeAudio:params.includeAudio,audioPath:params.audioPath,audioOffsetSeconds:params.audioOffsetSeconds,
        overwrite: params.overwrite || false
      },
      resolved: { fpsNum: params.fps || 24, fpsDen: 1, rangeFrameCount: params.rangeFrameCount }
    });
  }
};

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
let disconnected = false;
process.stdout.on('error', error => {
  if (error.code !== 'EPIPE') throw error;
  // The native client can close while a final inspection is being serialized.
  // Discard any queued commands for that document once there is no receiver.
  disconnected = true;
  rl.close();
  process.stdin.destroy();
});
async function dispatch(line) {
  const trimmed = line.trim();
  if (!trimmed) return;
  let req;
  try {
    req = JSON.parse(trimmed);
  } catch (err) {
    process.stdout.write(JSON.stringify({ id: null, error: { code: 'PARSE_ERROR', message: err.message } }) + '\n');
    return;
  }
  const { id, method, params } = req;
  const fn = Object.hasOwn(handlers,method) && handlers[method];
  if (!fn && !planner.operations.has(method)) {
    process.stdout.write(JSON.stringify({ id, error: { code: 'METHOD_NOT_FOUND', message: `Unknown method: ${method}` } }) + '\n');
    return;
  }
  try {
    const operation = capture => {
      if (fn) return fn(params??{});
      if (!session) throw Error('No project open');
      if (!planner.isMutation(method)) return planner.prepare(session,method,planner.command(session,method,params??{})).read;
      const {input,plan,option:decision}=planner.inspect(session,method,{...params,planDigest:req.planDigest??params?.planDigest});
      capture?.(input);
      const choosing=plan.scopeInfo?.requiresChoice || ['global','generator'].includes(params?.scope);
      if (plan.ok && choosing && session.requiresFrame && !(req.planDigest??params?.planDigest))
        throw Object.assign(Error('请重新确认共享修改范围'),{code:'SHARED_SCOPE_REQUIRED'});
      const {scopeInfo,reason,needsScopeConfirmation,previewOnly,layerId}=plan;
      if (!plan.ok) return {applied:false,decision,reason,needsScopeConfirmation,scopeInfo,previewOnly:!!previewOnly,...plan.failure};
      if (!plan.edits?.length && !plan.assets?.length && !Object.keys(plan.sources??{}).length) return {applied:false,decision,reason:'内容未变化',scopeInfo};
      const result=session.transactions.apply(plan.edits??[],plan.label??method,{
        assets:plan.assets,sources:plan.sources,audioAssetPath:plan.audioAssetPath
      });
      if (result.applied) Object.assign(result,{decision,layerId,scopeInfo},plan.response);
      return result;
    };
    const reply=session ? await session.transactions.run(method,operation,req.expectedRevision ?? params?.expectedRevision,
      req.expectedEpoch ?? params?.expectedEpoch,req.expectedDocumentId ?? params?.expectedDocumentId) : {result:await operation()};
    process.stdout.write(JSON.stringify({id,...reply})+'\n');
  } catch (err) {
    process.stdout.write(JSON.stringify({
      id,
      error: { code: err.code || 'INTERNAL_ERROR', message: err.message || String(err), stack: err.stack }
    }) + '\n');
  }
}

// An input burst must not let another command inspect or overwrite an unvalidated draft.
async function serve() {
  for await (const line of rl) {
    if (disconnected) break;
    await dispatch(line);
  }
}
serve().catch(error => {
  console.error(error);
  process.exitCode = 1;
  rl.close();
});
