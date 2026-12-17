'use strict';

const {discover,boundary}=require('./placement-source.cjs');
const {fieldName}=require('./runtime/engine/source-graph.cjs');

const decline=reason=>({ok:false,reason});
const within=(value,window)=>window.start<=value && value<window.end;
const same=(x,y)=>Math.abs(x-y)<=Number.EPSILON*8*Math.max(1,Math.abs(x),Math.abs(y));
const source=(mod,n)=>mod.text.slice(n.start,n.end);
const edit=(mod,n,after)=>({file:mod.file,start:n.start,end:n.end,before:source(mod,n),after:String(after)});
const insert=(mod,at,text)=>edit(mod,{start:at,end:at},text);
function check(value,message) {
  if (!value) throw Object.assign(Error(message),{code:'UNPROVEN_TIMING'});
}

// Fields are writable only when every read is accounted for. In particular,
// moving a boundary must not quietly move a key, ID, opacity or other channel.
function checkReads(item,keys) {
  const {mod,member,clock}=item;
  if (!member) return;
  const approved=[clock.originRef,clock.offsetRef,clock.rateRef].map(r=>r?.read);
  for (const use of member.uses) {
    const parent=mod.parents.get(use);
    check(parent?.type==='MemberExpression' && parent.object===use && fieldName(parent)!=null,
      '成员整体或动态字段另有消费，无法分离时钟');
    const outer=mod.parents.get(parent);
    if (outer?.operator==='??' && outer.right===parent && outer.left.type==='MemberExpression' &&
        mod.lookup(outer.left.object)===member) {
      // Record values have already been restricted to literal scalars.
      // Null (unlike zero, false or "") evaluates the fallback as well.
      const left=item.fields.get(fieldName(outer.left));
      if (left && !(left.type==='Literal' && left.value===null)) continue;
    }
    if (keys.has(fieldName(parent))) check(approved.includes(parent),'已有边界还影响时钟之外的属性');
  }
}

function propertyName(item,name) {
  const all=new Set();
  for (const row of item.array.elements) for (const p of row.properties) all.add(fieldName(p));
  for (const ref of item.member.uses) all.add(fieldName(item.mod.parents.get(ref)));
  let key=name;
  for (let i=2;all.has(key);i++) key=name+i;
  return key;
}

