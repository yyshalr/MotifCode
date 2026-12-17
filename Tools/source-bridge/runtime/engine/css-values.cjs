'use strict';

// Accept direct source literals only. Each grammar consumes the complete replacement.
const decimal = /^-?(?:\d+\.?\d*|\.\d+)$/;
const number = s => decimal.test(s) && Number.isFinite(Number(s));
const hexColor = /^#(?:[\da-f]{3}|[\da-f]{4}|[\da-f]{6}|[\da-f]{8})$/i;
const lengthUnits = ['px','%','em','rem','vh','vw','vmin','vmax','cm','mm','in','pt','pc','ch','ex'];
function dimension(s, units, min = -Infinity, unitless = false) {
  const m = /^(-?(?:\d+\.?\d*|\.\d+))([a-z%]*)$/.exec(s);
  return !!m && number(m[1]) && +m[1] >= min && (units.includes(m[2]) || (!m[2] && (unitless || +m[1] === 0)));
}
const length = s => dimension(s,lengthUnits);
const angle = s => dimension(s,['deg','rad','turn','grad']);
function color(value) {
  if (hexColor.test(value) || /^(?:transparent|currentcolor|black|silver|gray|white|maroon|red|purple|fuchsia|green|lime|olive|yellow|navy|blue|teal|aqua|orange|rebeccapurple)$/i.test(value)) return true;
  const match=/^(rgb|rgba|hsl|hsla)\(([^()]*)\)$/i.exec(value);
  if (!match) return false;
  const body=match[2].trim(), legacy=body.includes(',');
  const fields=legacy ? body.split(',').map(x=>x.trim()) : body.split(/\s*\/\s*/);
  if (legacy ? fields.length<3 || fields.length>4 : fields.length>2) return false;
  const channels=legacy ? fields.slice(0,3) : fields[0].split(/\s+/);
  const alpha=legacy ? fields[3] : fields[1];
  const bounded=(v,max)=>number(v) && +v>=0 && +v<=max;
  const percentage=v=>v.endsWith('%') && bounded(v.slice(0,-1),100);
  if (channels.length!==3 || (alpha!==undefined && !bounded(alpha,1) && !percentage(alpha))) return false;
  if (/^hsl/i.test(match[1])) return (number(channels[0]) || angle(channels[0])) && channels.slice(1).every(percentage);
  if (legacy && new Set(channels.map(v=>v.endsWith('%'))).size!==1) return false;
  return channels.every(v=>bounded(v,255)||percentage(v));
}
function shadow(value, drop = false) {
  const tokens=value.trim().split(/\s+/);
  const first=tokens.findIndex(length);
  if (first===-1) return false;
  let end=first;
  while (end<tokens.length && length(tokens[end]) && !tokens[end].endsWith('%')) end++;
  const dims=tokens.slice(first,end);
  if (dims.length<2 || dims.length>(drop?3:4) || (dims.length>2 && parseFloat(dims[2])<0)) return false;
  const extras=[...tokens.slice(0,first),...tokens.slice(end)];
  return extras.filter(color).length<=1 && extras.filter(t=>t==='inset').length<=(drop?0:1) &&
    extras.every(t=>color(t)||t==='inset');
}
function functions(s, valid) {
  const parts = s.match(/[a-zA-Z-]+\([^()]*\)/g);
  if (!parts || parts.join('').replace(/\s/g,'') !== s.replace(/\s/g,'')) return false;
  return parts.every(part => {
    const start=part.indexOf('('),name=part.slice(0,start),args=part.slice(start+1,-1);
    return valid(name,args.trim().split(/\s*,\s*/));
  });
}
function transform(value, svg) {
  if (!svg && value === 'none') return true;
  return functions(value, (name, args) => {
    if (svg) args = args.flatMap(x => x.split(/\s+/));
    const one = args.length === 1, pair = one || args.length === 2;
    if (name === 'translate' || (!svg && ['translateX','translateY'].includes(name)))
      return (name === 'translate' ? pair : one) && args.every(svg ? number : length);
    if (name === 'scale' || (!svg && ['scaleX','scaleY'].includes(name)))
      return (name === 'scale' ? pair : one) && args.every(number);
    if (name === 'rotate') return svg ? (one || args.length === 3) && args.every(number) : one && angle(args[0]);
    if (['skewX','skewY'].includes(name)) return one && (svg ? number : angle)(args[0]);
    return name === 'matrix' && args.length === 6 && args.every(number);
  });
}
function easing(value) {
  if (['linear','ease','ease-in','ease-out','ease-in-out','step-start','step-end'].includes(value)) return true;
  const steps = /^steps\(\s*([1-9]\d*)\s*(?:,\s*(start|end|jump-start|jump-end|jump-both|jump-none)\s*)?\)$/.exec(value);
  if (steps) return Number.isSafeInteger(+steps[1]) && !(+steps[1] === 1 && steps[2] === 'jump-none');
  const bezier = /^cubic-bezier\(([^()]*)\)$/.exec(value);
  const points = bezier?.[1].split(',').map(n=>n.trim());
  return points?.length === 4 && points.every(number) && [points[0],points[2]].every(x=>+x >= 0 && +x <= 1);
}
function offsetValue(raw) {
  if (raw === 'from') return 0;
  if (raw === 'to') return 1;
  if (!raw.endsWith('%') || !number(raw.slice(0,-1))) return null;
  const n = Number(raw.slice(0,-1));
  return n >= 0 && n <= 100 ? n / 100 : null;
}
function validValue(p, raw) {
  if (typeof raw !== 'string' || !raw || raw !== raw.trim() || /[;{}<>!\x00]/.test(raw)) return false;
  const parts = raw.split(/\s+/);
  switch (p.valueType) {
    case 'color': return color(raw) || (raw==='none' && ['fill','stroke'].includes(p.name));
    case 'transform': return transform(raw,false);
    case 'svg-transform': return transform(raw,true);
    case 'easing': return easing(raw);
    case 'offset': return offsetValue(raw) !== null;
    case 'length': return dimension(raw,lengthUnits,p.min, p.svg);
    case 'dimension-attribute': return /^\d+$/.test(raw) && Number.isSafeInteger(+raw);
    case 'time': return dimension(raw,['s','ms'],p.min) && /s$/.test(raw);
    case 'angle': return angle(raw);
    case 'translate': return parts.length <= 2 && parts.every(length);
    case 'scale': return parts.length <= 2 && parts.every(number);
    case 'origin': {
      if (parts.length > 3 || (parts.length === 3 && !(dimension(parts[2],lengthUnits.filter(x=>x!=='%'))))) return false;
      const axes = parts.slice(0,2);
      const horizontal = v => length(v) || ['left','right','center'].includes(v);
      const vertical = v => length(v) || ['top','bottom','center'].includes(v);
      return axes.length === 1 ? horizontal(axes[0]) || vertical(axes[0]) :
        (horizontal(axes[0]) && vertical(axes[1])) || (['top','bottom','center'].includes(axes[0]) && ['left','right','center'].includes(axes[1]));
    }
    case 'radius': return raw.split(/\s*\/\s*/).length <= 2 && raw.split(/\s*\/\s*/).every(pair => {
      const dims = pair.split(/\s+/); return dims.length <= 4 && dims.every(v=>dimension(v,lengthUnits,0));
    });
    case 'shadow': return raw==='none' || raw.split(',').every(item=>shadow(item));
    case 'filter': return raw === 'none' || functions(raw,(name,args) => args.length === 1 &&
      (name === 'drop-shadow' ? shadow(args[0],true) : name === 'blur' ? dimension(args[0],lengthUnits.filter(x=>x!=='%'),0) :
       name === 'hue-rotate' ? angle(args[0]) : ['brightness','contrast','opacity','saturate','grayscale','invert','sepia'].includes(name)
        && dimension(args[0],['%'],0,true)));
    case 'iteration': return raw === 'infinite' || number(raw) && +raw >= 0;
    case 'enum': return p.choices.includes(raw);
    case 'opacity':
    case 'number': return number(raw) && !(p.kind === 'parameter' && /^-?0\d/.test(raw)) &&
      +raw >= (p.min ?? -Infinity) && +raw <= (p.max ?? Infinity);
    default: return false;
  }
}
// A shorthand can be split only when every token has a unique single-animation role.
function shorthandFields(property, raw) {
  if (!['animation','transition'].includes(property)) return [];
  const fields=[], seen=new Set();
  let time=0, named=false, cursor=0;
  for (const token of raw.matchAll(/[\w-]+\([^()]*\)|[^\s,()]+/g)) {
    if (raw.slice(cursor,token.index).trim()) return [];
    cursor=token.index+token[0].length;
    const v=token[0];
    let name;
    if (dimension(v,['s','ms']) && /s$/.test(v)) name=property+'-'+(['duration','delay'][time++]??'invalid');
    else if (easing(v)) name=property+'-timing-function';
    else if (property==='animation' && (number(v)||v==='infinite')) name='animation-iteration-count';
    else if (property==='animation' && ['normal','reverse','alternate','alternate-reverse'].includes(v)) name='animation-direction';
    else if (property==='animation' && ['backwards','forwards','both'].includes(v)) name='animation-fill-mode';
    else if (property==='animation' && ['paused','running'].includes(v)) name='animation-play-state';
    else if (!named && /^[A-Za-z_][\w-]*$/.test(v) && !['initial','inherit','unset','revert','revert-layer'].includes(v)) { named=true;continue; }
    else return [];
    const type=cssType(name,v);
    if (!type || seen.has(name) || !validValue({...type,name},v)) return [];
    seen.add(name);fields.push({name,value:v,index:token.index,...type});
  }
  return raw.slice(cursor).trim() ? [] : fields;
}
function cssType(name, raw, svg = false) {
  const unit = /(-?(?:\d+\.?\d*|\.\d+))([a-z%]+)(?:\)|$)/.exec(raw)?.[2] || '';
  if (['fill','stroke','color','background-color','border-color'].includes(name)) return {valueType:'color',unit:''};
  if (['x','y','cx','cy','left','top','right','bottom','width','height','rx','ry','r','stroke-width'].includes(name))
    return {valueType:'length',unit,svg,min:['width','height','rx','ry','r','stroke-width'].includes(name) ? 0 : undefined};
  if (['opacity','fill-opacity','stroke-opacity'].includes(name)) return {valueType:'opacity',unit:'',min:0,max:1};
  const types = {transform:svg?'svg-transform':'transform',translate:'translate',scale:'scale',rotate:'angle',
    'transform-origin':'origin','border-radius':'radius','box-shadow':'shadow',filter:'filter',
    'animation-timing-function':'easing','transition-timing-function':'easing','animation-iteration-count':'iteration'};
  if (Object.hasOwn(types,name)) return {valueType:types[name],unit};
  if (/^(animation|transition)-(duration|delay)$/.test(name)) return {valueType:'time',unit,min:name.endsWith('duration')?0:undefined};
  const choices = {
    'animation-fill-mode':['none','forwards','backwards','both'],
    'animation-play-state':['running','paused'],
    'animation-direction':['normal','reverse','alternate','alternate-reverse']
  };
  if (Object.hasOwn(choices,name)) return {valueType:'enum',unit:'',choices:choices[name]};
  if (name.startsWith('--')) {
    if (color(raw)) return {valueType:'color',unit:''};
    if (number(raw)) return {valueType:'number',unit:''};
    if (length(raw)) return {valueType:'length',unit};
    if (dimension(raw,['s','ms'])) return {valueType:'time',unit};
    if (angle(raw)) return {valueType:'angle',unit};
  }
  return null;
}
module.exports = {validValue,cssType,offsetValue,shorthandFields};
