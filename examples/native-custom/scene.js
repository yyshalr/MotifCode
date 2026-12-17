'use strict';

const shalrMotion = {
  version: 1,
  parameters: {
    travel: { type: 'number', unit: 'px', min: 0, max: 120, value: 40, targets: ['orb'] }
  }
};

const meta = { fps: 24, frameCount: 48, width: 240, height: 120 };
const stage = document.querySelector('[data-stage]');
const orb = document.getElementById('orb');
let frame = 0;
let playing = false;
let external = false;
let request = 0;

function draw(index) {
  frame = index;
  orb.setAttribute('cx', 80 + shalrMotion.parameters.travel.value * frame / (meta.frameCount - 1));
  for (const animation of document.getAnimations()) {
    animation.pause();
    animation.currentTime = frame * 1000 / meta.fps;
  }
}

function pause() {
  cancelAnimationFrame(request);
  playing = false;
  external = false;
}

function seek(index) {
  if (!Number.isInteger(index)) throw new TypeError('Integer frame required');
  if (!external) pause();
  draw(Math.max(0, Math.min(index, meta.frameCount - 1)));
}

function play(options = {}) {
  pause();
  playing = true;
  external = options.clock === 'external';
  if (external) return;
  if (frame === meta.frameCount - 1) draw(0);
  const origin = performance.now() - frame * 1000 / meta.fps;
  function tick(now) {
    const index = Math.min(meta.frameCount - 1, Math.max(0, Math.floor((now - origin) * meta.fps / 1000)));
    draw(index);
    if (index === meta.frameCount - 1) pause();
    else request = requestAnimationFrame(tick);
  }
  request = requestAnimationFrame(tick);
}

window.animationReview = {
  stage, meta, seek, play, pause,
  ready: document.fonts.ready.then(() => draw(0)),
  get frame() { return frame; },
  get playing() { return playing; }
};
document.getElementById('play').onclick = () => play();
document.getElementById('pause').onclick = pause;