// Shared declarative tables may encode the time origin using the visibility
// in-point. Give only the trimmed record an independent origin. All other
// records still evaluate the original expression, including later consumers.
function writeClock(item,changes,edits,additions) {
  const {clock,mod,sourceMod,member,domain}=item;
  if (clock.kind==='static') return;
  const names=new Set([domain.start.key,domain.end.key].filter(Boolean));
  checkReads(item,names);
  const {shift,offset=clock.offset,rate=clock.rate}=changes;
  if (clock.kind==='unknown') {
    check(!shift && rate==null && offset==null,'无法移动多个不同时钟');
    return;
  }
  const origin=clock.origin+shift;
  if (clock.sharedTime) {
    if (clock.inputs || shift || rate!==clock.rate || offset!==clock.offset) {
      // Keep the original expression and evaluation order intact. This
      // parameter shadows all reads of the same clock. Further edits touch
      // the scalar arguments, never stack another time transform.
      const name=source(mod,item.time.id);
      const inputs=clock.inputs;
      const prefix=inputs?'{ '+inputs.map(n=>source(mod,n)).join('\n')+'\nreturn ':'';
      const suffix=inputs?'; }':'';
      if (inputs) for (const statement of inputs) edits.push(edit(mod,statement,''));
      edits.push(insert(mod,item.body.start,`((${name}) => ${prefix}(`),
        insert(mod,item.body.end,`)${suffix})((${name} - (${origin})) * ${rate} + (${offset}))`));
    }
    return;
  }
  const ref=clock.originRef;
  if (member) {
    if (clock.rateRef?.key) check(!names.has(clock.rateRef.key),'速度与窗口边界共用参数');
    if (clock.offsetRef?.key) check(!names.has(clock.offsetRef.key),'源偏移与窗口边界共用参数');
    const used=[ref,clock.rateRef,clock.offsetRef].map(x=>x?.key).filter(Boolean);
    check(new Set(used).size===used.length,'不同取时参数使用相同字段');
  }
  function setReference(r,value,role) {
    check(Number.isFinite(value),'取时参数必须为有限数值');
    if (r?.key && !names.has(r.key)) {
      checkReads(item,new Set([r.key]));
      if (r.value!==value) edits.push(edit(sourceMod,r.node,value));
    } else if (member) {
      const key=r?.fallback??propertyName(item,role);
      additions.set(key,value);
      if (!r?.fallback) {
        const initial=r?.read??r?.node;
        check(initial,'没有独立时钟参数');
        edits.push(edit(mod,initial,`(${member.id.name}.${key} ?? ${source(mod,initial)})`));
      }
    } else {
      check(r?.node,'没有独立时钟参数');
      const adjacent=mod.text[r.node.start-1]==='-' && value<0;
      edits.push(edit(mod,r.node,adjacent?`(${value})`:value));
    }
  }
  const coupled=ref?.key && names.has(ref.key);
  const current=coupled ? (ref.key===domain.start.key?changes.start:changes.end) : clock.origin;
  if (!same(origin,current)) {
    if (ref) setReference(ref,origin,'origin');
    else if (member) {
      const key=propertyName(item,'origin');
      additions.set(key,origin);
      edits.push(edit(mod,clock.base,`(${source(mod,clock.base)} - (${member.id.name}.${key} ?? 0))`));
    } else {
      edits.push(edit(mod,clock.base,`(${source(mod,clock.base)} - (${origin}))`));
    }
  }
  if (rate!==clock.rate) {
    if (clock.rateRef) setReference(clock.rateRef,rate,'rate');
    else {
      // Scale the unit clock, not the rendered coordinate or an author's
      // phase offset. A row with no rate keeps the multiplier 1.
      check(clock.rate===1 && clock.unitNode,'无法确定独立的速率乘数');
      let multiplier=String(rate);
      if (member) {
        const key=propertyName(item,'rate');
        additions.set(key,rate);
        multiplier=`(${member.id.name}.${key} ?? 1)`;
      }
      const {start,end}=clock.unitNode;
      edits.push(insert(mod,start,'(('),insert(mod,end,`) * ${multiplier})`));
    }
  }
  if (offset!==clock.offset) setReference(clock.offsetRef,offset*(clock.offsetRef?.sign??1),'offset');
}

function recordEdits(item,changes) {
  const {anchor,domain,sourceMod}=item;
  const edits=[], additions=new Map();
  for (const key of ['start','end']) if (changes[key]!==domain[key].value) {
    const value=domain[key].strict ? require('./validation-plan.cjs').adjacentTime(changes[key],false) : changes[key];
    edits.push(edit(sourceMod,domain[key].node,value));
  }
  writeClock(item,changes,edits,additions);
  if (additions.size) {
    const last=anchor.properties.at(-1).end;
    const fields=[...additions].map(([key,value])=>`${key}: ${value}`).join(', ');
    edits.push(insert(sourceMod,last,', '+fields));
  }
  return edits;
}

function split(item,changes,right) {
  const {sourceMod,anchor,type}=item;
  const leftEdits=recordEdits(item,changes);
  let copy=source(sourceMod,anchor);
  for (const e of recordEdits(item,right).sort((a,b)=>b.start-a.start)) {
    if (e.file!==sourceMod.file || e.start<anchor.start || e.end>anchor.end) {
      leftEdits.push(e);
      continue;
    }
    copy=copy.slice(0,e.start-anchor.start)+e.after+copy.slice(e.end-anchor.start);
  }
  if (type==='row') leftEdits.push(insert(sourceMod,anchor.end,', '+copy));
  else {
    // Each pure conditional yields an independent string. The two tests
    // are half-open, so exactly one branch runs at the new seam.
    leftEdits.push(insert(sourceMod,anchor.start,'(('),insert(sourceMod,anchor.end,') + ('+copy+'))'));
  }
  return leftEdits;
}

