'use strict';

// Only standalone, direct calls can claim these source literals. No inferred keyframes.
function gsapProperties({ast,file,base,text}, {add,numericLiteral,fields}) {
  if (!text.includes('gsap') || ast.body.some(node =>
    node.id?.name === 'gsap' || node.declarations?.some(d => d.id.name === 'gsap') ||
    (node.specifiers?.some(s => s.local?.name === 'gsap') && node.source?.value !== 'gsap'))) return;
  const limits = new Map([['opacity',[0,1]],['duration',[0,Number.MAX_SAFE_INTEGER]],
    ['x',[-Number.MAX_SAFE_INTEGER,Number.MAX_SAFE_INTEGER]],['y',[-Number.MAX_SAFE_INTEGER,Number.MAX_SAFE_INTEGER]]]);
  for (const {expression:call} of ast.body) {
    if (call?.type !== 'CallExpression' || call.callee.computed || call.callee.object?.name !== 'gsap' ||
        call.callee.property?.name !== 'to' || call.arguments.length !== 2) continue;
    const [selector,vars] = call.arguments;
    if (selector.type !== 'Literal' || !/^#[A-Za-z_][\w-]*$/.test(selector.value)) continue;
    const options = fields(vars);
    if (!options || options.size !== vars.properties.length) continue;
    for (const [name,literal] of options) {
      const range = limits.get(name), value = numericLiteral(literal);
      if (!range || !Number.isFinite(value) || value < range[0] || value > range[1]) continue;
      const start = base + literal.start, objectId = selector.value.slice(1);
      add(file,start,text.slice(literal.start,literal.end),{
        id:file+'@gsap/'+start, kind:'parameter', name:'gsap.'+name, jsLiteral:true, valueType:'number',
        min:range[0], max:range[1], unit:name === 'duration' ? 's' : '', objectId, targets:[objectId]
      });
    }
  }
}
module.exports = {gsapProperties};
