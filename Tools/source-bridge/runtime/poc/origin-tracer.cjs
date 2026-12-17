'use strict';
const acorn = require('acorn');
const {parseFragment} = require('parse5');
const {createHash} = require('node:crypto');
const {localReference} = require('../engine/source-scope.cjs');
const {traceDOM} = require('../engine/dom-bindings.cjs');
const {walkScript,sourceIndex} = require('../engine/source-graph.cjs');
const hash = value => createHash('sha256').update(value).digest('hex');

const VISUAL_TAGS = new Set([
  'svg', 'g', 'path', 'circle', 'ellipse', 'rect', 'line', 'polyline', 'polygon', 'image', 'use', 'text', 'foreignobject', 'video', 'audio', 'iframe',
]);
const NON_VISUAL_CONTAINERS = new Set([
  'defs', 'pattern', 'mask', 'clippath', 'lineargradient', 'radialgradient', 'filter', 'symbol', 'marker', 'style', 'script',
]);
const LOOP_TYPES = new Set(['ForStatement', 'ForOfStatement', 'ForInStatement', 'WhileStatement', 'DoWhileStatement']);

const CALLABLE = node => /Function(?:Declaration|Expression)$/.test(node?.type ?? '');

function parseJs(source) {
  for (const sourceType of ['module', 'script']) {
    try {
      return acorn.parse(source, { ecmaVersion: 'latest', sourceType, locations: false });
    } catch { /* try next */ }
  }
  return null;
}

function lineIndex(text) {
  const starts = [0];
  for (let i = 0; i < text.length; i++) if (text.charCodeAt(i) === 10) starts.push(i + 1);
  return offset => {
    let lo = 0, hi = starts.length - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (starts[mid] <= offset) lo = mid; else hi = mid - 1;
    }
    return { line: lo + 1, column: offset - starts[lo] + 1 };
  };
}

function fnLabel(node, parent) {
  if (node?.id?.name) return node.id.name;
  if (parent?.type === 'VariableDeclarator' && parent.init === node && parent.id?.type === 'Identifier') return parent.id.name;
  if (parent?.type === 'Property' && parent.value === node && !parent.computed) return parent.key?.name ?? parent.key?.value ?? null;
  if (parent?.type === 'AssignmentExpression' && parent.right === node && parent.left?.type === 'Identifier') return parent.left.name;
  return null;
}

// Prove integer iteration for Array.from({length},(_,index)=>...) and helpers
// forwarding that same index to their callback. Arbitrary map order is not identity.
function arrayFrom(node) {
  return node?.callee?.object?.name === 'Array' && !node.callee.computed && node.callee.property?.name === 'from' &&
    node.arguments[0]?.type === 'ObjectExpression' &&
    node.arguments[0].properties.length === 1 && node.arguments[0].properties[0].key?.name === 'length';
}

// Template holes are values, never evidence for a tag, a separator or an
// attribute name. A helper returning an arbitrary string is not a single shape.
function literalMarkup(node) {
  if (node?.type==='TemplateLiteral') return node.quasis.map(q=>q.value.cooked).join('\x01');
  return node?.type==='Literal' && typeof node.value==='string' ? node.value : undefined;
}

