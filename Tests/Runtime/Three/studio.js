import * as THREE from './lib/three.module.min.js';

const glass = document.getElementById("glass");
const renderer = new THREE.WebGLRenderer({canvas:glass, alpha:true, antialias:true});
renderer.setSize(640,360,false);
const orbit = new THREE.Scene();
const rig = new THREE.Group();
rig.position.set(0.5, 0, 0);
orbit.add(rig);
const lens = new THREE.PerspectiveCamera(40,16/9,0.25,100);
lens.position.set(1, 1.25, 8);
lens.lookAt(0, 0.5, 0);
const key = new THREE.DirectionalLight(0xfff9cb, 3);
key.position.set(3,5,4);
orbit.add(key);
const ambient = new THREE.AmbientLight(0xffffff,0.8);
orbit.add(ambient);
const enamel = new THREE.MeshStandardMaterial({color:0xff8938,roughness:0.4,metalness:0.15});
const ceramic = new THREE.MeshStandardMaterial({color:0x5bcaed,roughness:0.2});
const shape = new THREE.BoxGeometry(1.8,1.8,1.8);
const sun = new THREE.Mesh(shape, enamel);
sun.position.set(-1.75,0.25,0.25);
sun.scale.set(1,1.1,1);
sun.name = "Quartz";
rig.add(sun);
const moon = new THREE.Mesh(shape,ceramic);
moon.position.set(0.95,0.3,-0.1);
moon.name = "Quartz";
rig.add(moon);
const fleck = new THREE.Mesh(new THREE.SphereGeometry(0.24),ceramic);
fleck.position.set(0,1.88,0);
orbit.add(fleck);

const turn = new THREE.NumberKeyframeTrack(".rotation[y]", [0,1.5,3], [0,0.75,2.5], THREE.InterpolateSmooth);
const flight = new THREE.AnimationClip("Turn", 3, [turn]);
const mixer = new THREE.AnimationMixer(sun);
const action = mixer.clipAction(flight);
action.play();

const night = new THREE.Scene();
const flat = new THREE.OrthographicCamera(-4,4,2.25,-2.25,0.01,50);
flat.position.set(0,0,10);
const disk = new THREE.Mesh(new THREE.CircleGeometry(1.25,48), new THREE.MeshBasicMaterial({color:0xd46391}));
night.add(disk);
function draw(time) {
  mixer.setTime((time - 0.25) * 1.5);
  moon.rotation.x = time / 2;
  if (time < 7) renderer.render(orbit,lens);
  else renderer.render(night,flat);
}
window.__seek = draw;
window.animationReview = { meta:{duration:10} };
draw(0);