// A previously unbounded render site only acquires an authored window on
// the first edit. Preserve the existing source spans (including all nested
// tag/call identities); later edits use the ordinary guard planner.
function openWindow(item,left,right) {
  const {mod,body,clock,inline}=item;
  const name=source(mod,item.time.id);
  const test=w=>`${name} >= ${w.start} && ${name} < ${w.end} ? `;
  const literal=inline?'`':'';
  const start=inline?'${':'(';
  const end=inline?'}':')';
  const edits=[];
  writeClock(item,left,edits,new Map());
  let before=start+test(left), after=' : ""';
  // These inserts enclose a new lambda for a multi-read expression. No
  // two zero-length edits at the same location may have ambiguous ordering.
  const prefix=edits.find(e=>e.start===body.start && e.end===e.start);
  const suffix=edits.find(e=>e.start===body.end && e.end===e.start);
  before+=(prefix?.after??'')+literal;
  after=literal+(suffix?.after??'')+after;
  if (right) {
    before=start+'('+before.slice(start.length);
    after+=') + ('+test(right)+(prefix?.after??'')+literal+source(mod,body)+literal+(suffix?.after??'')+' : "")';
  }
  const leading=insert(mod,body.start,before);
  leading.placementAnchor=start.length+(right?1:0)+name.length;
  const trailing=insert(mod,body.end,after+end);
  const inside=edits.filter(e=>e!==prefix && e!==suffix);
  if (item.generator) {
    // Duplicate only the pure expression for this fixed ordinal. The original
    // call stays in the alternate branch with all its source tokens intact.
    let copy=source(mod,body);
    for (const e of inside.sort((a,b)=>b.start-a.start))
      copy=copy.slice(0,e.start-body.start)+e.after+copy.slice(e.end-body.start);
    const condition=`${item.generator.ordinal.id.name} === ${item.serial} ? `;
    const patch=insert(mod,body.start,condition+before+copy+trailing.after+' : ');
    patch.memberAnchors={[item.serial]:condition.length+leading.placementAnchor};
    return [patch];
  }
  return [leading,...inside,{...trailing,closesWindow:true}];
}

function rippleGaps(input) {
  check(Array.isArray(input) && input.length,'波纹操作须列出要闭合的空隙');
  const gaps=input.map(g=>{
    check(g && Number.isFinite(g.start) && Number.isFinite(g.end) && g.start>=0 && g.start<g.end,'空隙边界无效');
    return {start:g.start,end:g.end};
  }).sort((a,b)=>a.start-b.start);
  check(!gaps.some((gap,i)=>i && gap.start<gaps[i-1].end),'空隙重复或重叠');
  return gaps;
}

