'use strict';
const stage = document.getElementById('Stage');
const meta = {fps:30,frameCount:120,width:960,height:540};
let frame=0, playing=false, external=false, request=0;
function draw(index) {
  frame=index;
  for (const animation of stage.getAnimations({subtree:true})) {
    animation.pause();
    animation.currentTime=1000*frame/meta.fps;
  }
}
function pause(){cancelAnimationFrame(request);playing=false;external=false;}
function seek(index){
  if(!Number.isInteger(index)||index<0||index>=meta.frameCount)throw RangeError('Frame outside scene');
  if(!external)pause();
  draw(index);
}
function play(options={}){
  pause();playing=true;external=options.clock==='external';
  if(external)return;
  if(frame===meta.frameCount-1)draw(0);
  const start=performance.now()-1000*frame/meta.fps;
  function tick(now){draw(Math.min(meta.frameCount-1,Math.floor((now-start)*meta.fps/1000)));
    if(frame===meta.frameCount-1)pause();else request=requestAnimationFrame(tick);}
  request=requestAnimationFrame(tick);
}
window.animationReview={stage,meta,seek,play,pause,ready:document.fonts.ready.then(()=>draw(0)),
  get frame(){return frame;},get playing(){return playing;}};
