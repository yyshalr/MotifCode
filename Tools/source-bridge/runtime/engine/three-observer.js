// Installed in the editor's WebKit document only for a verified Three
// program. Never change the author's prototypes, rendering loop or camera.
(() => {
  const key=Symbol.for('motif.scene.three');
  const origins=new WeakMap(), ids=new WeakMap(), clocks=new WeakMap(), actions=new WeakMap(), counts=new Map();
  const libraries=new WeakMap();
  const frames=new Map(), handles=new Map(), mixes=new Set();
  const documentID=crypto.getRandomValues(new Uint32Array(4)).join('-');
  let counter=0, cycle=0, serial=0;
  function token(object) {
    if (!object) return null;
    if (!ids.has(object)) ids.set(object,'three-'+documentID+'-'+(++counter));
    return ids.get(object);
  }
  function mark(site,value,library,gltf=false) {
    if (!value || typeof value!=='object') return value;
    if (library) libraries.set(value,library);
    counts.set(site,(counts.get(site)??0)+1);
    origins.set(value,site);
    if (gltf) {
      try {
        const {scene,parser}=value;
        if (scene?.isObject3D && parser?.associations) {
          origins.set(scene,site);
          scene.traverse(object=>{
            const source=parser.associations.get(object);
            if (object!==scene && source && Number.isSafeInteger(source.nodes)) {
              origins.set(object,site+'#nodes/'+source.nodes);
            }
          });
        }
      } catch { /* Keep the loaded object intact without inferred member ids. */ }
    }
    return value;
  }
  function action(value) {
    // clipAction returns null when a requested clip name is missing.
    try {
      const mixer=value?.getMixer?.();
      if (mixer) {
        if (!actions.has(mixer)) actions.set(mixer,new Set());
        actions.get(mixer).add(value);
      }
    } catch { /* A custom action offers no native clock evidence. */ }
    return value;
  }
  function tracks(mixer) {
    const effects=[];
    for (const action of actions.get(mixer)??[]) {
      if (!action.isRunning() || !action.enabled || !action.getEffectiveWeight()) continue;
      const clip=action.getClip();
      for (const track of clip.tracks) {
        if (!originOf(track) || track.times.length>4096 || track.values.length>16384) continue;
        effects.push({clip:originOf(clip),source:originOf(track),name:track.name,time:action.time,
          duration:clip.duration,mode:action.loop,blend:action.blendMode,weight:action.getEffectiveWeight(),
          speed:action.getEffectiveTimeScale(),interp:track.getInterpolation(),
          // Optional, read-only evidence for the native smooth curve. It
          // does not authorize either a property write or a seek.
          endingStart:action._interpolantSettings?.endingStart,endingEnd:action._interpolantSettings?.endingEnd,
          times:Array.from(track.times),values:Array.from(track.values)});
      }
    }
    return effects;
  }
  function clock(method,site,mixer,time) {
    const result=mixer[method](time);
    let current;
    try { current=mixer.time; } catch { return result; }
    if (Number.isFinite(current)) {
      clocks.set(mixer,{method,site,time:current,input:time});
      if (mixes.size>256) mixes.clear();
      mixes.add(mixer);
    }
    return result;
  }
  function originOf(object) {
    const site=origins.get(object);
    return site && counts.get(site.split('#')[0])===1 ? site : null;
  }
  function sample(pass) {
    const {renderer,scene,camera}=pass;
    const objects=[], visited=new Set();
    const visit=(o,parent)=>{
      if (!o?.isObject3D || visited.has(o)) return;
      visited.add(o);
      const material=o.material?.isMaterial ? o.material : null;
      const values={};
      for (const component of ['position','rotation','scale'])
        for (const axis of ['x','y','z']) values[component+'.'+axis]=o[component][axis];
      for (const p of ['fov','zoom','aspect','near','far','left','right','top','bottom','intensity','distance','decay','angle','penumbra'])
        if (Number.isFinite(o[p])) values[p]=o[p];
      if (o.color?.isColor) values.color=o.color.getHex();
      if (material) {
        for (const p of ['roughness','metalness','opacity','emissiveIntensity','shininess'])
          if (Number.isFinite(material[p])) values['material.'+p]=material[p];
        for (const p of ['color','emissive'])
          if (material[p]?.isColor) values['material.'+p]=material[p].getHex();
      }
      const mixers=[];
      for (const mix of mixes) {
        if (mix.getRoot?.()!==o) continue;
        const state=clocks.get(mix);
        mixers.push({...state,source:originOf(mix),scale:mix.timeScale,tracks:tracks(mix)});
      }
      const item={
        token:token(o),source:originOf(o),parent,kind:o.type,label:o.name||'',visible:o.visible,
        camera:o===camera,projection:o.isCamera?o.projectionMatrix.toArray():undefined,
        matrix:o.matrix.toArray(),world:o.matrixWorld.toArray(),quaternion:o.quaternion.toArray(),
        order:o.rotation.order,values,material:token(material),materialKind:material?.type,
        materialSource:originOf(material),texture:originOf(material?.map),
        textureSize:material?.map?.image?[material.map.image.width,material.map.image.height]:undefined,
        geometry:o.geometry?.type,vertices:o.geometry?.attributes?.position?.count,mixers
      };
      objects.push(item);
      for (const child of o.children) visit(child,item.token);
    };
    visit(scene,null);
    visit(camera,token(scene));
    const v=renderer.getContext();
    const viewport=Array.from(v.getParameter(v.VIEWPORT));
    const scissor=v.isEnabled(v.SCISSOR_TEST)?Array.from(v.getParameter(v.SCISSOR_BOX)):null;
    return {objects,viewport,scissor,width:v.drawingBufferWidth,height:v.drawingBufferHeight,
      camera:token(camera),scene:token(scene),renderer:originOf(renderer),consumption:pass.site};
  }
  function present(site,renderer,scene,camera) {
    const result=renderer.render(scene,camera);
    let canvas;
    try {
      canvas=renderer.domElement;
      if (!canvas || renderer.getRenderTarget?.()!=null) return result;
      const previous=frames.get(canvas);
      const pass={renderer,scene,camera,site,canvas,cycle,serial:++serial};
      if (previous?.cycle===cycle && (previous.scene!==scene || previous.camera!==camera || previous.site!==site))
        pass.reason='此画布同时使用多个渲染通道，已保留合成预览';
      else if (!renderer.isWebGLRenderer || !scene?.isScene || !camera?.isCamera || camera.isArrayCamera ||
          (!camera.isPerspectiveCamera && !camera.isOrthographicCamera) || renderer.xr?.isPresenting)
        pass.reason='没有唯一可复现的作品摄影机，已保留合成预览';
      else {
        pass.frame=sample(pass);
        if (!originOf(scene) || !originOf(camera)) pass.reason='无法确定实际场景或摄影机的独立来源';
      }
      if (previous?.reason && previous.cycle===cycle) pass.reason=previous.reason;
      frames.set(canvas,pass);
    } catch {
      if (canvas) frames.delete(canvas);
    }
    return result;
  }
  function read(canvasToken) {
    const result=[];
    handles.clear();
    for (const [canvas,pass] of frames) {
      if (!canvas.isConnected) { frames.delete(canvas); continue; }
      const current=canvasToken(canvas);
      let reason=pass.reason;
      try {
        if (pass.frame && JSON.stringify(sample(pass))!==JSON.stringify(pass.frame))
          reason='场景在渲染后已变化，请重新求值';
      } catch { reason='无法核对实际场景'; }
      const item={...pass.frame,serial:pass.serial,canvas:current,reason};
      if (!reason && pass.frame) for (const object of pass.frame.objects) handles.set(object.token,pass);
      result.push(item);
    }
    return result;
  }
  function raycast(canvas,cx,cy,view) {
    const pass=frames.get(canvas);
    if (!pass?.frame || pass.reason) return [];
    try {
      const T=libraries.get(pass.renderer)??libraries.get(pass.scene);
      const rect=canvas.getBoundingClientRect(), {width,height,viewport,scissor}=pass.frame;
      const x=(cx-rect.left)*width/rect.width, y=(rect.bottom-cy)*height/rect.height;
      for (const bounds of [viewport,scissor]) if (bounds &&
        (x<bounds[0] || y<bounds[1] || x>=bounds[0]+bounds[2] || y>=bounds[1]+bounds[3])) return [];
      const camera=view?cameraFor(T,pass,view):pass.camera;
      const ray=new T.Raycaster();
      ray.layers.mask=camera.layers.mask;
      ray.setFromCamera(new T.Vector2(2*(x-viewport[0])/viewport[2]-1,2*(y-viewport[1])/viewport[3]-1),camera);
      const objects=[];
      pass.scene.traverseVisible(o=>{
        if (pass.excluded?.has(token(o))) return;
        if ((o.isMesh || o.isPoints || o.isLine || o.isSprite) && o.material?.visible!==false &&
            Object.getPrototypeOf(o)?.raycast===T[o.type]?.prototype.raycast && !Object.hasOwn(o,'raycast')) objects.push(o);
      });
      return [...new Set(ray.intersectObjects(objects,false).map(hit=>token(hit.object)))];
    } catch { return []; }
  }

  function cameraFor(T,pass,view) {
    // The independent pose is seeded once from the full presented world
    // matrix and projection, including lens shift and asymmetric frusta.
    const camera=view.orthographic?new T.OrthographicCamera():new T.PerspectiveCamera();
    const pose=new T.Matrix4().fromArray(view.world);
    pose.decompose(camera.position,camera.quaternion,camera.scale);
    const {yaw,pitch,panX,panY,zoom}=view.navigation;
    const radius=Math.max(.001,view.distance);
    const center=new T.Vector3(panX*radius,panY*radius,-radius).applyQuaternion(camera.quaternion).add(camera.position);
    camera.quaternion.multiply(new T.Quaternion().setFromEuler(new T.Euler(pitch,yaw,0,'YXZ')));
    const distance=view.orthographic ? radius : radius*Math.exp(-zoom);
    camera.position.copy(center).add(new T.Vector3(0,0,distance).applyQuaternion(camera.quaternion));
    camera.near=view.near;
    camera.far=view.far;
    camera.layers.mask=pass.camera.layers.mask;
    camera.updateMatrixWorld(true);
    camera.projectionMatrix.fromArray(view.projection);
    if (view.orthographic) {
      camera.projectionMatrix.elements[0]*=Math.exp(zoom);
      camera.projectionMatrix.elements[5]*=Math.exp(zoom);
    }
    camera.projectionMatrixInverse.copy(camera.projectionMatrix).invert();
    return camera;
  }
  // Reuse the author's render backend. A temporary render target and an
  // independent scene graph keep helpers and the editor camera out of the
  // real framebuffer, export, renderer loop and authored hierarchy.
  function observe(view) {
    const pass=handles.get(view.camera);
    if (!pass || pass.frame.camera!==view.camera || pass.serial!==view.serial ||
        frames.get(pass.canvas)!==pass || JSON.stringify(sample(pass))!==JSON.stringify(pass.frame))
      throw Error('当前作品已变化，请等待新画面');
    const {renderer,scene}=pass;
    const T=libraries.get(renderer)??libraries.get(scene);
    if (!T?.WebGLRenderTarget || !T?.Matrix4 || renderer.getRenderTarget()!=null)
      throw Error('无法建立隔离的三维视角，保留作品画面');
    const world=new T.Scene();
    world.background=scene.background;
    world.environment=scene.environment;
    world.fog=scene.fog;
    const materials=new Set();
    function copy(source,parent) {
      for (const item of source.children) {
        if (!item.visible || item.isCamera || pass.excluded?.has(token(item))) continue;
        const cls=T[item.type];
        if (!cls || item.constructor!==cls || item.clone!==cls.prototype.clone || item.isSkinnedMesh ||
            item.isLOD || item.isBatchedMesh || item.isInstancedMesh || item.material?.isShaderMaterial ||
            Array.isArray(item.material) || ['onBeforeRender','onAfterRender'].some(name=>Object.hasOwn(item,name)))
          throw Error('包含自定义绘制或变形，保留作品摄影机');
        const replica=item.clone(false);
        if (item.material) {
          if (item.material.constructor!==T[item.material.type]) throw Error('无法隔离自定义材质');
          replica.material=item.material.clone();
          materials.add(replica.material);
        }
        replica.matrix.copy(item.matrix);
        replica.matrixAutoUpdate=false;
        parent.add(replica);
        copy(item,replica);
      }
    }
    const frame=pass.frame, scale=Math.min(1,960/frame.width,720/frame.height);
    const width=Math.max(1,Math.round(frame.width*scale)),height=Math.max(1,Math.round(frame.height*scale));
    const target=new T.WebGLRenderTarget(width,height,{colorSpace:renderer.outputColorSpace,depthBuffer:true});
    const region=rect=>rect.map(x=>Math.round(x*scale));
    target.viewport.set(...region(frame.viewport));
    if (frame.scissor) {
      target.scissor.set(...region(frame.scissor));
      target.scissorTest=true;
    }
    const previous={...renderer.info.render}, previousClear=renderer.autoClear;
    try {
      world.matrixAutoUpdate=false;
      world.matrix.copy(scene.matrixWorld);
      copy(scene,world);
      const camera=cameraFor(T,pass,view);
      renderer.setRenderTarget(target);
      renderer.autoClear=true;
      renderer.render(world,camera);
      const data=new Uint8Array(width*height*4);
      renderer.readRenderTargetPixels(target,0,0,width,height,data);
      const canvas=document.createElement('canvas');
      canvas.width=width; canvas.height=height;
      const context=canvas.getContext('2d');
      const pixels=context.createImageData(width,height);
      for (let y=0;y<height;y++) {
        const at=4*width*(height-1-y);
        pixels.data.set(data.subarray(at,at+width*4),y*width*4);
      }
      context.putImageData(pixels,0,0);
      return canvas.toDataURL('image/png').split(',')[1];
    } finally {
      renderer.setRenderTarget(null);
      renderer.autoClear=previousClear;
      Object.assign(renderer.info.render,previous);
      target.dispose();
      for (const material of materials) material.dispose();
    }
  }
  // Hide/solo is a monitor preference. Project object visibility, the
  // original WebGL canvas and the authored camera remain untouched.
  const masks=[];
  function clearIsolation() {
    for (const element of masks) element.remove();
    masks.length=0;
  }
  function isolate(plan) {
    clearIsolation();
    const images=[], hidden=new Set(plan?.hiddenTokens), solo=new Set(plan?.soloTokens);
    for (const pass of frames.values()) {
      pass.excluded=null;
      const frame=pass.frame;
      if (!frame || pass.reason || !pass.canvas.isConnected || !plan) continue;
      const objects=frame.objects, focus=objects.find(o=>solo.has(o.token));
      if (!focus && !objects.some(o=>hidden.has(o.token))) continue;
      const parents=new Set();
      for (let here=focus;here;here=objects.find(o=>o.token===here.parent)) parents.add(here.token);
      const keep=new Set(), excluded=new Set();
      for (const obj of objects) {
        if (obj===focus || keep.has(obj.parent)) keep.add(obj.token);
        if (hidden.has(obj.token) || excluded.has(obj.parent) ||
            (focus && !parents.has(obj.token) && !keep.has(obj.token) && !obj.kind.endsWith('Light')))
          excluded.add(obj.token);
      }
      const camera=objects.find(o=>o.token===frame.camera);
      if (!camera || !excluded.size) continue;
      pass.excluded=excluded;
      try {
        const data=observe({camera:frame.camera,serial:pass.serial,world:camera.world,projection:camera.projection,
          orthographic:camera.kind==='OrthographicCamera',navigation:{pitch:0,yaw:0,zoom:0,panX:0,panY:0},
          near:camera.values.near,far:camera.values.far,distance:1});
        const tag='preview-'+documentID+'-'+masks.length;
        const group=document.createElementNS('http://www.w3.org/2000/svg','svg');
        // WebKit paints a WebGL canvas over CSS content. A view-only
        // filter substitutes the isolated pixels at the exact paint site,
        // leaving transforms, DOM sibling order and canvas storage intact.
        const filter=document.createElementNS(group.namespaceURI,'filter');
        const image=document.createElementNS(group.namespaceURI,'feImage');
        for (const [key,value] of Object.entries({id:tag,x:0,y:0,width:1,height:1}))
          filter.setAttribute(key,value);
        for (const [key,value] of Object.entries({width:'100%',height:'100%',preserveAspectRatio:'none',
            href:'data:image/png;base64,'+data})) image.setAttribute(key,value);
        filter.append(image);
        group.append(filter);
        (document.head??document.documentElement).append(group);
        masks.push(group);
        images.push({canvas:pass.canvas,tag});
      } catch (error) {
        pass.excluded=null;
        throw error;
      }
    }
    return images;
  }
  function visible(id) {
    const pass=handles.get(id);
    if (!pass || pass.excluded?.has(id)) return false;
    const objects=pass.frame.objects;
    for (let item=objects.find(o=>o.token===id); item; item=objects.find(o=>o.token===item.parent))
      if (!item.visible) return false;
    const style=getComputedStyle(pass.canvas);
    return style.visibility!=='hidden' && style.display!=='none' && style.opacity!=='0';
  }
  Object.defineProperty(window,key,{value:Object.freeze({
    mark,action,clock,present,observe,raycast,isolate,visible,begin(){clearIsolation();cycle++},read,
    canvasFor(view) { return handles.get(view.camera)?.canvas; },
    container(id) { return handles.get(id)?.canvas; },
    valid(id) {
      const pass=handles.get(id);
      if (!pass || frames.get(pass.canvas)!==pass || !pass.canvas.isConnected) return false;
      try { return JSON.stringify(sample(pass))===JSON.stringify(pass.frame); } catch { return false; }
    }
  })});
})();