function timing(item,old,input) {
  const {action,at,delta}=input, {parent,domain,clock}=item;
  let start=domain.start.value,end=domain.end.value,shift=0,rate=clock.rate,offset=clock.offset,right;
  const parentAt=t=>t*parent.rate+parent.offset;
  switch(action) {
    case 'move':
    case 'ripple': {
      let distance=delta;
      if (action==='ripple') {
        const gaps=rippleGaps(input.gaps);
        check(!gaps.some(g=>old.start<g.end && old.end>g.start),'参与者跨越指定空隙，不能整体移动');
        distance=-gaps.filter(g=>g.end<=old.start).reduce((n,g)=>n+g.end-g.start,0);
      }
      check(Number.isFinite(distance),'需要明确的移动量');
      shift=distance*parent.rate;
      if (parent.fps) check(same(shift*parent.fps,Math.round(shift*parent.fps)),'必须按作者子时钟的整帧移动');
      if (domain.start.strict) {
        const {adjacentTime}=require('./validation-plan.cjs');
        start=adjacentTime(adjacentTime(start,false)+shift,true);
      } else start+=shift;
      end+=shift;
      break;
    }
    case 'trimStart':
    case 'trimEnd':
      check(Number.isFinite(at)!==Number.isFinite(delta),'请指定一个裁切点或统一增量');
      if (action==='trimStart') start=Number.isFinite(at)?parentAt(at):start+delta*parent.rate;
      else end=Number.isFinite(at)?parentAt(at):end+delta*parent.rate;
      break;
    case 'split':
      check(item.type!=='three','该可见区间属于同一个三维对象，不能复制构造与加载行为');
      check(Number.isFinite(at) && old.start<at && at<old.end,'切点必须位于窗口内部');
      right={start:parentAt(at),end,rate,offset,shift};
      end=right.start;
      break;
    case 'slip':
      check(Number.isFinite(delta) && clock.rate!=null && clock.kind!=='static','缺少可验证的取源偏移');
      if (clock.offsetRef) offset+=delta;
      else {
        check(rate!==0,'停帧没有独立偏移参数');
        shift=-delta/rate;
      }
      break;
    case 'stretchStart':
    case 'stretch':
    case 'rate': {
      check(clock.rate!=null && clock.kind!=='static','没有可验证的运动时钟');
      const left=action==='stretchStart', anchor=left?end:start;
      if (action!=='rate') {
        check(Number.isFinite(at)!==Number.isFinite(delta),'请指定一个拉伸边界或统一增量');
        const target=Number.isFinite(at)?parentAt(at):(left?start:end)+delta*parent.rate;
        const length=left?end-target:target-start;
        check(length>0,'拉伸终点必须晚于入点');
        rate*= (end-start)/length;
        if (left) start=target;
        else end=target;
      } else rate=input.rate;
      check(Number.isFinite(rate),'需要有限的目标速率');
      const compensation=(anchor-clock.origin)*(clock.rate-rate);
      if (clock.offsetRef) offset+=compensation;
      else if (compensation!==0) {
        check(rate!==0,'冻结时需要独立偏移参数');
        shift=action==='rate' ? -compensation/rate :
          start-clock.origin-(domain.start.value-clock.origin)*clock.rate/rate;
      }
      break;
    }
    default:check(false,'未知的时间操作');
  }
  const left={start,end,shift,rate,offset};
  const windows=[left,right].filter(Boolean).map(c=>({
    start:boundary(parent,c.start),end:boundary(parent,c.end),
    clock:{...old.clock,origin:clock.kind==='static'?0:clock.origin==null?undefined:clock.origin+c.shift,
      rate:c.rate,offset:c.offset}
  }));
  if (parent.fps && Number.isFinite(at)) check(same(parentAt(at)*parent.fps,Math.round(parentAt(at)*parent.fps)),
    '所选父时刻不是作者子时钟的可达边界');
  const duration=input.frame.duration;
  if (item.scene) {
    const {safeWindow}=require('./scene-placements.cjs');
    check(windows.every(w=>w.start>=0 && w.end<=duration && w.start<w.end && safeWindow(item,w)),
      '该区间越过父场景的有效时钟或使用其他合成路径');
    if (item.type==='scene') return {windows,edits:[]};
  }
  for (const w of windows)
    check([w.start,w.end].every(Number.isFinite) && w.start>=0 && w.start<w.end && w.start<duration &&
      (w.end<=Math.max(duration,old.end) || action==='move' && old.end>=duration),
      '操作将越过作品范围或产生空片段');
  return {windows,edits:item.type==='implicit'?openWindow(item,left,right):
    right?split(item,left,right):recordEdits(item,left)};
}