function singleShape(node) {
  const text=literalMarkup(node);
  return text?.match(/^\s*<([a-z][\w:-]*)(?:\s+[\w:.-]+\s*=\s*(?:"[^"<>]*"|'[^'<>]*'))*\s*\/>\s*$/i)?.[1];
}

function functionResults(fn) {
  const results=[];
  function add(expr) {
    if (expr?.type==='ConditionalExpression') {
      add(expr.consequent);
      add(expr.alternate);
    } else if (expr) results.push(expr);
  }
  if (fn.body.type!=='BlockStatement') add(fn.body);
  else walkScript(fn.body,node=>{
    if (CALLABLE(node)) return false;
    if (node.type==='ReturnStatement') add(node.argument);
  });
  return results;
}

// A named return edge may yield different definitions with the same tag.
// Prove a discriminator from the alternatives in source, never from a sample
// of the current attributes. null means no branch can be distinguished here.
function branchSelectors(results,markup) {
  const selectors=new Map();
  if (results.length<2) return selectors;
  const alternatives=results.map(node=>{
    const text=markup(node);
    const tags=new Map();
    for (const [,tag,raw] of text?.matchAll(/<([\w:-]+)((?:\s+[\w:.-]+\s*=\s*(?:"[^"<>]*"|'[^'<>]*'))*)\s*\/?>/g)??[]) {
      if (tags.has(tag)) continue;
      const attrs=new Map();
      for (const [,name,a,b] of raw.matchAll(/\s+([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g))
        attrs.set(name,a??b);
      tags.set(tag,attrs);
    }
    return {node,tags,unknown:text==null || (text.trim() && !tags.size)};
  });
  for (const root of alternatives) for (const [tag,attrs] of root.tags) {
    const others=alternatives.filter(r=>r!==root && (r.unknown || r.tags.has(tag))).map(r=>r.tags.get(tag));
    if (!others.length) {
      // A vector conversion may change this branch into the other branch's tag.
      selectors.set(root.node.start+':'+tag,JSON.stringify([tag]));
      continue;
    }
    let selector=null;
    for (const [name,value] of attrs) {
      if (others.every(r=>r && !r.has(name))) {
        selector=JSON.stringify([tag,name,null]);
        break;
      }
      if (!value.includes('\x01') && others.every(r=>r && !r.get(name)?.includes('\x01') && r.get(name)!==value))
        selector=JSON.stringify([tag,name,value]);
    }
    selectors.set(root.node.start+':'+tag,selector);
  }
  return selectors;
}

// The renderer can return a mutable local, not just a direct conditional.
// Resolve assignment targets by lexical scope and follow aliases to the actual
// producer expressions. Do not execute conditions, getters or user code.
function branchFlow(fn,signatures) {
  const root={slots:new Map()}, scopes=new Map(), writes=[], groups=[], replacements=new Set(), returns=[];
  function declare(scope,id,init) {
    if (id?.type!=='Identifier') return;
    if (!scope.slots.has(id.name)) scope.slots.set(id.name,[]);
    const values=scope.slots.get(id.name);
    if (init) values.push(init);
    groups.push(values);
  }
  function lookup(node,name) {
    for (let scope=scopes.get(node);scope;scope=scope.parent)
      if (scope.slots.has(name)) return scope.slots.get(name);
  }
  for (const param of fn.params) declare(root,param.left??param,param.right);
  if (fn.expression) returns.push(fn.body);
  walkScript(fn.body,(node,parent)=>{
    const outer=scopes.get(parent)??root;
    if (CALLABLE(node)) {
      if (node.type==='FunctionDeclaration') declare(outer,node.id,node);
      return false;
    }
    const scope=node.type==='BlockStatement' || node.type==='SwitchStatement' || LOOP_TYPES.has(node.type) ||
      node.type==='CatchClause' ? {parent:outer,slots:new Map()} : outer;
    scopes.set(node,scope);
    if (node.type==='CatchClause') declare(scope,node.param);
    if (node.type==='VariableDeclarator') declare(parent.kind==='var'?root:scope,node.id,node.init);
    if (node.type==='AssignmentExpression' && node.left.type==='Identifier' && ['=','||=','&&=','??='].includes(node.operator))
      writes.push(node);
    if (node.type==='ReturnStatement' && node.argument) returns.push(node.argument);
    if (node.type==='ConditionalExpression') groups.push([node.consequent,node.alternate]);
    if (node.type==='LogicalExpression' && node.operator!=='&&') groups.push([node.left,node.right]);
  });
  for (const node of writes) {
    const slot=lookup(node,node.left.name);
    if (!slot) continue;
    // A local string can be refined in place before return. The receiver
    // still carries the earlier producer, unlike another helper's result.
    let receiver=node.right;
    while (receiver.type==='CallExpression' && receiver.callee.type==='MemberExpression' &&
        !receiver.callee.computed && ['replace','replaceAll','trim','trimStart','trimEnd'].includes(receiver.callee.property.name))
      receiver=receiver.callee.object;
    if (receiver.type==='Identifier' && lookup(receiver,receiver.name)===slot) continue;
    const retained=receiver.type==='TemplateLiteral' && receiver.expressions.some(expr=>
      expr.type==='Identifier' && lookup(expr,expr.name)===slot);
    if (!retained) replacements.add(slot);
    slot.push(node.right);
  }
  groups.push(returns);
  const branches=[],selectors=new Map(),callSelectors=new Map();
  function markup(node) {
    return node.type==='CallExpression' && node.callee.type==='Identifier' && !lookup(node,node.callee.name)
      ? signatures.get(node.callee.name)?.markup : literalMarkup(node);
  }
  const families=new Map(), changedValues=new Set();
  for (const values of groups) {
    if (values.length<2) continue;
    const choices=new Set(), seen=new Set();
    function add(node) {
      if (seen.has(node)) return;
      seen.add(node);
      const local=node.type==='Identifier' && lookup(node,node.name);
      if (local?.length) local.forEach(add);
      else if (node.type==='ConditionalExpression') {add(node.consequent);add(node.alternate);}
      else if (node.type==='LogicalExpression') {if (node.operator!=='&&') add(node.left); add(node.right);}
      else if (node.type==='AssignmentExpression' && node.operator==='=') add(node.right);
      else if (node.type==='SequenceExpression') add(node.expressions.at(-1));
      else choices.add(node);
    }
    values.forEach(add);
    if (choices.size<2) continue;
    if (replacements.has(values)) for (const choice of choices) changedValues.add(choice);
    // Nested conditions must distinguish a producer from every alternative,
    // including writes outside the condition that introduced it.
    for (const choice of choices) for (const peer of families.get(choice)??[]) choices.add(peer);
    for (const choice of choices) families.set(choice,choices);
  }
  for (const choices of new Set(families.values())) {
    const results=[...choices];
    branches.push(...results);
    // Promote only a family of known leaf values. A single leaf beside an
    // opaque aggregate cannot establish a selector for the larger result.
    const calls=new Set(results.every(r=>markup(r)!=null) ?
      results.filter(r=>r.type==='CallExpression').map(r=>r.start) : []);
    for (const [key,value] of branchSelectors(results,markup)) {
      const [offset,tag]=key.split(':');
      if (!calls.has(+offset)) selectors.set(key,value);
      else {
        if (!callSelectors.has(+offset)) callSelectors.set(+offset,{});
        callSelectors.get(+offset)[tag]=value;
      }
    }
  }
  return {branches,selectors,callSelectors,changedValues:[...changedValues]};
}

function producerSignatures(files) {
  const signatures = new Map(), references = new Map(), opaque = new Set();
  const imports = [];
  for (const [file, source] of Object.entries(files)) {
    if (!/\.m?js$/i.test(file) || typeof source !== 'string') continue;
    const ast = parseJs(source);
    if (!ast) continue;
    const local = new Map();
    signatures.set(file, local);
    // One call in this frame is not a private renderer path. Count source
    // references to each bound helper, including uses under imported aliases.
    const counts=new Map(), reassigned=new Set();
    references.set(file,counts);
    walkScript(ast,(node,parent)=>{
      if (node.type==='AssignmentExpression' && node.left.type==='Identifier') reassigned.add(node.left.name);
      if (node.type!=='Identifier' || parent.id===node || /^Import/.test(parent.type) ||
          parent.property===node && !parent.computed || parent.key===node && !parent.computed) return;
      counts.set(node.name,(counts.get(node.name)??0)+1);
    });
    for (const statement of ast.body) {
      if (statement.source) {
        if (statement.type==='ExportAllDeclaration' || statement.specifiers?.some(s=>s.type==='ImportNamespaceSpecifier'))
          opaque.add(localReference(file,statement.source.value));
        for (const item of statement.specifiers || []) {
          imports.push({file, from:localReference(file,statement.source.value),
            name:item.imported?.name ?? item.local?.name, alias:item.exported?.name ?? item.local?.name});
        }
      }
      const decl = statement.declaration ?? statement;
      for (const entry of decl.declarations ?? [decl]) {
        const fn = entry.init ?? entry;
        if (!CALLABLE(fn) || fn.async || fn.generator || !entry.id?.name) continue;
        const signature={owner:{file,start:fn.start,end:fn.end},uses:0};
        local.set(entry.id.name,signature);
        const results=functionResults(fn);
        const shape=results.length===1 && singleShape(results[0]);
        if (shape && (fn.body.type!=='BlockStatement' || fn.body.body.at(-1)?.type==='ReturnStatement' &&
            fn.body.body.slice(0,-1).every(node=>node.type==='VariableDeclaration'))) {
          signature.shape={tag:shape,file,literal:results[0].start};
          if ((decl.kind==='const' || decl.type==='FunctionDeclaration') && !reassigned.has(entry.id.name))
            signature.markup=literalMarkup(results[0]);
        }
        const ret = fn.body.type === 'BlockStatement' && fn.body.body.length === 1 ? fn.body.body[0].argument : fn.body;
        if (ret?.callee?.property?.name!=='join' || ret.callee.computed || ret.arguments[0]?.value!=='') continue;
        const expr = ret.callee.object;
        if (!arrayFrom(expr)) continue;
        const callback = expr.arguments[1], call = callback?.body;
        const index = callback?.params?.[1]?.name;
        if (!index || call?.type !== 'CallExpression' || call.arguments[0]?.name !== index) continue;
        const slot = fn.params.findIndex(p=>p.type==='Identifier' && p.name === call.callee.name);
        if (slot >= 0 && expr.arguments[0].properties[0].value?.name===fn.params[0]?.name)
          signature.slot=slot;
      }
    }
  }
  for (let n=0; n<imports.length; n++) {
    let changed=false;
    for (const {file,from,name,alias} of imports) {
      const signature = signatures.get(from)?.get(name);
      if (signature && !signatures.get(file).has(alias)) {
        signatures.get(file).set(alias,signature);
        changed=true;
      }
    }
    if (!changed) break;
  }
  for (const [file,local] of signatures) for (const [name,signature] of local)
    signature.uses+=opaque.has(file) ? 2 : references.get(file).get(name)??0;
  return signatures;
}

// Every alternative must emit exactly one known leaf. If the same tag can
// come from two alternatives, the loop counter alone cannot identify either.
function iterationShapes(callback, signatures, file) {
  const body=callback.body;
  if (body.type==='BlockStatement' && (body.body.at(-1)?.type!=='ReturnStatement' ||
      body.body.slice(0,-1).some(node=>node.type!=='VariableDeclaration'))) return;
  const values=functionResults(callback);
  const shapes=values.map(node=>node.type==='CallExpression' && node.callee.type==='Identifier' && !node.optional
    ? signatures.get(node.callee.name)?.shape : {tag:singleShape(node),file,literal:node.start});
  if (shapes.every(s=>s?.tag) && new Set(shapes.map(s=>s.tag)).size===values.length) return shapes;
}

function stableIndex(callback,parameter) {
  if (parameter?.type!=='Identifier') return null;
  let name=parameter.name;
  walkScript(callback.body,node=>{
    const target=node.type==='AssignmentExpression' ? node.left :
      node.type==='UpdateExpression' ? node.argument : null;
    if (target && (target.name===name || /Pattern$/.test(target.type))) name=null;
    if (node.type==='CallExpression' && node.callee.name==='eval') name=null;
  });
  return name;
}

// A counted loop may skip rows or return several siblings per pass. The
// counter is only evidence for a key passed to the call, never a DOM index.
function counterLoop(loop) {
  const {init,test,update}=loop;
  if (loop.type!=='ForStatement' || init?.kind!=='let' || init.declarations.length!==1 ||
      init.declarations[0].init?.value!==0 || test?.operator!=='<' ||
      !Number.isSafeInteger(test.right.value) || test.right.value<=0 || update?.operator!=='++') return;
  const name=init.declarations[0].id.name;
  if (!name || test.left.name!==name || update.argument.name!==name || !stableIndex(loop,init.declarations[0].id)) return;
  let shadow=false;
  walkScript(loop.body,node=>{
    if (node.type==='VariableDeclarator' && (node.id.name===name || node.id.type!=='Identifier' &&
        hasIdentifier(node.id,name)) || node.type==='CatchClause' && hasIdentifier(node.param,name) ||
        (node.type==='FunctionDeclaration' || node.type==='ClassDeclaration') && node.id?.name===name ||
        ['ForInStatement','ForOfStatement'].includes(node.type) && hasIdentifier(node.left,name)) shadow=true;
  });
  if (!shadow) return {name,count:test.right.value};
}

function hasIdentifier(node,name) {
  let found=false;
  walkScript(node,n=>{if (n.type==='Identifier' && n.name===name) found=true;});
  return found;
}

// Only a direct projection of a string-valued field from a literal table can
// identify a mapped invocation. A runtime array index or a variable sort order
// cannot establish this relationship.
function mappedRows(call,fn,tables) {
  if (call?.callee.computed || call?.callee.property?.name!=='map' ||
      call.arguments[0]!==fn || !stableIndex(fn,fn.params[0]) ||
      fn.body.type==='BlockStatement' && (fn.body.body.length!==1 || fn.body.body[0].type!=='ReturnStatement')) return;
  const base=call.callee.object;
  const table=base.type==='ArrayExpression'?base:tables.get(base.name);
  if (table?.elements.length && table.elements.every(row=>row?.type==='ObjectExpression'))
    return {name:fn.params[0].name,items:table.elements};
}

function memberArgument(node,loop,fn,source) {
  if (!loop || loop.fn!==fn || !fn || loop.nested) return;
  for (const arg of node.arguments) {
    if (loop.counter) {
      const {name,count}=loop.counter;
      let prefix,suffix='';
      if (arg.type==='BinaryExpression' && arg.operator==='+' && typeof arg.left.value==='string' &&
          arg.right.name===name) prefix=arg.left.value;
      if (arg.type==='TemplateLiteral' && arg.expressions.length===1 && arg.expressions[0].name===name)
        [prefix,suffix]=arg.quasis.map(q=>q.value.cooked);
      if ((prefix || suffix) && typeof prefix==='string' && typeof suffix==='string')
        return {prefix,suffix,count,read:source.slice(arg.start,arg.end)};
    }
    if (loop.rows && arg.type==='MemberExpression' &&
        !arg.computed && arg.object.name===loop.rows.name) {
      const values=loop.rows.items.map(item=>{
        if (item.properties.some(p=>p.type!=='Property' || p.computed || p.kind!=='init')) return;
        const matches=item.properties.filter(p=>(p.key.name??p.key.value)===arg.property.name);
        return matches.length===1 ? matches[0].value.value : undefined;
      });
      if (values.every(value=>typeof value==='string' && value.length) && new Set(values).size===values.length)
        return {values,read:'Object.getOwnPropertyDescriptor('+loop.rows.name+','+JSON.stringify(arg.property.name)+')?.value'};
    }
  }
}

// Evaluated only in the isolated trace draft. Record an actual return edge,
// never infer that adjacent DOM siblings came from a common generator.
function traceResult(keyValue, value, attr, site, peer) {
  if (typeof value !== 'string' || !value.includes(attr+'=')) return value;
  const re = /<!--[\s\S]*?-->|<[A-Za-z][\w:-]*(?:[^<>"']|"[^"]*"|'[^']*')*>/g;
  const count = Object.create(null);
  let depth=0, roots=0;
  for (const [token] of value.matchAll(/<!--[\s\S]*?-->|<\/?g(?=[\s/>])(?:[^<>"']|"[^"]*"|'[^']*')*>/g)) {
    if (token.startsWith('<!--')) continue;
    if (token.startsWith('</')) depth--;
    else {
      if (depth===0) roots++;
      if (!token.endsWith('/>')) depth++;
    }
  }
  for (const [open] of value.matchAll(re)) {
    const tag = /^<([\w:-]+)/.exec(open)?.[1];
    if (tag) count[tag]=(count[tag] || 0)+1;
  }
  let keyed;
  if (typeof keyValue==='string' && keyValue) {
    const matches=[];
    for (const opening of value.matchAll(re)) {
      if (opening[0].startsWith('<!--')) continue;
      const field=[...opening[0].matchAll(/\s+([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g)]
        .find(([,name,a,b])=>(name==='id' || name.startsWith('data-') && name!=='data-label' &&
          !name.startsWith(attr)) && keyValue===(a??b));
      if (field) matches.push({offset:opening.index,name:field[1]});
    }
    if (matches.length===1) keyed=matches[0];
  }
  const marker = new RegExp(' '+attr+'=(["\\x27])([0-9:]+)\\1');
  return value.replace(re,(open,offset)=>{
    if (!open.includes(attr+'=')) return open;
    const tag = /^<([\w:-]+)/.exec(open)?.[1];
    if (!tag) return open;
    const isolated = count[tag] === 1 || (tag === 'g' && roots===1 && depth===0 && !value.slice(0,offset).trim());
    return open.replace(marker,(_,quote,id)=>{
      const member = Number.isSafeInteger(peer) && peer>=0 && !open.includes(attr+'-peer=') ?
        ' '+attr+'-peer="'+peer+'"' : '';
      const key=keyed?.offset===offset && !open.includes(attr+'-key=') ? ' '+attr+'-key="'+keyed.name+'"' : '';
      return ' '+attr+'='+quote+id+':'+(isolated || key ? site : site+1)+quote+member+key;
    });
  });
}

function maskedLiteral(node,source) {
  if (node.type==='Literal') return source.slice(node.start+1,node.end-1);
  let text='',cursor=node.start+1;
  for (const q of node.quasis) {
    text+='\x01'.repeat(q.start-cursor)+source.slice(q.start,q.end);
    cursor=q.end;
  }
  return text;
}

function scanSegment(raw, baseOffset, quoteChar, htmlStarts, onTag) {
  // frameSVG is inserted into an HTML stage. Use the same foreign-content
  // rules for the masked literal, including nested SVG inside foreignObject.
  // A concatenation is scanned before its individual literals, so record
  // source offsets even when the opening and child are in different parts.
  if (/<foreignObject[\s/>]/i.test(raw)) {
    const prefix='<svg>';
    const stack=[parseFragment(prefix+raw+'</svg>',{sourceCodeLocationInfo:true})];
    while (stack.length) {
      const node=stack.pop();
      const loc=node.sourceCodeLocation?.startTag;
      if (loc && node.namespaceURI==='http://www.w3.org/1999/xhtml')
        htmlStarts.add(baseOffset+loc.startOffset-prefix.length);
      for (const child of node.childNodes??[]) stack.push(child);
    }
  }
  let nonVisualDepth=0;
  const len = raw.length;
  let i = 0;
  while (i < len) {
    const lt = raw.indexOf('<', i);
    if (lt < 0) break;
    // Skip comments and CDATA
    if (raw.startsWith('<!--', lt)) {
      const end = raw.indexOf('-->', lt + 4);
      i = end < 0 ? len : end + 3;
      continue;
    }
    const closing = raw[lt + 1] === '/';
    const nameMatch = /^<\/?([A-Za-z][\w:-]*)(?=[\s/>]|$)/.exec(raw.slice(lt));
    if (!nameMatch) { i = lt + 1; continue; }
    const tag = nameMatch[1], lower = tag.toLowerCase();
    // Scan forward to closing '>' while respecting quotes inside the tag.
    let p = lt + nameMatch[0].length;
    let inQuote = null;
    let foundClose = -1;
    while (p < len) {
      const ch = raw[p];
      if (inQuote) {
        // A JS-escaped delimiter still closes the SVG attribute. Expression
        // slots have already been masked, so only match the markup quote.
        if (ch === inQuote) inQuote = null;
      } else {
        if (ch === '"' || ch === "'") inQuote = ch;
        else if (ch === '<') break; // incomplete / interrupted tag
        else if (ch === '>') { foundClose = p; break; }
      }
      p++;
    }
    if (foundClose < 0) {
      // A JS concatenation can split the root's attributes across literals.
      if (!closing && lower === 'svg' && nonVisualDepth === 0 && /^<svg\s/i.test(raw.slice(lt))) {
        onTag({tag: lower, insertAt: baseOffset + lt + 4, tagStart: baseOffset + lt, tagEnd: baseOffset + lt + 4, quoteChar});
      }
      // Tag spans across a template expression; track non-visual open/close heuristically only when obvious.
      if (!closing && NON_VISUAL_CONTAINERS.has(lower)) nonVisualDepth++;
      else if (closing && NON_VISUAL_CONTAINERS.has(lower) && nonVisualDepth > 0) nonVisualDepth--;
      break;
    }
    const selfClosing = raw[foundClose - 1] === '/';
    const closePos = selfClosing ? foundClose - 1 : foundClose;
    if (closing) {
      if (NON_VISUAL_CONTAINERS.has(lower) && nonVisualDepth > 0) nonVisualDepth--;
    } else if (NON_VISUAL_CONTAINERS.has(lower)) {
      if (!selfClosing) nonVisualDepth++;
    } else if (nonVisualDepth === 0 && (VISUAL_TAGS.has(lower) || htmlStarts.has(baseOffset+lt))) {
      // The timed fragment also owns its literal HTML layout (e.g. the
      // video wrapper). Never infer ownership for an unmarked descendant.
      onTag({
        tag: lower,
        insertAt: baseOffset + closePos,
        tagStart: baseOffset + lt,
        tagEnd: baseOffset + foundClose + 1,
        quoteChar,
      });
    }
    i = foundClose + 1;
  }
}

// A single evaluated string can feed two independently editable render uses.
// Only split a direct call captured by an immediately invoked arrow with one
// unconditional use and one optional use. Never infer copies from DOM order.
function separateUses(call) {
  const fn=call.callee, input=call.arguments[0];
  if (fn.type!=='ArrowFunctionExpression' || fn.async || fn.params.length!==2 ||
      !fn.params.every(p=>p.type==='Identifier') || call.arguments.length!==2 ||
      input?.type!=='CallExpression' || input.callee.type!=='Identifier' || input.optional ||
      fn.body.type!=='TemplateLiteral' || fn.body.expressions.length!==2 ||
      fn.body.quasis.some(q=>q.value.cooked!=='')) return;
  const [first,optional]=fn.body.expressions;
  if (optional.type!=='ConditionalExpression' || optional.test.name!==fn.params[1].name ||
      optional.alternate.value!=='') return;
  const refs=[first,optional.consequent].map(expr=>{
    // Geometry, paint and motion compose at the reference after the split.
    while (expr?.type==='CallExpression' &&
           (expr.callee.name==='__svgEdit' || expr.callee.type==='ArrowFunctionExpression'))
      expr=expr.arguments[0];
    return expr?.type==='Identifier' && expr.name===fn.params[0].name ? expr : null;
  });
  if (refs.every(Boolean)) return refs;
}

function instrumentJsFile(file, source, entries, entryMap, attribute = 'data-motif-origin', forwarders = new Map(), facts, graph, hooks = []) {
  if (!source || !/^[a-zA-Z][\w-]*$/.test(attribute)) return source;
  const ast = facts?.ast ?? parseJs(source);
  if (!ast) return source;
  const posOf = lineIndex(source);
  const insertions = [...hooks];

  const ordinals = new Map(), calls = [], fragmented = new Set();
  const traceName = '__trace_' + hash(attribute).slice(0,16);
  const bindings = new Set(), cached = new Map(), tables = new Map();
  const splitCalls=new Map(), splitRefs=new Set(), objects=new Set(), aliases=new Set();
  const memberName=node=>node?.type==='MemberExpression' && node.object.type==='Identifier' &&
    (node.computed?typeof node.property.value==='string':node.property.type==='Identifier') ?
      node.object.name+'.'+(node.computed?node.property.value:node.property.name):null;
  for (const n of ast.body) {
    const decl = n.declaration ?? n;
    if (decl.type==='ImportDeclaration') for (const imp of decl.specifiers) {
      bindings.add(imp.local.name);
      if (imp.type==='ImportNamespaceSpecifier') objects.add(imp.local.name);
    }
    if (decl.type==='FunctionDeclaration') bindings.add(decl.id?.name);
    if (decl.kind==='const') for (const {id,init} of decl.declarations) {
      if (CALLABLE(init)) bindings.add(id.name);
      else if (id.type==='Identifier' && init?.type==='ArrayExpression') tables.set(id.name,init);
      else if (id.type==='Identifier' && init?.type==='ObjectExpression') {
        objects.add(id.name);
        for (const p of init.properties) {
          if (p.type!=='Property' || p.computed || p.kind!=='init') continue;
          const key=id.name+'.'+(p.key.name??p.key.value);
          if (CALLABLE(p.value)) bindings.add(key);
          else cached.set(key,{start:p.value.start,end:p.value.end});
        }
      } else if (id.type==='Identifier' && ['Identifier','MemberExpression'].includes(init?.type)) {
        aliases.add(id.name);
        bindings.add(id.name);
        cached.set(id.name,{start:init.start,end:init.end});
      }
      else if (id.type==='Identifier' && (init?.type==='CallExpression' || init?.type==='BinaryExpression' && init.operator==='+' || literalMarkup(init)?.includes('<')))
        cached.set(id.name,{start:init.start,end:init.end});
    }
  }
  if (tables.size) {
    const uses=new Map();
    walkScript(ast,(node,parent)=>{
      if (node.type==='Identifier' && tables.has(node.name) &&
          !(parent.type==='Property' && parent.key===node && !parent.computed) &&
          !(parent.type==='MemberExpression' && parent.property===node && !parent.computed))
        uses.set(node.name,(uses.get(node.name)??0)+1);
    });
    for (const name of tables.keys()) if (uses.get(name)!==2) tables.delete(name);
  }
  function identity(fn, kind) {
    const key = file+'#'+(fn?.scope ?? '')+'#'+kind;
    const n = ordinals.get(key) ?? 0;
    ordinals.set(key,n+1);
    return hash(key+'#'+n);
  }

  const htmlStarts=new Set();
  function registerEntry(info) {
    const key = `${info.file}:${info.start}:${info.end}`;
    if (entryMap.has(key)) return entryMap.get(key);
    const id = entries.length;
    entries.push({...info, index:id, ...(info.tag && htmlStarts.has(info.start) ? {html:true} : {})});
    entryMap.set(key, id);
    return id;
  }

  function walk(node, parent, fnCtx, inLoop) {
    if (!node?.type) return;
    if (node.type === 'ImportDeclaration' || node.type === 'ExportAllDeclaration') return;
    if (node.type === 'ExportNamedDeclaration' && node.source) return;
    if (parent?.type === 'Property' && parent.key === node && !parent.computed) return;
    if (parent?.type === 'TaggedTemplateExpression' && parent.quasi === node) return;

    let nextFn = fnCtx;
    let nextLoop = inLoop;
    const lexicalGate=parent?.callee?.name==='__svgEditIn' && parent.arguments[1]===node &&
      node.type==='ArrowFunctionExpression' && node.expression && !node.params.length;
    if (CALLABLE(node) && !lexicalGate) {
      const name = fnLabel(node,parent);
      if (name?.startsWith('__motif') || name?.startsWith('__svgEdit')) return;
      if (node.params.at(-1)?.name==='__svgEditInput' && node.body.callee?.name==='__svgEdit') return;
      const pos = posOf(node.start);
      nextFn = {
        name, scope:identity(fnCtx, 'function:'+name),
        ...branchFlow(node,forwarders),
        start: node.start,
        end: node.end,
        line: pos.line,
        column: pos.column,
      };
      const call = parent?.type === 'CallExpression' ? parent : null;
      const from = arrayFrom(call);
      const slot = forwarders.get(call?.callee?.name)?.slot;
      const iterator = from && call.arguments[1]===node ? node.params[1] :
        slot!=null && call.arguments[slot]===node ? node.params[0] : null;
      const many = call && (iterator || ['map','flatMap','forEach','from'].includes(call.callee.property?.name));
      nextLoop = many ? {key:nextFn.scope, index:stableIndex(node,iterator),fn:nextFn,nested:!!inLoop,
        rows:mappedRows(call,node,tables),
        shapes:iterator && iterationShapes(node,forwarders,file)} : inLoop;
    } else if (LOOP_TYPES.has(node.type)) {
      nextLoop = {key:identity(nextFn, 'loop'), index:null,fn:nextFn,nested:!!inLoop,counter:counterLoop(node)};
    }

    if (node.type==='CallExpression' && !nextLoop && nextFn && bindings.has(node.arguments[0]?.callee?.name)) {
      const refs=separateUses(node);
      if (refs) {
        splitCalls.set(node.arguments[0],refs);
        for (const ref of refs) splitRefs.add(ref);
      }
    }
    if (node.type === 'CallExpression' && node.callee.type==='Identifier' && !node.optional &&
        !/^(?:eval|String|Number|Boolean|Array|Object|Error|TypeError|RangeError|__motif|__svgEdit)/.test(node.callee.name)) {
      calls.push({node,callee:node.callee.name,fn:nextFn,loop:nextLoop,indirect:aliases.has(node.callee.name),
        stableKey:identity(nextFn,'call:'+node.callee.name)});
    } else if (node.type==='CallExpression' && !node.optional && memberName(node.callee) &&
               objects.has(node.callee.object.name)) {
      const callee=memberName(node.callee);
      calls.push({node,callee,fn:nextFn,loop:nextLoop,indirect:true,stableKey:identity(nextFn,'call:'+callee)});
    }
    // A module constant is evaluated once. Trace its actual string use in a
    // renderer, including the same use after composing an earlier edit.
    const access=node.type==='Identifier'?node.name:
      node.type==='MemberExpression' ? source.slice(node.start,node.end) : null;
    let object=node;
    while (object.type==='MemberExpression') object=object.object;
    const lexical=access && nextFn && object.type==='Identifier' && facts?.lookup(object);
    // Resolve the selected field or tuple slot, not the initializer of its
    // enclosing object. An aliased, reassigned or computed key is not a proof.
    const init=lexical && lexical.kind==='const' && !lexical.written &&
      (node!==object || lexical.uses.length>1) && graph?.resolve(facts,node)?.node;
    const shared=init && (init.type==='CallExpression' || init.type==='BinaryExpression' && init.operator==='+' || literalMarkup(init)?.includes('<'));
    const storage=shared ? {start:init.start,end:init.end,local:true} : cached.get(access);
    if (nextFn && access && !splitRefs.has(node) && storage &&
        (parent.type==='TemplateLiteral' || parent.type==='ReturnStatement' ||
         CALLABLE(parent) && parent.body===node || parent.type==='BinaryExpression' && parent.operator==='+' ||
         parent.type==='ConditionalExpression' && parent.test!==node ||
         parent.type==='AssignmentExpression' && parent.operator==='+=' && parent.right===node ||
         parent.type==='CallExpression' && parent.arguments[0]===node &&
           (parent.callee.name==='__svgEdit' || parent.callee.params?.[0]?.name==='__svgEditInput'))) {
      calls.push({node,callee:access,cached:storage,fn:nextFn,loop:nextLoop,
        indirect:node.type==='MemberExpression',stableKey:identity(nextFn,'reference:'+access)});
    }

    // A '+' chain is a sequence of source ranges. Only a tag that
    // starts and ends in a literal can supply an insertion position.
    if (node.type==='BinaryExpression' && node.operator==='+' &&
        !(parent?.type==='BinaryExpression' && parent.operator==='+')) {
      const parts=[];
      function fragment(n) {
        if (n.type==='BinaryExpression' && n.operator==='+') { fragment(n.left); fragment(n.right); }
        else if (n.type==='TemplateLiteral' || n.type==='Literal' && typeof n.value==='string') parts.push(n);
      }
      fragment(node);
      if (parts.length>1 && parts.some(p=>literalMarkup(p)?.includes('<'))) {
        const start=parts[0].start+1;
        let raw='', cursor=start;
        for (const part of parts) {
          raw+='\x01'.repeat(part.start+1-cursor)+maskedLiteral(part,source);
          cursor=part.end-1;
        }
        scanSegment(raw,start,null,htmlStarts,hit=>{
          const first=parts.find(n=>n.start<hit.tagStart && hit.tagStart<n.end-1);
          const last=parts.find(n=>n.start<hit.insertAt && hit.tagEnd<n.end);
          if (!first || !last || first===last || first.type!=='Literal' || last.type!=='Literal' ||
              !raw.slice(hit.tagStart-start,hit.tagEnd-start).endsWith('>')) return;
          const root=hit.tag==='svg';
          const quote=source[root?first.start:last.start], delimiter=quote==='"'?"'":'"';
          const id=registerEntry({file,start:hit.tagStart,end:hit.tagEnd,...posOf(hit.tagStart),tag:hit.tag,
            fnName:nextFn?.name??null,fnStart:nextFn?.start??null,fnEnd:nextFn?.end??null,fnLine:nextFn?.line??null,
            inLoop:!!nextLoop,generatorKey:nextLoop?.key,stableKey:identity(nextFn,'tag:'+hit.tag),
            literalStart:first.start,literalEnd:last.end,
            parts:parts.filter(p=>first.start<=p.start&&p.end<=last.end).map(p=>[p.start,p.end])});
          fragmented.add(hit.tagStart);
          insertions.push({at:root?hit.tagStart+4:hit.insertAt,text:' '+attribute+'='+delimiter+id+delimiter});
        });
      }
    }

    if (node.type === 'TemplateLiteral') {
      const base = node.start + 1;
      const masked = maskedLiteral(node,source);
      if (masked.includes('<')) {
        const inQuasi = offset => node.quasis.some(q => offset >= q.start && offset <= q.end);
        scanSegment(masked, base, '`', htmlStarts, hit => {
          if (!inQuasi(hit.insertAt)) return;
          const p = posOf(hit.tagStart);
          const id = registerEntry({
            file,
            start: hit.tagStart,
            end: hit.tagEnd,
            line: p.line,
            column: p.column,
            tag: hit.tag,
            fnName: nextFn?.name ?? null,
            fnStart: nextFn?.start ?? null,
            fnEnd: nextFn?.end ?? null,
            fnLine: nextFn?.line ?? null,
            inLoop: !!nextLoop, generatorKey:nextLoop?.key,
            iterationShapes:nextLoop?.shapes,
            selector:nextFn?.selectors.get(node.start+':'+hit.tag),
            iterationName:nextLoop?.index, stableKey:identity(nextFn, 'tag:'+hit.tag),
            literalStart:node.start, literalEnd:node.end,
          });
          const peer = nextLoop?.index ? ' '+attribute+'-peer="${'+nextLoop.index+'}"' : '';
          insertions.push({ at: hit.insertAt, text: ` ${attribute}="${id}"` + peer });
        });
      }
      for (const expr of node.expressions) walk(expr, node, nextFn, nextLoop);
      return;
    }

    if (node.type === 'Literal' && typeof node.value === 'string' && node.value.includes('<')) {
      const rawQuote = source[node.start];
      if (rawQuote === "'" || rawQuote === '"') {
        const innerStart = node.start + 1;
        const inner = source.slice(innerStart, node.end - 1);
        const attrQuote = rawQuote === '"' ? "'" : '"';
        scanSegment(inner, innerStart, rawQuote, htmlStarts, hit => {
          if (fragmented.has(hit.tagStart)) return;
          const p = posOf(hit.tagStart);
          const id = registerEntry({
            file,
            start: hit.tagStart,
            end: hit.tagEnd,
            line: p.line,
            column: p.column,
            tag: hit.tag,
            fnName: nextFn?.name ?? null,
            fnStart: nextFn?.start ?? null,
            fnEnd: nextFn?.end ?? null,
            fnLine: nextFn?.line ?? null,
            inLoop: !!nextLoop, generatorKey:nextLoop?.key,
            iterationShapes:nextLoop?.shapes,
            selector:nextFn?.selectors.get(node.start+':'+hit.tag),
            iterationName:nextLoop?.index, stableKey:identity(nextFn, 'tag:'+hit.tag),
            literalStart:node.start, literalEnd:node.end,
          });
          const peer=nextLoop?.index ? ' '+attribute+'-peer='+attrQuote+rawQuote+' + '+nextLoop.index+' + '+rawQuote+attrQuote : '';
          insertions.push({ at: hit.insertAt, text: ` ${attribute}=${attrQuote}${id}${attrQuote}`+peer });
        });
      }
      return;
    }

    for (const [k, child] of Object.entries(node)) {
      if (k === 'type' || k === 'start' || k === 'end') continue;
      if (Array.isArray(child)) {
        for (const item of child) if (item?.type) walk(item, node, nextFn, nextLoop);
      } else if (child?.type) {
        walk(child, node, nextFn, nextLoop);
      }
    }
  }

  walk(ast, null, null, false);
  const uses = new Map();
  for (const {callee,fn} of calls) {
    const key = (fn?.start ?? -1)+':'+callee;
    uses.set(key,(uses.get(key)??0)+1);
  }
  for (const {node,callee,cached,fn,loop,stableKey,indirect} of calls) {
    const id=entries.length;
    const pos=posOf(node.start);
    const signature=forwarders.get(callee);
    const keyed=!cached && signature && memberArgument(node,loop,fn,source);
    const info={file,start:node.start,end:node.end,...pos,fnName:fn?.name??null,
      fnStart:fn?.start??null,fnEnd:fn?.end??null,inLoop:!!loop, generatorKey:loop?.key,
      iterationShapes:loop?.shapes,memberProof:keyed||undefined,
      soleTarget:signature?.uses===1?signature.owner:undefined,
      branchShape:fn?.callSelectors.has(node.start)?signature?.shape:undefined,
      branchSelectors:fn?.callSelectors.get(node.start),
      changesProducer:fn?.changedValues.some(r=>r.start<=node.start && r.end>=node.end) || undefined,
      branchResult:fn?.branches.some(r=>r.start<=node.start && r.end>=node.end) || undefined,
      iterationName:loop?.index,callee,cached,indirect:indirect || undefined,direct:!!cached || bindings.has(callee),stableKey,
      repeated:uses.get((fn?.start ?? -1)+':'+callee)>1 || undefined};
    entries.push({...info,index:id,kind:'call'}, {...info,index:id+1,kind:'container'});
    const refs=splitCalls.get(node);
    for (const [i,ref] of (refs??[node]).entries()) {
      let site=id;
      if (refs) {
        // The producer stays in the ledger. Only the original reference
        // inherits its key. The second lexical occurrence has its own anchor.
        site=entries.length;
        const use={...info,...posOf(ref.start),start:ref.start,end:ref.end,callee:ref.name,reference:true,producerIndex:id,
          stableKey:hash(stableKey+'#use'+i),sourceIndex:i===0?id:undefined};
        entries.push({...use,index:site,kind:'call'},{...use,index:site+1,kind:'container'});
      }
      insertions.push({at:ref.start,text:traceName+'('+(keyed?keyed.read:'null')+','});
      insertions.push({at:ref.end,text:','+JSON.stringify(attribute)+','+site+(loop?.index?','+loop.index:'')+')'});
    }
  }
  traceDOM({ast,file,source,entries,insertions,attribute});
  if (!insertions.length) return source;
  insertions.sort((a, b) => a.at - b.at || (a.priority??0) - (b.priority??0));
  let out = '';
  let cursor = 0;
  for (const ins of insertions) {
    if (ins.at < cursor) continue;
    out += source.slice(cursor, ins.at) + ins.text;
    cursor = ins.at;
  }
  out += source.slice(cursor);
  if (calls.length) out+='\n'+traceResult.toString().replace('traceResult',traceName)+'\n';
  // Guarantee syntax integrity before exposing the traced in-memory module.
  return parseJs(out) ? out : source;
}

function instrumentSnapshotFiles(files, attribute, entry, duration, sceneTable) {
  const {placementTrace}=require('../../placement-source.cjs');
  const {origins:entries,projections:placements,hooks}=placementTrace(files,entry,attribute,duration,sceneTable);
  const entryMap = new Map();
  const tracedFiles = {};
  const forwarders = producerSignatures(files);
  const graph=sourceIndex(files);
  for (const [file, content] of Object.entries(files ?? {})) {
    if (typeof content === 'string' && /\.m?js$/i.test(file)) {
      tracedFiles[file] = instrumentJsFile(file, content, entries, entryMap, attribute, forwarders.get(file),graph.moduleFor(file),graph,hooks.get(file));
    } else {
      tracedFiles[file] = content;
    }
  }
  const dispatch=entry && require('../../scene-placements.cjs').layout(files,entry);
  if (dispatch)
    tracedFiles[entry]+='\n;globalThis['+JSON.stringify(attribute+'-dispatch')+']='+dispatch.probe+';\n';
  return { files: tracedFiles, originTable: entries, placements,
    ...(dispatch?{sceneProbe:true,sceneTable}:{}) };
}

module.exports = { instrumentSnapshotFiles, instrumentJsFile };
