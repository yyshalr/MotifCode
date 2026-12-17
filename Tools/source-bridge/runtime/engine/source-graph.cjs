'use strict';
const {localReference}=require('./source-scope.cjs');

function walkScript(node,visit,parent=null) {
  if (!node?.type || visit(node,parent)===false) return;
  for (const child of Object.values(node)) {
    if (Array.isArray(child)) for (const item of child) walkScript(item,visit,node);
    else if (child?.type) walkScript(child,visit,node);
  }
}

const callable=node=>/Function(?:Declaration|Expression)$/.test(node?.type??'');
const nameOf=node=>node?.name??node?.value;
function ownField(node,key) {
  if (node?.type!=='ObjectExpression') return null;
  for (let i=node.properties.length-1;i>=0;i--) {
    const p=node.properties[i];
    if (p.type!=='Property' || p.computed) return null;
    if (nameOf(p.key)===key) return p.kind==='init' ? p.value : null;
  }
  return null;
}
const member=(node,name)=>node?.type==='MemberExpression' &&
  (node.computed ? node.property.value : node.property.name)===name;
const loopTypes=new Set(['ForStatement','ForOfStatement','ForInStatement','WhileStatement','DoWhileStatement']);
const definitionTag=/^(?:defs|pattern|clipPath|mask|filter|linearGradient|radialGradient|marker|symbol|style)$/i;
const animationName=/^(?:animate|motion|pose)|^frameSVG$/i;
const timeName=/^(?:t|time|phase)$/i;
const svgMarkup=/<(?:svg|defs|g|path|circle|ellipse|rect|line|polyline|polygon|image|use|text|symbol)\b/i;

function declaredNames(node) {
  if (node?.type==='Identifier') return [node.name];
  if (node?.type==='RestElement') return declaredNames(node.argument);
  if (node?.type==='AssignmentPattern') return declaredNames(node.left);
  if (node?.type==='ArrayPattern') return node.elements.flatMap(declaredNames);
  if (node?.type==='ObjectPattern') return node.properties.flatMap(p=>declaredNames(p.value??p));
  return [];
}