function planPlacement(input) {
  const {frame,files,entry,placementIds,linkedIds=[]}=input;
  if (!frame || frame.preview || !Number.isFinite(frame.duration) || frame.duration<=0)
    return decline('尚未确认作品时长和当前修订');
  if (frame.scope?.kind!=='instance') return decline(frame.scope?.reason??'请先退出局部范围编辑');
  if (!Array.isArray(placementIds) || !placementIds.length || !Array.isArray(linkedIds) ||
      linkedIds.length && !['move','ripple'].includes(input.action))
    return decline('请明确选择参与本次时间操作的摆放实例');
  const ids=[...placementIds,...linkedIds];
  const unique=new Set(ids);
  if (unique.size!==ids.length || !ids.every(id=>typeof id==='string' && id.length===64)) return decline('无效或重复的摆放实例');
  const items=discover(files,entry,frame.duration,frame.sceneTable);
  const timingChanges=[],runtimeIds=[],patches=new Map(),roles=[];
  try {
    for (const id of ids) {
      const matches=frame.intervals.filter(p=>p.id===id);
      check(matches.length===1,'摆放实例已变化，请重新选择');
      const old=matches[0], item=items[old.originIndex];
      check(item && item.anchor.start===old.source.start && item.sourceMod.file===old.source.file,'摆放源码已变化');
      check(!item.reason,item.reason);
      const owners=[...frame.byId.values()].filter(n=>item.type==='three'?
        n?.three?.source===item.site.key : n?.hint?.placement?.id===id);
      if (item.type==='three') {
        check(old.threeSource===item.site.key && owners.length===1 && owners[0].runtime &&
          owners[0].three.visible===within(frame.time,old),'请选择实际呈现该对象的场景，或检查其他可见性驱动');
        const {source}=require('./three-edits.cjs');
        try { source({...input,evidence:{node:owners[0]}}); }
        catch(error) { check(false,error.message); }
      }
      check(!owners.some(n=>n.locked) && !input.lockedPlacementIds?.includes?.(id),'参与者或上级已锁定，或尚未确认与锁定图层的关系');
      if (within(frame.time,old)) check(owners.some(n=>n.runtime),'当前时刻没有已核实的消费节点');
      runtimeIds.push(...owners.filter(n=>n.runtime).map(n=>n.id));
      const {windows,edits}=timing(item,old,input);
      if (item.type==='scene') roles.push({item,windows});
      timingChanges.push({old,windows});
      for (const patch of edits) {
        const key=JSON.stringify([patch.file,patch.start,patch.end]);
        const other=patches.get(key);
        if (patch.memberAnchors && other?.memberAnchors) {
          for (const [member,at] of Object.entries(patch.memberAnchors))
            other.memberAnchors[member]=other.after.length+at;
          other.after+=patch.after;
          continue;
        }
        if (other && (patch.closesWindow && other.placementAnchor!=null ||
                      other.closesWindow && patch.placementAnchor!=null)) {
          const [close,open]=patch.closesWindow?[patch,other]:[other,patch];
          patches.set(key,{...open,after:close.after+open.after,placementAnchor:close.after.length+open.placementAnchor});
          continue;
        }
        check(!patches.has(key) || patches.get(key).after===patch.after,'同一源码被赋予不同的时钟');
        patches.set(key,patch);
      }
    }
    const additions=roles.length?require('./scene-placements.cjs').lift(roles,{edit,insert,check}):[];
    check(patches.size || additions.length,'时间没有变化');
    return {ok:true,edits:[...patches.values(),...additions],runtimeIds,
      label:'时间轴 · '+input.action,response:{timing:{action:input.action,changes:timingChanges}}};
  } catch(error) {
    if (error.code==='UNPROVEN_TIMING') return decline(error.message);
    throw error;
  }
}


// Parse the *patched* module again. The ledger must transfer every retained
// placement. An additional placement can only be the adjacent right half.
function verifyTiming(trace,frame,timing) {
  const changes=new Map(timing.changes.map(change=>[change.old.id,change]));
  const current=trace.placements.map(p=>({...p,id:trace.originTable[p.originIndex].stableKey}));
  const previous=new Set(frame.intervals.map(p=>p.id));
  const pairs=[];
  let i=0;
  for (const old of frame.intervals) {
    const change=changes.get(old.id);
    const matches=[];
    for (const [index,expected] of (change?.windows??[old]).entries()) {
      const actual=current[i++];
      check(actual && (index===0 ? actual.id===old.id : !previous.has(actual.id)),
        '无法保持摆放与源码记录的一一对应');
      check(old.threeSource===actual.threeSource && expected.start===actual.start && expected.end===actual.end &&
        ['kind','parentRate','parentOffset','parentFPS','origin','offset','rate','period'].every(k=>
          expected.clock[k]===actual.clock[k] || same(expected.clock[k],actual.clock[k])),
        '候选重新解析后出现窗口或局部时钟不一致');
      if (change) {
        check(!actual.reason,'候选无法再次独立编辑');
        matches.push(actual);
      }
    }
    if (change) pairs.push({old,windows:matches});
  }
  check(current.length===i && pairs.length===changes.size && new Set(current.map(p=>p.id)).size===i,
    '时间编辑改变了其他消费点');
  return {action:timing.action,changes:pairs,attribute:trace.attribute,files:trace.files,
    originTable:trace.originTable,placements:current};
}

module.exports={planPlacement,verifyTiming};
