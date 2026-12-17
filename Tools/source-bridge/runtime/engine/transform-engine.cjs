'use strict';

const acorn=require('acorn');
const parseOptions={ecmaVersion:'latest',sourceType:'module',preserveParens:true};
const identityMatrix=()=>[1,0,0,1,0,0];
const radians=degrees=>degrees*Math.PI/180;

function composeMatrix({tx=0,ty=0,rotDeg=0,sx=1,sy=1,ox=0,oy=0,shear=0}={}) {
  const quadrant=(rotDeg/90%4+4)%4;
  const cos=Number.isInteger(quadrant)?[1,0,-1,0][quadrant]:Math.cos(radians(rotDeg));
  const sin=Number.isInteger(quadrant)?[0,1,0,-1][quadrant]:Math.sin(radians(rotDeg));
  const a=cos*sx,b=sin*sx,c=cos*shear-sin*sy,d=sin*shear+cos*sy;
  return [a,b,c,d,tx+ox-a*ox-c*oy,ty+oy-b*ox-d*oy];
}

// With column vectors, the right-hand transform runs first.
function multiplyMatrix([a,b,c,d,e,f],[g,h,i,j,k,l]) {
  return [a*g+c*h,b*g+d*h,a*i+c*j,b*i+d*j,a*k+c*l+e,b*k+d*l+f];
}

function invertMatrix([a,b,c,d,e,f]) {
  const determinant=a*d-b*c;
  if (!Number.isFinite(determinant) || determinant===0) throw RangeError('Cannot invert a singular affine matrix');
  const inverse=[d/determinant,-b/determinant,-c/determinant,a/determinant];
  const [g,h,i,j]=inverse;
  inverse.push(-g*e-i*f,-h*e-j*f);
  if (!inverse.every(Number.isFinite)) throw RangeError('Affine inverse is outside the numeric range');
  return inverse;
}

function applyPoint([a,b,c,d,e,f],{x,y}) {
  return {x:a*x+c*y+e,y:b*x+d*y+f};
}

function applyVector([a,b,c,d],{dx,dy}) {
  return {dx:a*dx+c*dy,dy:b*dx+d*dy};
}

function decomposeMatrix([a,b,c,d,tx,ty]) {
  const sx=Math.hypot(a,b);
  if (!sx) return {tx,ty,rotDeg:c||d?Math.atan2(-c,d)*180/Math.PI:0,sx:0,sy:Math.hypot(c,d)};
  const cos=a/sx,sin=b/sx;
  const sy=cos*d-sin*c,shear=cos*c+sin*d;
  return {tx,ty,rotDeg:Math.atan2(b,a)*180/Math.PI,sx,sy,
    ...(Math.abs(shear)>Number.EPSILON*Math.max(Math.abs(c),Math.abs(d))*2?{shear}:{})};
}

function localToWorld(parentWorldMatrix,localMatrixOrPoint) {
  return Array.isArray(localMatrixOrPoint)?multiplyMatrix(parentWorldMatrix,localMatrixOrPoint):
    applyPoint(parentWorldMatrix,localMatrixOrPoint);
}

function worldToLocal(parentWorldMatrix,worldPointOrDelta) {
  const inverse=invertMatrix(parentWorldMatrix);
  return Object.hasOwn(worldPointOrDelta,'dx')?applyVector(inverse,worldPointOrDelta):applyPoint(inverse,worldPointOrDelta);
}

function screenToCanvas(stageRect,viewBox,screenPt) {
  const [x,y,width,height]=Array.isArray(viewBox)?viewBox:
    [viewBox.x??viewBox.minX??0,viewBox.y??viewBox.minY??0,viewBox.width,viewBox.height];
  if (!(stageRect.width>0 && stageRect.height>0 && width>0 && height>0)) throw RangeError('Expected a nonempty rectangle and viewBox');
  return {x:x+(screenPt.x-(stageRect.left??stageRect.x))*width/stageRect.width,
    y:y+(screenPt.y-(stageRect.top??stageRect.y))*height/stageRect.height};
}

function composeAnimatedAndManualTransform(animationMatrix,manualDelta={}) {
  const manual=Array.isArray(manualDelta)?manualDelta:composeMatrix({tx:manualDelta.dx,ty:manualDelta.dy,
    rotDeg:manualDelta.dRotDeg,sx:manualDelta.scaleX,sy:manualDelta.scaleY,...manualDelta});
  return multiplyMatrix(manual,animationMatrix);
}

const decimalSource='[+-]?(?:\\d+\\.?\\d*|\\.\\d+)(?:[eE][+-]?\\d+)?';
const decimal=new RegExp('^'+decimalSource+'$');
const digits=raw=>{
  const text=String(raw).trim();
  if (!decimal.test(text)) return 0;
  const [significand,exponent='0']=text.toLowerCase().split('e');
  return Math.min(100,Math.max(0,(significand.split('.')[1]?.length??0)-Number(exponent)));
};

function formatPrecision(value,referenceText='') {
  if (!Number.isFinite(value)) throw RangeError('Expected a finite transform value');
  const text=value.toFixed(digits(referenceText)||0);
  return Number(text)===0?text.replace(/^-/,''):text;
}

function updatedNumber(value,reference='') {
  if (!Number.isFinite(value)) throw RangeError('Transform result is outside the numeric range');
  const clean=Number(value.toPrecision(15));
  const precision=Math.max(digits(reference)||0,digits(clean));
  return formatPrecision(clean,precision?'0.'+'0'.repeat(precision):'0');
}