function buildSourceGraph(parsedScripts,position) {
  const scripts=new Map(parsedScripts.filter(s=>s.scene).map(s=>[s.file,s]));
  const scopes=new Map(), parents=new Map(), owners=new Map(), files=new Map(), labels=new Map();
  const calls=[], strings=[], exportsByFile=new Map();
  function bind(scope,id,value) {
    for (const name of declaredNames(id)) {
      scope.bindings.set(name,scope.bindings.has(name)?null:id.type==='Identifier'?value:null);
      if (value?.type) labels.set(value,name);
    }
  }
  for (const [file,{ast}] of scripts) {
    const exported=new Map(), stars=[];
    exportsByFile.set(file,{exported,stars});
    let scope={bindings:new Map(),parent:null};
    scopes.set(ast,scope);
    walkScript(ast,(node,parent)=>{
      const outer=parent ? scopes.get(parent) : scope;
      scope=outer;
      files.set(node,file);
      parents.set(node,parent);
      owners.set(node,callable(parent)?parent:owners.get(parent));
      if (node.type==='FunctionDeclaration' || node.type==='ClassDeclaration')
        bind(outer,node.id,node);
      if (callable(node) || ['BlockStatement','ForStatement','ForOfStatement','ForInStatement','CatchClause','SwitchStatement'].includes(node.type)) {
        scope={bindings:new Map(),parent:outer};
        if (callable(node)) {
          if (node.id) bind(scope,node.id,node);
          for (const param of node.params) bind(scope,param,null);
        } else if (node.param) bind(scope,node.param,null);
      }
      scopes.set(node,scope);
      if (node.type==='VariableDeclarator') {
        let declarationScope=scope;
        if (parent.kind==='var') {
          const owner=owners.get(node);
          declarationScope=scopes.get(owner??ast);
        }
        bind(declarationScope,node.id,node.init);
      }
      if (node.type==='ImportDeclaration') {
        const importedFile=localReference(file,node.source.value);
        for (const spec of node.specifiers)
          bind(scope,spec.local,{importedFile,importedName:spec.imported?nameOf(spec.imported):spec.type==='ImportDefaultSpecifier'?'default':null});
      } else if (node.type==='ExportNamedDeclaration') {
        const decl=node.declaration;
        for (const name of declaredNames(decl?.id).concat((decl?.declarations??[]).flatMap(d=>declaredNames(d.id))))
          exported.set(name,{local:name});
        for (const spec of node.specifiers) exported.set(nameOf(spec.exported),node.source?
          {file:localReference(file,node.source.value),name:nameOf(spec.local)}:{local:nameOf(spec.local)});
      } else if (node.type==='ExportDefaultDeclaration') {
        exported.set('default',{node:node.declaration});
      } else if (node.type==='ExportAllDeclaration' && !node.exported) {
        stars.push(localReference(file,node.source.value));
      } else if (node.type==='CallExpression') calls.push(node);
      else if (node.type==='TemplateElement' || (node.type==='Literal' && typeof node.value==='string')) {
        strings.push(node);
      }
    });
  }

  function exportedValue(file,name,seen) {
    const table=exportsByFile.get(file), key=JSON.stringify([file,name]);
    if (!table || !name || seen.has(key)) return null;
    const next=new Set(seen).add(key), spec=table.exported.get(name);
    if (spec?.node) return spec.node;
    if (spec?.local) return lookup(scripts.get(file).ast,spec.local,next);
    if (spec) return exportedValue(spec.file,spec.name,next);
    if (name==='default') return null;
    const values=new Set(table.stars.map(from=>exportedValue(from,name,next)).filter(Boolean));
    return values.size===1?[...values][0]:null;
  }
  function bindingScope(node,name) {
    for (let scope=scopes.get(node);scope;scope=scope.parent)
      if (scope.bindings.has(name)) return scope;
  }
  function binding(node,name) {
    return bindingScope(node,name)?.bindings.get(name) ?? null;
  }
  function lookup(node,name,seen=new Set()) {
    const value=binding(node,name);
    return value?.importedFile ? exportedValue(value.importedFile,value.importedName,seen) : value;
  }
  function resolve(node,seen=new Set()) {
    while (node?.type==='Identifier' || node?.type==='MemberExpression') {
      if (seen.has(node)) return null;
      seen.add(node);
      if (node.type==='Identifier') node=lookup(node,node.name);
      else {
        const {object,property,computed}=node;
        if (computed && property.type!=='Literal') return null;
        const name=nameOf(property), namespace=object.type==='Identifier'?binding(object,object.name):null;
        node=namespace?.importedFile && namespace.importedName===null ? exportedValue(namespace.importedFile,name,new Set()) :
          ownField(resolve(object,seen),name);
      }
    }
    return node;
  }
  const callee=call=>resolve(call.callee);
  function label(node) {
    const parent=parents.get(node);
    return labels.get(node)??node?.id?.name??(parent?.type==='ExportDefaultDeclaration'?'default':
      parent?.type==='Property' && parent.value===node && !parent.computed?nameOf(parent.key):undefined);
  }
  const callName=call=>label(callee(call))??call.callee.name??(!call.callee.computed?call.callee.property?.name:undefined);
  function span(node,title,start=node.start,end=node.end) {
    const file=files.get(node), {base}=scripts.get(file);
    return {file,start:base+start,end:base+end,...position(file,base+start),label:title};
  }
  function semanticSpan(node,symbol,semanticRoles) {
    return {...span(node,symbol),symbol,semanticRoles};
  }
  function reference(node,parent) {
    return node.type==='Identifier' && parent?.id!==node &&
      !(parent?.property===node && !parent.computed) && !(parent?.key===node && !parent.computed && !parent.shorthand) &&
      !/^Import|^Export.*Specifier/.test(parent?.type??'');
  }
  function dependsOnTime(root) {
    let timed=false;
    walkScript(root,(node,parent)=>{
      if (timed) return false;
      timed=(reference(node,parent) && timeName.test(node.name)) ||
        (node.type==='MemberExpression' && timeName.test(nameOf(node.property)));
    });
    return timed;
  }
  const timedFunction=fn=>fn.params.some(param=>declaredNames(param).some(name=>timeName.test(name)));
  const symbolRoles=new Map();
  function mark(node,...roles) {
    if (!node?.type) return;
    if (!symbolRoles.has(node)) symbolRoles.set(node,new Set());
    for (const role of roles) symbolRoles.get(node).add(role);
  }
  function animationIn(roots,excluded=[]) {
    const queue=roots.filter(Boolean), seen=new Set();
    let result=null, best=0;
    function offer(node,symbol,score) {
      if (score<=best || excluded.includes(node)) return;
      result=semanticSpan(node,symbol??'animation',['animation-logic']);
      best=score;
      mark(node,'animation-logic');
    }
    for (const root of queue) {
      if (seen.has(root)) continue;
      seen.add(root);
      walkScript(root,(node,parent)=>{
        if (callable(node)) {
          if (node!==root && node.type==='FunctionDeclaration') return false;
          const name=label(node);
          if (animationName.test(name??'')) offer(node,name,4);
          else if (timedFunction(node)) offer(node,name,2);
        } else if (node.type==='CallExpression') {
          const name=callName(node), fn=callee(node);
          if (animationName.test(name??'')) offer(callable(fn)?fn:node,name,4);
          else if (name && node.arguments.some(dependsOnTime))
            offer(callable(fn) && !symbolRoles.get(fn)?.has('structure-definition')?fn:node,name,3);
          if (callable(fn)) queue.push(fn);
        } else if (reference(node,parent)) {
          const target=resolve(node);
          if (target && label(target)) queue.push(target);
        }
      });
    }
    return result;
  }
  function addCandidate(map,key,location) {
    if (typeof key!=='string' || !key || !location) return;
    if (!map.has(key)) map.set(key,[]);
    const list=map.get(key);
    if (!list.some(item=>item.file===location.file && item.start===location.start && item.end===location.end))
      list.push(location);
  }
  function indexUnique(map,key,location,candidates=null) {
    if (typeof key!=='string' || !key) return;
    if (candidates) addCandidate(candidates,key,location);
    const previous=map.get(key);
    if (previous && previous.file===location.file && previous.start===location.start && previous.end===location.end) return;
    map.set(key,map.has(key)?null:location);
  }
  const modeDefinitions=new Map(), modeCandidates=new Map();
  const textLiterals=new Map(), textCandidates=new Map(), patternDefinitions=new Map(), patternCandidates=new Map();
  const speech=new Map(), actors=new Map(), actorCandidates=new Map(), generators=new Map(), modeFunctions=new Map(), modeSites=new Map();
  const callers=new Map(), targets=new Map();
  for (const call of calls) {
    const fn=callee(call);
    if (!callable(fn)) continue;
    targets.set(call,fn);
    if (!callers.has(fn)) callers.set(fn,[]);
    callers.get(fn).push(call);
  }
  function formal(node) {
    if (node?.type!=='Identifier') return;
    const scope=bindingScope(node,node.name);
    for (let fn=owners.get(node);fn;fn=owners.get(fn)) {
      if (scopes.get(fn)!==scope) continue;
      const index=fn.params.findIndex(p=>declaredNames(p).includes(node.name));
      if (index>=0) return {fn,index};
      break;
    }
  }
  const arrayFrom=call=>member(call.callee,'from') && call.callee.object.name==='Array' &&
    !bindingScope(call,'Array');
  const arrayMethod=call=>member(call.callee,'map') || member(call.callee,'flatMap');
  function arrayInput(node,seen=new Set()) {
    if (!node || seen.has(node)) return false;
    const next=new Set(seen).add(node), value=resolve(node);
    if (value?.type==='ArrayExpression') return true;
    if (value?.type==='CallExpression')
      return arrayFrom(value) || (arrayMethod(value) && arrayInput(value.callee.object,next));
    const parameter=formal(node), sites=callers.get(parameter?.fn);
    return !!sites?.length && parameter.fn.params[parameter.index].type==='Identifier' &&
      sites.every(site=>arrayInput(site.arguments[parameter.index],next));
  }

  // Track which actual arguments are invoked, and which are invoked repeatedly.
  // Passing a callback through a helper is not sufficient: it must reach a call
  // in a loop body or an iteration slot. The iterable and initializer run once.
  const callbacks=new Map();
  function recordSlot(call,index,many) {
    if (!call.arguments[index] || call.arguments.slice(0,index+1).some(a=>a.type==='SpreadElement')) return false;
    if (!callbacks.has(call)) callbacks.set(call,new Map());
    const slots=callbacks.get(call);
    if (slots.has(index) && (slots.get(index) || !many)) return false;
    slots.set(index,many);
    return true;
  }
  function localLoop(node,owner=owners.get(node)) {
    let many=false;
    for (let child=node,p=parents.get(node);p && p!==owner;child=p,p=parents.get(p)) {
      if (loopTypes.has(p.type) && p.init!==child && p.right!==child) many=true;
      if (!callable(p)) continue;
      const outer=parents.get(p);
      const slot=callbacks.get(outer)?.get(outer.arguments.indexOf(p));
      if (slot===undefined) return; // A nested declaration alone is not an invocation.
      if (slot) many=true;
    }
    return many;
  }
  for (const call of calls) {
    if (arrayFrom(call)) recordSlot(call,1,true);
    else if ((arrayMethod(call) || member(call.callee,'forEach')) && arrayInput(call.callee.object)) recordSlot(call,0,true);
  }
  function propagate(call,argument,many) {
    if (argument?.type!=='Identifier') return false;
    const seen=new Set();
    while (argument?.type==='Identifier' && !seen.has(argument)) {
      seen.add(argument);
      const alias=binding(argument,argument.name);
      if (alias?.type!=='Identifier') break;
      argument=alias;
    }
    const param=formal(argument);
    if (!param || param.fn.params[param.index].type!=='Identifier') return false;
    const loop=localLoop(call,param.fn);
    if (loop===undefined) return false;
    let changed=false;
    for (const site of callers.get(param.fn)??[])
      if (recordSlot(site,param.index,many || loop)) changed=true;
    return changed;
  }
  // Resolve forwarding chains to a fixed point, including ESM aliases and cycles.
  let changed=true;
  while (changed) {
    changed=false;
    for (const call of calls) {
      if (propagate(call,call.callee,false)) changed=true;
      for (const [index,many] of callbacks.get(call)??[])
        if (propagate(call,call.arguments[index],many)) changed=true;
    }
  }
  const invoked=new Map(), repeated=new Set();
  function invoke(call,fn,many) {
    if (!callable(fn)) return;
    const owner=owners.get(call);
    if (!invoked.has(owner)) invoked.set(owner,new Set());
    invoked.get(owner).add(fn);
    if (many || localLoop(call)) repeated.add(fn);
  }
  for (const call of calls) {
    invoke(call,targets.get(call),false);
    for (const [index,many] of callbacks.get(call)??[]) invoke(call,resolve(call.arguments[index]),many);
  }
  for (const fn of repeated) for (const child of invoked.get(fn)??[]) repeated.add(child);
  const inLoopContext=node=>localLoop(node) || repeated.has(owners.get(node));
  function resolveInstanceSpecs(expr) {
    if (expr?.type!=='MemberExpression' || expr.object?.type!=='Identifier' ||
        (expr.computed && expr.property.type!=='Literal')) return [];
    const itemName=expr.object.name, field=nameOf(expr.property);
    let listNode=null;
    for (let p=parents.get(expr);p;p=parents.get(p)) {
      if (p.type==='ForOfStatement') {
        const left=p.left?.type==='VariableDeclaration' ? p.left.declarations?.[0]?.id : p.left;
        if (declaredNames(left).includes(itemName)) {listNode=resolve(p.right);break;}
      }
      if (callable(p)) {
        if (p.params?.[0] && declaredNames(p.params[0]).includes(itemName)) {
          const outer=parents.get(p);
          if (outer?.type==='CallExpression' && (member(outer.callee,'map') || member(outer.callee,'flatMap') || member(outer.callee,'forEach'))) {
            listNode=resolve(outer.callee.object);
          }
        }
        break;
      }
    }
    if (listNode?.type!=='ArrayExpression') return [];
    const specs=[];
    for (const el of listNode.elements) {
      const obj=resolve(el);
      if (obj?.type!=='ObjectExpression') continue;
      const idField=ownField(obj,field);
      if (idField?.type==='Literal' && typeof idField.value==='string') specs.push({id:idField.value,specNode:obj});
    }
    return specs;
  }
  function register(id,tag,site,definition,animationLogic=null,extra={}) {
    if (typeof id!=='string' || !/^[a-zA-Z_][\w-]*$/.test(id)) return;
    const semanticRoles=['shot-callsite',...(definition?['structure-definition']:[]),...(animationLogic?['animation-logic']:[])];
    const actor={...site,tag,definition,animationLogic,semanticRoles,layerKind:['g','svg','a'].includes(tag)?'group':'standalone',...extra};
    if (!actorCandidates.has(id)) actorCandidates.set(id,[]);
    actorCandidates.get(id).push(actor);
    indexUnique(actors,id,actor);
  }
  function returned(fn) {
    if (fn.body.type!=='BlockStatement') return [fn.body];
    const result=[];
    walkScript(fn.body,node=>{
      if (callable(node)) return false;
      if (node.type==='ReturnStatement') result.push(node.argument);
    });
    return result;
  }
  // Project an authored identity attribute back to the parameter that supplies
  // it. Function names, argument positions and incidental string literals do
  // not imply a shape, a shared paint or an instance ID.
  const paramValue=node=>node?.type==='AssignmentPattern'?node.left:node;
  function parameterSource(fn,node,key,seen=new Set()) {
    if (!node || seen.has(node)) return;
    seen.add(node);
    if (node.type==='MemberExpression' && key===undefined && (!node.computed || node.property.type==='Literal'))
      return parameterSource(fn,node.object,nameOf(node.property),seen);
    if (node.type!=='Identifier') return;
    const param=formal(node);
    if (!param) return parameterSource(fn,binding(node,node.name),key,seen);
    if (param.fn!==fn) return;
    const index=param.index, value=paramValue(fn.params[index]);
    if (value.type==='Identifier') return {index,key};
    if (value.type!=='ObjectPattern' || key!==undefined) return;
    const prop=value.properties.find(p=>!p.computed && paramValue(p.value)?.name===node.name);
    if (prop) return {index,key:nameOf(prop.key)};
  }
  const paintTag=/^(?:pattern|linearGradient|radialGradient)$/i;
  function paintName(node) {
    const value=resolve(node);
    if (value?.type==='ConditionalExpression')
      return paintTag.test(value.consequent.value) && paintTag.test(value.alternate.value) ? 'gradient' : null;
    return paintTag.test(value?.value)?value.value:null;
  }
  function argumentSource(call,result) {
    const node=call.arguments[result.index];
    if (!node || call.arguments.slice(0,result.index+1).some(a=>a.type==='SpreadElement')) return {};
    if (result.key===undefined) return {node};
    const obj=resolve(node);
    if (obj?.type!=='ObjectExpression') return {node,key:result.key};
    const field=ownField(obj,result.key);
    if (field) return {node:field};
    const spreads=obj.properties.filter(p=>p.type==='SpreadElement');
    return spreads.length===1 && !obj.properties.some(p=>p.computed || nameOf(p.key)===result.key) ?
      {node:spreads[0].argument,key:result.key} : {};
  }
  const outputs=new Map();
  function output(fn,active=new Set()) {
    if (!callable(fn) || active.has(fn)) return;
    if (outputs.has(fn)) return outputs.get(fn);
    const visited=new Set(), next=new Set(active).add(fn);
    let match, conflict=false;
    function offer(target,tag,node,key) {
      const source=parameterSource(fn,node,key);
      if (!source) return;
      if (match && (match.target!==target || match.tag!==tag || match.index!==source.index || match.key!==source.key))
        conflict=true;
      match={target,tag,...source};
    }
    function trace(expr) {
      if (!expr || visited.has(expr)) return;
      visited.add(expr);
      switch (expr.type) {
        case 'Identifier': trace(resolve(expr));break;
        case 'ConditionalExpression': trace(expr.consequent);trace(expr.alternate);break;
        case 'BinaryExpression': if (expr.operator==='+') {trace(expr.left);trace(expr.right);}break;
        case 'CallExpression': {
          const child=output(targets.get(expr),next);
          if (child) {
            const {node,key}=argumentSource(expr,child);
            offer(child.target,child.tag,node,key);
          }
          if (member(expr.callee,'replace') || member(expr.callee,'replaceAll')) trace(expr.callee.object);
          break;
        }
        case 'TemplateLiteral': {
          let prefix='';
          for (const [i,hole] of expr.expressions.entries()) {
            prefix+=(i?'\x01':'')+expr.quasis[i].value.raw;
            const attr=/\s(?:id|data-(?:character|camera|motif-id|motion-id|layer|group|track))\s*=\s*(["'])$/.exec(prefix);
            if (!attr || !expr.quasis[i+1].value.raw.startsWith(attr[1])) continue;
            const start=prefix.lastIndexOf('<');
            if (start<=prefix.lastIndexOf('>')) continue;
            let tag=/^<([\w-]+|\x01)\s/.exec(prefix.slice(start))?.[1];
            if (tag==='\x01') tag=paintName(expr.expressions[prefix.slice(0,start).split('\x01').length-1]);
            if (!tag) continue;
            if (paintTag.test(tag) || tag==='gradient') offer(fn,'gradient',hole);
            else if (!prefix.slice(0,start).trim() && !definitionTag.test(tag) && svgMarkup.test('<'+tag+'>')) offer(fn,tag,hole);
          }
          break;
        }
      }
    }
    for (const expr of returned(fn)) trace(expr);
    const result=conflict?null:match;
    outputs.set(fn,result);
    return result;
  }

  function shortText(value) {
    return typeof value==='string' && value.length<=160 && value.trim() && !/[<>\r\n]/.test(value);
  }
  for (const call of calls) {
    const fn=targets.get(call);
    const name=callName(call);
    if (callbacks.has(call) && [...callbacks.get(call).values()].some(Boolean))
      addGenerator(call,name??'callback','call');
    const result=output(fn);
    if (!result) continue;
    const {node:id,key}=argumentSource(call,result);
    if (!id || key!==undefined) continue;
    const {target,tag}=result;
    if (tag==='gradient') {
      if (typeof id.value==='string') {
        const roles=['structure-definition','shared-asset'];
        mark(target,...roles);
        indexUnique(patternDefinitions,id.value,semanticSpan(call,id.value,roles),patternCandidates);
      }
      continue;
    }
    mark(target,'structure-definition');
    const definition=semanticSpan(target,label(target)??tag,['structure-definition']);
    const site=semanticSpan(call,name??tag,['shot-callsite']);
    const owner=owners.get(call);
    const animationLogic=animationIn([...call.arguments,fn].filter(node=>node?.type),[target,call]) ??
      (callable(owner) && owner!==target && (animationName.test(label(owner)??'') || timedFunction(owner)) ?
        semanticSpan(owner,label(owner)??'animation',['animation-logic']) : null);
    const loopFlag=inLoopContext(call);
    if (id.type==='Literal') register(id.value,tag,site,definition,animationLogic,{inLoop:loopFlag,computedId:false});
    else {
      const specs=resolveInstanceSpecs(id);
      if (specs.length) {
        for (const {id:specId,specNode} of specs) {
          const specSite={...semanticSpan(specNode,specId,['shot-callsite']),instanceSpec:true,generatorCallsite:site};
          register(specId,tag,specSite,definition,animationLogic,{inLoop:false,computedId:false,instanceSpec:true});
        }
      } else {
        for (const value of indexedIds(id)) register(value,tag,site,definition,animationLogic,{inLoop:true,computedId:true});
      }
    }
  }

  function indexedIds(node) {
    // shortcut: expand only a proven bounded integer loop with a literal prefix.
    if (node.type!=='BinaryExpression' || node.operator!=='+' || typeof node.left.value!=='string' || node.right.type!=='Identifier') return [];
    for (let p=parents.get(node);p && !callable(p);p=parents.get(p)) {
      if (p.type!=='ForStatement') continue;
      const [init]=p.init?.declarations??[], test=p.test, update=p.update, name=node.right.name;
      if (init?.id.name!==name || resolve(node.right)!==init.init || !Number.isSafeInteger(init.init?.value) ||
          test?.operator!=='<' || test.left.name!==name || !Number.isSafeInteger(test.right.value) ||
          update?.operator!=='++' || update.argument.name!==name) continue;
      const start=init.init.value, count=test.right.value-start;
      if (count>0 && count<=100) return Array.from({length:count},(_,i)=>node.left.value+(start+i));
    }
    return [];
  }

  for (const node of strings) {
    const file=files.get(node), {text}=scripts.get(file), literal=node.type==='Literal';
    const start=node.start+(literal?1:0), raw=text.slice(start,node.end-(literal?1:0));
    const template=parents.get(node);
    if (literal || template.expressions?.length===0) {
      const value=literal?node.value:node.value.cooked;
      if (shortText(value)) indexUnique(textLiterals,value,span(literal?node:template,value),textCandidates);
    }
    for (const m of raw.matchAll(/<(?:pattern|linearGradient|radialGradient)\b[^<>]*?\bid\s*=\s*((?:\\)?["'])([\w.-]+)\1[^<>]*/gi)) {
      const roles=['structure-definition','shared-asset'];
      const location=span(node,m[2],start+m.index,start+m.index+m[0].length+(raw[m.index+m[0].length]==='>'?1:0));
      indexUnique(patternDefinitions,m[2],{...location,symbol:m[2],semanticRoles:roles},patternCandidates);
      mark(owners.get(node),...roles);
    }
    // Check template expressions for per-instance spec IDs like id="${item.id}" inside loops/maps.
    if (!literal && template?.type==='TemplateLiteral') {
      const qIdx=template.quasis.indexOf(node);
      const expr=qIdx>=0 ? template.expressions[qIdx] : null;
      if (expr && /(?:^|[\s<])(?:id|data-(?:character|camera|motif-id|motion-id|layer|group|track))\s*=\s*["']$/.test(raw)) {
        const specs=resolveInstanceSpecs(expr);
        if (specs.length) {
          const open=raw.lastIndexOf('<');
          const tag=open>raw.lastIndexOf('>') ? /^<([\w-]+)/.exec(raw.slice(open))?.[1] ?? 'g' : 'g';
          const owner=owners.get(node);
          const def=owner ? semanticSpan(owner,label(owner)??tag,['structure-definition']) : null;
          for (const {id:specId,specNode} of specs) {
            const specSite={...semanticSpan(specNode,specId,['shot-callsite']),instanceSpec:true};
            register(specId,tag,specSite,def,null,{inLoop:false,computedId:false,instanceSpec:true});
          }
        }
      }
    }
    const seenTagIds=new Set();
    for (const m of raw.matchAll(/(^|[\s<])((data-(?:character|camera|motif-id|motion-id|layer|group|track)|id)\s*=\s*((?:\\)?["'])([A-Za-z_][\w.-]*)\4)/g)) {
      const offset=m.index+m[1].length;
      const opening=raw.lastIndexOf('<',offset);
      const tag=opening>raw.lastIndexOf('>',offset) ?
        /^<([\w-]+)/.exec(raw.slice(opening))?.[1] : null;
      const [, , , attr, ,id]=m;
      if (opening>=0) {
        const tagKey=opening+':'+id;
        if (seenTagIds.has(tagKey)) continue;
        seenTagIds.add(tagKey);
      }
      const arg=literal?node:template, call=parents.get(arg);
      const directCall=call?.type==='CallExpression' && call.arguments.includes(arg) ? call : null;
      if (definitionTag.test(tag??'') || (!tag && !['data-camera','data-character','data-motif-id','data-layer','data-group'].includes(attr) && !directCall)) continue;
      const marker=span(node,id,start+offset,start+offset+m[2].length);
      const owner=owners.get(node), incoming=callers.get(owner);
      const definition=owner && (attr==='data-character' || tag) ? semanticSpan(owner,label(owner)??id,['structure-definition']) : null;
      if (definition) mark(owner,'structure-definition');
      const siteNode=directCall??((attr==='data-character'||attr==='data-camera') && definition && incoming?.length===1?incoming[0]:null);
      const site=siteNode ? semanticSpan(siteNode,id,['shot-callsite']) : {...marker,symbol:id,semanticRoles:['shot-callsite']};
      const animationLogic=animationIn([arg,...(siteNode?.arguments??[])],[owner,siteNode]) ??
        (callable(owner) && !definition && (animationName.test(label(owner)??'') || timedFunction(owner)) ?
          semanticSpan(owner,label(owner)??id,['animation-logic']) : null);
      const loopFlag=inLoopContext(siteNode??node);
      register(id,tag??'g',site,definition,animationLogic,{inLoop:loopFlag,computedId:false});
    }
  }

  function addGenerator(node,name,kind) {
    const owner=owners.get(node), key=owner??files.get(node);
    const {label:_,...location}=span(node,name);
    if (!generators.has(key)) generators.set(key,[]);
    generators.get(key).push({kind,name,...location,symbol:name,semanticRoles:['dynamic-generator']});
    mark(key,'dynamic-generator');
    if (kind==='call') mark(callee(node),'dynamic-generator');
  }
  for (const [file,{ast}] of scripts) {
    walkScript(ast,node=>{
      if (loopTypes.has(node.type))
        addGenerator(node,node.type==='ForStatement'?'for':node.type==='ForOfStatement'?'for…of':node.type==='ForInStatement'?'for…in':'while','loop');
    });
    for (const name of exportsByFile.get(file).exported.keys()) {
      const node=resolve(exportedValue(file,name,new Set()));
      if (name==='speech' && callable(node)) {
        mark(node,'structure-definition');
        indexUnique(speech,name,semanticSpan(node,label(node)??name,['structure-definition']));
      }
      if (/(?:Scenes|Stages)$/i.test(name)) indexTable(node);
      if (/^(?:shots|cuts)$/i.test(name) && node?.type==='ArrayExpression') {
        for (const item of node.elements) {
          if (item?.type!=='ObjectExpression') continue;
          const sid=ownField(item,'id')?.value, mode=ownField(item,'mode')?.value;
          const fnNode=ownField(item,'render') ?? ownField(item,'fn') ?? (typeof mode==='string' ? lookup(ast,mode) : null);
          const fn=resolve(fnNode);
          if (callable(fn)) {
            if (typeof mode==='string') setMode(mode,fn,item);
            if (typeof sid==='string') setMode(sid,fn,item);
          }
        }
      }
    }
    for (const [name,node] of scopes.get(ast).bindings)
      if (/^(?:renderShot|scenes|stages)$/i.test(name)) indexTable(resolve(node));
  }
  for (const node of strings) {
    const owner=owners.get(node);
    if (!owner) continue;
    const raw=node.value.raw??node.value;
    const m=/\bdata-shot\s*=\s*["']([^"'${}]+)["']/.exec(raw);
    if (m && !modeDefinitions.has(m[1])) setMode(m[1],owner,owner);
  }
  function setMode(key,fn,site) {
    if (typeof key!=='string' || !callable(fn)) return;
    mark(fn,'structure-definition');
    indexUnique(modeDefinitions,key,semanticSpan(fn,label(fn)??key,['structure-definition']),modeCandidates);
    if (modeDefinitions.get(key)) {
      modeFunctions.set(key,fn);
      if (site && !modeSites.has(key)) modeSites.set(key,site);
    } else {
      modeFunctions.delete(key);
      modeSites.delete(key);
    }
  }
  function indexTable(node,seen=new Set()) {
    if (node?.type!=='ObjectExpression' || seen.has(node)) return;
    seen.add(node);
    for (const prop of node.properties) {
      if (prop.type==='SpreadElement') indexTable(resolve(prop.argument),seen);
      else if (!prop.computed && prop.kind==='init') {
        const key=nameOf(prop.key), fn=resolve(prop.value);
        if (callable(fn)) {
          setMode(key,fn,prop);
          const fnName=label(fn);
          if (fnName && fnName!==key && !modeDefinitions.has(fnName)) setMode(fnName,fn,prop);
          if (/^P\d+$/.test(key)) for (const expr of returned(fn)) indexModeDispatch(expr);
        }
      }
    }
  }
  function indexModeDispatch(expr) {
    if (expr?.type==='ConditionalExpression' && expr.test.type==='BinaryExpression' && expr.test.operator==='===') {
      const {left,right}=expr.test;
      const mode=member(left,'mode')?right.value:member(right,'mode')?left.value:null;
      if (mode && expr.consequent.type==='CallExpression') {
        setMode(mode,callee(expr.consequent),expr.consequent);
        // Same-name fallback is only provable when it is the section's sole other mode.
        indexModeDispatch(expr.alternate);
      }
    } else if (expr?.type==='CallExpression' && expr.callee.computed && member(expr.callee.property,'mode')) {
      indexTable(resolve(expr.callee.object));
    }
  }
  for (const {ast} of scripts.values()) {
    const directions=scopes.get(ast).bindings.get('directionBySection');
    if (directions?.type!=='ObjectExpression') continue;
    for (const p of directions.properties) {
      const section=nameOf(p.key), fn=modeFunctions.get(section);
      if (!fn || p.value?.type!=='ArrayExpression') continue;
      const options=new Set(p.value.elements.map(n=>n?.value).filter(v=>typeof v==='string' && !modeDefinitions.has(v)));
      const [value]=returned(fn);
      if (value?.type==='ConditionalExpression' && value.alternate.type==='CallExpression') {
        if (options.size===1 && member(value.test.left,'mode') && modeFunctions.has(value.test.right.value))
          setMode([...options][0],callee(value.alternate),value.alternate);
      } else if (!(value?.type==='CallExpression' && value.callee.computed)) {
        for (const mode of options) setMode(mode,fn,modeSites.get(section));
      }
    }
  }
  function orderedScenes(node,seen=new Set()) {
    node=resolve(node);
    if (node?.type!=='ArrayExpression' || seen.has(node)) return [];
    const next=new Set(seen).add(node);
    return node.elements.flatMap(item=>item?.type==='SpreadElement' ? orderedScenes(item.argument,next) : [resolve(item)]);
  }
  for (const call of calls) {
    // An ordered scene list indexed by the active shot is an authored dispatch table.
    const index=call.callee.computed && call.callee.property;
    const key=index?.type==='Identifier'?index.name:index?.type==='MemberExpression'?nameOf(index.property):null;
    if (/^(?:mode|shot|scene)(?:Id|Code)?$/i.test(key??'')) indexTable(resolve(call.callee.object));
    if (index?.type!=='CallExpression' || !member(index.callee,'indexOf')) continue;
    orderedScenes(call.callee.object).forEach((fn,i)=>{
      const name=label(fn), expected=String(i+1).padStart(2,'0');
      if (/^[vs]\d+$/i.test(name??'') && name.slice(1)===expected) setMode(name.toUpperCase(),fn,call);
    });
  }

  function dynamicIn(fn) {
    const result=[], reachable=new Set([fn]);
    for (const owner of reachable) {
      result.push(...(generators.get(owner)??[]));
      for (const target of invoked.get(owner)??[]) reachable.add(target);
    }
    return result;
  }
  const dynamicGenerators=new Map();
  for (const [mode,fn] of modeFunctions) {
    const items=dynamicIn(fn);
    if (items.length) dynamicGenerators.set(mode,items);
  }
  for (const [owner,items] of generators) {
    const file=typeof owner==='string'?owner:files.get(owner);
    if (!dynamicGenerators.has(file)) dynamicGenerators.set(file,[]);
    dynamicGenerators.get(file).push(...items);
  }
  for (const [node,name] of labels) {
    if (!files.has(node)) continue;
    if (callable(node) && (animationName.test(name) || timedFunction(node))) mark(node,'animation-logic');
    if (/^(?:frameSVG|renderFrame|stageFrame|createRenderer|setupRenderer)$/i.test(name)) mark(node,'render-infra');
    const value=node.value??node.quasis?.map(part=>part.value.raw).join('')??'';
    if (typeof value==='string' && svgMarkup.test(value)) mark(node,'structure-definition');
    if (typeof value==='string' && (/\.(?:svg|png|webp|jpe?g|gif|woff2?|mp3|wav)(?:[?#].*)?$/i.test(value) || /<defs\b/.test(value)))
      mark(node,'shared-asset');
  }
  for (const node of strings) {
    const value=node.value?.raw??node.value;
    if (svgMarkup.test(value)) mark(owners.get(node),'structure-definition');
  }
  const bySymbol=node=>semanticSpan(node,label(node)??(node.type==='CallExpression'?callName(node):null)??node.type,
    [...(symbolRoles.get(node)??[])]);
  function dependenciesOf(fn,excluded=new Set()) {
    const queue=[fn], seen=new Set(), result=[];
    for (const root of queue) {
      if (seen.has(root) || excluded.has(root)) continue;
      seen.add(root);
      if (label(root) || root===fn) result.push(root);
      walkScript(root,(node,parent)=>{
        if (excluded.has(node)) return false;
        if (node.type!=='MemberExpression' && !reference(node,parent)) return;
        const target=resolve(node);
        if (target && label(target) && files.has(target) && !seen.has(target)) {
          queue.push(target);
          if (node.type==='MemberExpression') return false;
        }
      });
    }
    return result;
  }
  const modeSemantics=new Map(), modeDependencies=new Map(), modeObjects=new Map(), objectSemantics=new Map();
  function semantics(actor) {
    const {definition,animationLogic,semanticRoles,layerKind,tag,...callsite}=actor;
    return {definition,callsite:{...callsite,semanticRoles:['shot-callsite']},animationLogic,semanticRoles};
  }
  const unique=map=>Object.fromEntries([...map].filter(([,value])=>value));
  for (const [mode,fn] of modeFunctions) {
    const site=modeSites.get(mode), definition=modeDefinitions.get(mode);
    const callsite=site ? semanticSpan(site,mode,['shot-callsite']) : null;
    const animationLogic=animationIn([fn],[fn,site]);
    const semanticRoles=[...(symbolRoles.get(fn)??[]),...(site?['shot-callsite']:[]),...(animationLogic?['animation-logic']:[])];
    modeSemantics.set(mode,{definition,callsite,animationLogic,semanticRoles:[...new Set(semanticRoles)]});
  }
  for (const [mode,fn] of modeFunctions) {
    const dependencies=dependenciesOf(fn).map(bySymbol), candidates=new Map();
    modeDependencies.set(mode,dependencies);
    for (const [id,rows] of actorCandidates) {
      if (actors.get(id)) continue;
      for (const row of rows) if (dependencies.some(dep=>dep.file===row.file && dep.start<=row.start && row.end<=dep.end))
        indexUnique(candidates,id,row);
    }
    modeObjects.set(mode,Object.fromEntries([...candidates].filter(([,row])=>row).map(([id,row])=>[id,semantics(row)])));
  }
  const sceneFunctions=new Set(modeFunctions.values());
  const definitionUses=new Map();
  const writtenCalls=new Set(calls.map(node=>{
    const {file,start,end}=span(node);
    return JSON.stringify([file,start,end]);
  }));
  const callsiteUses=new Map(), sharedCallsites=new Map();
  for (const [id,rows] of actorCandidates) for (const row of rows) {
    const {definition,callsite}=semantics(row);
    const siteKey=JSON.stringify([callsite.file,callsite.start,callsite.end]);
    if (!callsiteUses.has(siteKey)) callsiteUses.set(siteKey,{ids:new Set(),inLoop:false,computedId:false,instanceSpec:false,callsite});
    const entry=callsiteUses.get(siteKey);
    entry.ids.add(id);
    if (row.inLoop) entry.inLoop=true;
    if (row.computedId) entry.computedId=true;
    if (row.instanceSpec) entry.instanceSpec=true;
    if (!definition || !writtenCalls.has(siteKey)) continue;
    const key=JSON.stringify([definition.file,definition.start,definition.end]);
    if (!definitionUses.has(key)) definitionUses.set(key,new Map());
    definitionUses.get(key).set(siteKey,callsite);
  }
  for (const [siteKey,entry] of callsiteUses) {
    const ids=[...entry.ids];
    if (ids.length>1 || (entry.inLoop && !entry.instanceSpec)) {
      sharedCallsites.set(siteKey,{ids,inLoop:entry.inLoop,computedId:entry.computedId,callsite:entry.callsite});
    }
  }
  const infra=[...symbolRoles].filter(([,roles])=>roles.has('render-infra')).map(([node])=>node);
  const renderDependencies=[...new Set(infra.flatMap(fn=>dependenciesOf(fn,sceneFunctions)))].map(bySymbol);
  for (const [id,actor] of actors) if (actor) objectSemantics.set(id,semantics(actor));
  const candidatesObj=map=>Object.fromEntries([...map].filter(([,list])=>list.length>1));
  const actorCandidatesObj=Object.fromEntries([...actorCandidates].filter(([id,rows])=>!actors.get(id) && rows.length>1)
    .map(([id,rows])=>[id,rows.map(row=>semantics(row))]));
  return {actors,sourceGraph:{modeDefinitions:unique(modeDefinitions),modeCandidates:candidatesObj(modeCandidates),
    speechDefinition:speech.get('speech')??null,textLiterals:unique(textLiterals),textCandidates:candidatesObj(textCandidates),
    patternDefinitions:unique(patternDefinitions),patternCandidates:candidatesObj(patternCandidates),
    dynamicGenerators:Object.fromEntries(dynamicGenerators),modeSemantics:unique(modeSemantics),
    modeDependencies:unique(modeDependencies),renderDependencies,objectSemantics:unique(objectSemantics),
    actorCandidates:actorCandidatesObj,modeObjects:unique(modeObjects),
    definitionUses:Object.fromEntries([...definitionUses].map(([key,sites])=>[key,[...sites.values()]])),
    callsiteUses:Object.fromEntries([...callsiteUses].map(([key,entry])=>[key,[...entry.ids]])),
    sharedCallsites:Object.fromEntries(sharedCallsites),
    symbols:[...symbolRoles.keys()].map(bySymbol)}};
}
const acorn=require('acorn');
const isScope=n=>callable(n) || ['BlockStatement','CatchClause','ForStatement','ForOfStatement','ForInStatement'].includes(n.type);
const fieldName=n=>n.computed ? (n.property??n.key)?.value : (n.property??n.key)?.name??n.key?.value;
const graphs=new WeakMap();

// Index declarations before following uses, including hoisted declarations
// and shadows. All offsets are Acorn UTF-16 half-open spans in one snapshot.
function sourceIndex(files) {
  if (graphs.has(files)) return graphs.get(files);
  const modules=new Map();
  function moduleFor(file) {
    if (modules.has(file)) return modules.get(file);
    const text=files[file];
    if (typeof text!=='string') return;
    let ast;
    try { ast=acorn.parse(text,{sourceType:'module',ecmaVersion:'latest'}); }
    catch { return; }
    const scopes=new WeakMap(), parents=new WeakMap(), at=new Map(), exports=new Map(), definitions=new WeakSet();
    const mod={file,text,ast,parents,at,exports,lookup};
    modules.set(file,mod);
    function lookup(node,name=node?.name) {
      for (let s=scopes.get(node);s;s=s.parent) if (s.names.has(name)) return s.names.get(name);
    }
    function declare(scope,id,init,extra={}) {
      if (!id) return;
      if (id.type==='Identifier') {
        const binding={mod,id,init,uses:[],...extra};
        definitions.add(id);
        if (scope.names.has(id.name)) binding.ambiguous=true;
        scope.names.set(id.name,binding);
      } else if (id.type==='AssignmentPattern') declare(scope,id.left,null,{...extra,defaultValue:id.right});
      else if (id.type==='RestElement') declare(scope,id.argument);
      else if (id.type==='ObjectPattern') for (const p of id.properties) declare(scope,p.value??p.argument);
      else if (id.type==='ArrayPattern') for (const p of id.elements) declare(scope,p);
    }
    walkScript(ast,(node,parent)=>{
      const outer=scopes.get(parent);
      const scope=!outer || isScope(node) ? {parent:outer,names:new Map(),fn:!outer||callable(node)} : outer;
      scopes.set(node,scope);
      if (parent) parents.set(node,parent);
      if (!at.has(node.start)) at.set(node.start,[]);
      at.get(node.start).push(node);
      if (node.type==='FunctionDeclaration') declare(outer,node.id,node);
      if (node.type==='FunctionExpression' && node.id) declare(scope,node.id,node);
      if (callable(node)) for (const param of node.params) declare(scope,param,null,{parameter:true});
      if (node.type==='CatchClause') declare(scope,node.param);
      if (node.type==='VariableDeclarator') {
        let target=scope;
        if (parent.kind==='var') while (!target.fn) target=target.parent;
        declare(target,node.id,node.init,{kind:parent.kind});
      }
      if (node.type==='ImportDeclaration') for (const s of node.specifiers)
        declare(scope,s.local,null,{from:localReference(file,node.source.value),imported:s.imported?.name??
          (s.type==='ImportNamespaceSpecifier'?'*':'default')});
      if (node.type==='ExportDefaultDeclaration') exports.set('default',{node:node.declaration});
      if (node.type==='ExportNamedDeclaration') {
        const decl=node.declaration;
        if (decl?.id?.name) exports.set(decl.id.name,{node:decl.id});
        for (const s of decl?.declarations??[]) if (s.id.name) exports.set(s.id.name,{node:s.id});
        for (const s of node.specifiers) exports.set(s.exported.name,
          node.source?{from:localReference(file,node.source.value),name:s.local.name}:{node:s.local});
      }
    });
    walkScript(ast,(node,parent)=>{
      if (node.type!=='Identifier' || definitions.has(node) || /^Import/.test(parent.type) ||
          !parent.computed && (parent.property===node || parent.key===node && !parent.shorthand) ||
          parent.type==='ExportSpecifier') return;
      const binding=lookup(node);
      if (!binding) return;
      binding.uses.push(node);
      let lhs=node, container=parent;
      while (container?.type==='MemberExpression' && container.object===lhs) {
        lhs=container; container=parents.get(lhs);
      }
      if (container?.type==='AssignmentExpression' && lhs===container.left ||
          container?.type==='UpdateExpression' || container?.operator==='delete') binding.written=true;
    });
    return mod;
  }
  function exported(file,name,seen) {
    const mod=moduleFor(file);
    const link=mod?.exports.get(name);
    if (!link || seen.has(link)) return;
    seen.add(link);
    return link.from ? exported(link.from,link.name,seen) : resolve(mod,link.node,seen);
  }
  function resolve(mod,node,seen=new Set()) {
    if (!mod || !node || seen.has(node)) return;
    seen.add(node);
    if (node.type==='Identifier') {
      const binding=mod.lookup(node);
      if (!binding || binding.written || binding.ambiguous) return;
      return binding.from ? exported(binding.from,binding.imported,seen) : resolve(mod,binding.init,seen);
    }
    if (node.type==='MemberExpression') {
      const key=fieldName(node);
      if (key==null) return;
      const ns=node.object.type==='Identifier' && mod.lookup(node.object);
      if (ns?.imported==='*') return exported(ns.from,key,seen);
      const obj=resolve(mod,node.object,seen);
      if (obj?.node.type==='ArrayExpression' && Number.isSafeInteger(+key) && String(+key)===String(key) &&
          !obj.node.elements.some(item=>item?.type==='SpreadElement'))
        return resolve(obj.mod,obj.node.elements[+key],seen);
      if (obj?.node.type!=='ObjectExpression') return;
      for (const p of [...obj.node.properties].reverse()) {
        if (p.type!=='Property'||p.kind!=='init'||fieldName(p)==null) return;
        if (fieldName(p)===key) return resolve(obj.mod,p.value,seen);
      }
      return;
    }
    return {mod,node};
  }
  const index={moduleFor,resolve,exported:(file,name)=>exported(file,name,new Set())};
  graphs.set(files,index);
  return index;
}

module.exports={buildSourceGraph,walkScript,sourceIndex,fieldName,callable};
