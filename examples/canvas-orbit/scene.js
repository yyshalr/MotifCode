'use strict';

const shalrMotion = {
  version: 1,
  parameters: {
    orbitRadius: {type: 'number', unit: 'px', min: 24, max: 94, value: 58, targets: ['orbit']}
  }
};
const stage = document.getElementById('orbit');
const ctx = stage.getContext('2d');
const meta = {width: stage.width, height: stage.height, fps: 24, frameCount: 48};
let frame = 0, playing = false, external = false, request;

function draw(index) {
  const radius = shalrMotion.parameters.orbitRadius.value;
  const angle = index * 2 * Math.PI / meta.frameCount;
  ctx.fillStyle = '#f2edfa';
  ctx.fillRect(0, 0, stage.width, stage.height);
  ctx.save();
  ctx.translate(120, 70);
  ctx.rotate(-0.27);
  ctx.beginPath();
  ctx.ellipse(0, 0, radius, radius * 0.34, 0, 0, Math.PI * 2);
  ctx.strokeStyle = '#b6a4d8';
  ctx.stroke();
  function disk(x, y, size, color) {
    ctx.beginPath();
    ctx.arc(x, y, size, 0, Math.PI * 2);
    ctx.fillStyle = color;
    ctx.fill();
  }
  disk(0, 0, 21, '#7b68a7');
  disk(radius * Math.cos(angle), radius * 0.34 * Math.sin(angle), 5, '#bd794b');
  ctx.restore();
  frame = index;
}

function pause() {
  cancelAnimationFrame(request);
  playing = external = false;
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
  const origin = performance.now() - frame * 1000 / meta.fps;
  function tick(now) {
    draw(Math.max(0, Math.floor((now - origin) * meta.fps / 1000)) % meta.frameCount);
    request = requestAnimationFrame(tick);
  }
  request = requestAnimationFrame(tick);
}
draw(0);
window.animationReview = {
  stage, meta, seek, play, pause, ready: Promise.resolve(),
  get frame() { return frame; }, get playing() { return playing; }
};
document.getElementById('play').onclick = () => play();
document.getElementById('pause').onclick = pause;