// Project the gesture once into the selected node's actual parent space.
// Directions ignore translation, while world origins and pivots are points.
function projectTransform({delta={},parentWorldMatrix=identityMatrix(),worldMatrix}) {
  const {dx=0,dy=0,scaleX=1,scaleY=1,dRotDeg=0}=delta;
  const pivot=delta.pivot??{x:0,y:0};
  if (![dx,dy,scaleX,scaleY,dRotDeg,pivot.x,pivot.y].every(Number.isFinite) ||
      !Array.isArray(parentWorldMatrix) || ![4,6].includes(parentWorldMatrix.length) ||
      !parentWorldMatrix.every(Number.isFinite) || (worldMatrix!=null &&
       (!Array.isArray(worldMatrix) || worldMatrix.length!==6 || !worldMatrix.every(Number.isFinite))))
    throw RangeError('Invalid transform coordinates');
  const parent=parentWorldMatrix.length===4?[...parentWorldMatrix,0,0]:parentWorldMatrix;
  const inverse=invertMatrix(parent);
  const move=applyVector(inverse,{dx,dy}), anchor=applyPoint(inverse,pivot);
  const matrix=composeMatrix({tx:move.dx,ty:move.dy,sx:scaleX,sy:scaleY,rotDeg:dRotDeg,ox:anchor.x,oy:anchor.y});
  if (!matrix.every(Number.isFinite)) throw RangeError('Invalid transform matrix');
  const origin=worldMatrix && applyPoint(inverse,{x:worldMatrix[4],y:worldMatrix[5]});
  return {matrix,origin,scaleX,scaleY,dRotDeg};
}

function changePair(value,x,y,mode) {
  const match=/^(\s*)([^\s,]+)(?:(\s*,\s*|\s+)([^\s,]+))?(\s*)$/.exec(value);
  if (!match) return null;
  const [,leading,first,delimiter,second,trailing]=match;
  const other=second??(mode==='mul'?first:'0');
  if (!decimal.test(first) || !decimal.test(other)) return null;
  const identity=mode==='mul'?1:0;
  const change=(raw,n)=>n===identity ? raw : updatedNumber(mode==='mul'?Number(raw)*n:Number(raw)+n,raw);
  const next=change(first,x), last=change(other,y);
  const needsSecond=Boolean(second)||(mode==='mul'?next!==last:Number(last)!==0);
  return leading+next+(needsSecond?(delimiter??' ')+last:'')+trailing;
}

function maskExpressions(value) {
  if (!value.includes('${')) return value;
  const {quasis}=acorn.parseExpressionAt('`'+value+'`',0,parseOptions);
  let cursor=0,masked='';
  for (const {start,end} of quasis) {
    masked+='\0'.repeat(start-1-cursor)+value.slice(start-1,end-1);
    cursor=end-1;
  }
  return masked;
}

// Fold the delta into the existing SVG operations only when operation order
// permits it. Otherwise the translator prepends the full affine matrix.
function patchTransform(value,{matrix,origin,dRotDeg,scaleX,scaleY}) {
  const scaled=scaleX!==1 || scaleY!==1;
  let next=value==='none'?'':value;
  let [ldx,ldy]=matrix.slice(4);
  if (dRotDeg || scaled) {
    const masked=maskExpressions(next);
    const ops=[...masked.matchAll(/([A-Za-z]+)\(([^()]*)\)/g)];
    if (ops.map(m=>m[0]).join('').replace(/\s/g,'')!==masked.replace(/\s/g,'')) return null;
    const order=ops.map(m=>['translate','rotate','scale'].indexOf(m[1]));
    if (order.some((rank,i)=>rank<0 || i>0 && rank<=order[i-1])) return null;
    const args=name=>ops.find(m=>m[1]===name)?.[2].trim().split(/\s*,\s*|\s+/);
    const position=args('translate'),rotation=args('rotate'),scale=args('scale');
    if (position && (position.length>2 || !position.every(v=>decimal.test(v)))) return null;
    if (rotation && (rotation.length!==1 || !decimal.test(rotation[0]) || scaleX!==scaleY)) return null;
    if (scale && scale.length>2) return null;
    if (dRotDeg && !rotation && scale && (scaleX!==scaleY ||
        scale.length===2 && (!decimal.test(scale[0]) || scale[0]!==scale[1]))) return null;
    // The authored origin may be animated. Use the measured one if supplied.
    const point=origin??{x:Number(position?.[0]??0),y:Number(position?.[1]??0)};
    const moved=applyPoint(matrix,point);
    ldx=moved.x-point.x;
    ldy=moved.y-point.y;
    if (dRotDeg) {
      const angle=updatedNumber(Number(rotation?.[0]??0)+dRotDeg,rotation?.[0]);
      const match=ops.find(m=>m[1]==='rotate');
      next=match?next.slice(0,match.index)+'rotate('+angle+')'+next.slice(match.index+match[0].length):
        (next+' rotate('+angle+')').trimStart();
    }
    if (scaled) {
      const match=/\bscale\(([^()\0]+)\)/.exec(maskExpressions(next));
      const pair=match && changePair(match[1],scaleX,scaleY,'mul');
      next=pair?next.slice(0,match.index)+'scale('+pair+')'+next.slice(match.index+match[0].length):
        (next+' scale('+changePair('1',scaleX,scaleY,'mul')+')').trimStart();
    }
  }
  if (ldx || ldy) {
    const first=/^translate\(([^()]*)\)/.exec(next);
    const pair=first && changePair(first[1],ldx,ldy,'add');
    next=pair?'translate('+pair+')'+next.slice(first[0].length):
      ('translate('+changePair('0',ldx,ldy,'add')+') '+next).trimEnd();
  }
  return next;
}

module.exports={identityMatrix,composeMatrix,multiplyMatrix,invertMatrix,applyPoint,applyVector,decomposeMatrix,localToWorld,worldToLocal,
  screenToCanvas,composeAnimatedAndManualTransform,formatPrecision,projectTransform,patchTransform};
