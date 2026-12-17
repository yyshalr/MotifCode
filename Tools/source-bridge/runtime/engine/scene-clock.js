// Included verbatim in the WebKit stage, offscreen renderer and offline review.
// No dependency on the editor, a module loader, or a project support file.
// A WebKit document can already be suspended at zero before author code
// runs. Observe explicit writes, including assignments of the existing value.
// Store only object references in the document. No timing metadata goes into
// the artwork or the project. Editor-driven writes use the original setters.
function observeSceneClocks(win) {
  const key = Symbol.for('motif.scene.clock.observation')
  if (win[key]) return win[key]
  const controlled = new WeakSet()
  const heldSVG = new WeakMap()
  const original = {}
  function observe(proto, name, field = 'value') {
    const descriptor = proto && Object.getOwnPropertyDescriptor(proto,name)
    if (!descriptor?.configurable || typeof descriptor[field] !== 'function') return
    original[name] = descriptor[field]
    const watcher = new Proxy(descriptor[field], {
      apply(fn, owner, args) {
        const result = Reflect.apply(fn,owner,args)
        heldSVG.delete(owner)
        if (name === 'unpauseAnimations') controlled.delete(owner)
        else controlled.add(owner)
        return result
      }
    })
    Object.defineProperty(proto,name,{...descriptor,[field]:watcher})
  }
  const svg = win.SVGSVGElement?.prototype
  for (const method of ['pauseAnimations','unpauseAnimations','setCurrentTime']) observe(svg,method)
  observe(win.Animation?.prototype,'currentTime','set')
  const observation = {controlled,original,heldSVG}
  Object.defineProperty(win,key,{value:observation,configurable:true})
  return observation
}
function createSceneClock(win, options = {}) {
  const {controlled,original,heldSVG} = observeSceneClocks(win)
  const doc = win.document
  const clocks = new WeakMap()
  let gsapClock
  function library(seconds) {
    const gsap = win.gsap
    if (!gsapClock && gsap?.version?.startsWith?.('3.') && gsap.globalTimeline?.getChildren) {
      const children = gsap.globalTimeline.getChildren(false, true, true)
      const child = children[0]
      if (children.length === 1 && !child.paused() && !child.scrollTrigger &&
          child.timeScale() === 1 && !child.reversed()) {
        gsapClock = child
        child.pause()
      }
    }
    if (gsapClock) gsapClock.totalTime(Math.max(0, seconds - gsapClock.delay()), true)
  }
  const containers = () => [...doc.querySelectorAll('svg')].filter(svg => svg && !svg.ownerSVGElement)
  // WebKit can resume SVG time when a native window or sheet changes
  // visibility. Reassert the editor's hold on that exact root only. An
  // explicit page clock write, including unpause, revokes it immediately.
  function restoreSVG() {
    for (const svg of containers()) {
      const hold = heldSVG.get(svg)
      if (!hold) continue
      if (!svg.animationsPaused()) original.pauseAnimations.call(svg)
      if (svg.getCurrentTime() !== hold.observed) original.setCurrentTime.call(svg,hold.seconds)
    }
  }
  const effects = () => (doc.getAnimations?.() || []).filter(a =>
    a && a.playState !== 'idle' && (!a.timeline || a.timeline === doc.timeline))
  // Freeze advancing clocks before an asynchronous renderer runs. A clock
  // already paused by the page keeps its hold time. Subsequent author seeks
  // are observable on the native object, even when a node gets replaced.
  function freeze(item, svg) {
    const now = () => svg ? item.getCurrentTime?.() : item.currentTime
    const paused = svg ? item.animationsPaused?.() : item.playState === 'paused'
    let clock = clocks.get(item)
    if (!clock) {
      // WebKit reports a new offscreen SVG as paused at zero even when its
      // timeline has never been controlled. A held nonzero SVG time is real.
      clock = {author: Boolean(paused) && (!svg || Math.abs(now() ?? 0) > .0001), now}
      clocks.set(item, clock)
    }
    if (!paused) {
      if (svg) (original.pauseAnimations ?? item.pauseAnimations)?.call(item)
      else item.pause()
    }
    if (controlled.has(item)) clock.author = true
    const current = now()
    if (Number.isFinite(clock.last) && Number.isFinite(current) && Math.abs(current - clock.last) > .0001)
      clock.author = true
    clock.last = current
    return clock
  }
  // A media fragment expresses the element's source time, not document
  // seconds. Never overwrite an author's own currentTime in a seek hook.
  const blobs = new Map()
  let videoSheet, inertVideo
  async function seekMedia(node,raw,target,m) {
    // AVFoundation cannot resolve WKURLSchemeHandler URLs. Keep the authored
    // src intact for provenance and give the native decoder the very same
    // admitted bytes via the standard MediaProvider property.
    let provider
    if (win.location?.protocol === 'motif:') {
      const url = new URL(raw,doc.baseURI)
      if (url.protocol !== 'motif:' || url.host !== win.location.host) return
      url.hash = ''
      if (!blobs.has(url.href)) {
        if (blobs.size >= 4) blobs.delete(blobs.keys().next().value)
        blobs.set(url.href,win.fetch(url.href).then(r=>{
          if (!r.ok) throw Error('媒体文件不可用')
          return r.blob()
        }))
      }
      provider = await blobs.get(url.href)
    } else if (raw.startsWith('data:')) {
      // The media fragment belongs to the timeline, not to the base64 bytes.
      const embedded = raw.slice(0,m.index)
      const match = /^data:((?:video|audio)\/[\w.+-]+);base64,/i.exec(embedded)
      if (!match) return
      if (!blobs.has(embedded)) {
        if (blobs.size >= 4) blobs.delete(blobs.keys().next().value)
        const bytes = Uint8Array.from(win.atob(embedded.slice(match[0].length)),c=>c.charCodeAt(0))
        blobs.set(embedded,new win.Blob([bytes],{type:match[1]}))
      }
      provider = blobs.get(embedded)
    }
    if (provider) node.srcObject = provider
    node.load()
    const wait = (ready, events, retry) => new Promise((resolve, reject) => {
      const timeout = win.setTimeout(() => { if (ready()) stop(); else stop('加载超时 '+node.readyState) }, 8000)
      const retryTimer = retry && win.setTimeout(() => {
        try { retry() } catch { stop('定位失败') }
      }, 1500)
      function stop(reason) {
        win.clearTimeout(timeout)
        if (retryTimer !== undefined) win.clearTimeout(retryTimer)
        for (const event of events) node.removeEventListener(event, check)
        node.removeEventListener('error', check)
        if (reason) reject(Error('媒体'+reason+' · '+raw.slice(0,100)))
        else resolve()
      }
      function check() {
        if (node.error) stop('解码失败 '+node.error.code)
        else if (ready()) stop()
      }
      for (const event of events) node.addEventListener(event, check)
      node.addEventListener('error', check)
      check()
    })
    // Seeking as soon as loadedmetadata fires can suspend WebKit with
    // readyState still at HAVE_METADATA, even after seeked. Let an auto-
    // preloaded local video decode its first picture before repositioning.
    const localVideo = provider && node.localName === 'video'
    const first = localVideo && node.preload === 'auto' ? 2 : 1
    const unchanged = time => node.isConnected && node.paused && !node.error && node.srcObject === provider &&
      node.getAttribute('src') === raw && node.currentTime === time
    // A hidden WKWebView sometimes suspends auto-preload at metadata with
    // NETWORK_IDLE and no picture. Seeking in that state can stall too.
    // Restart only this paused element's cached preload, once, within the
    // same timeout. Do not seek until a picture has actually decoded.
    const initial = node.currentTime
    function requestPicture() {
      if (node.readyState === 1 && node.networkState === 1 && !node.seeking &&
          node.preload === 'auto' && unchanged(initial)) node.load()
    }
    await wait(() => node.readyState >= first, ['loadedmetadata','loadeddata','canplay'],
      first === 2 ? requestPicture : undefined)
    if (target > node.duration + 0.0001) throw Error('媒体取源时间超过文件时长')
    const seek = Math.max(0, Math.min(target, node.duration - 0.0001))
    if (Math.abs(node.currentTime - seek) > 0.0001) node.currentTime = seek
    const ready = () => node.readyState >= 2 && !node.seeking && Math.abs(node.currentTime - seek) < 0.04
    // A newly created player can also drop a seek. Retry once within the
    // same deadline, only if the author has not replaced or retimed it.
    const pending = node.currentTime
    function retry() {
      if (unchanged(pending) && !ready()) node.currentTime = seek
    }
    await wait(ready, ['seeked','loadeddata','canplay','timeupdate'], localVideo && !ready() ? retry : undefined)
    return seek
  }

  async function mediaFrame(node) {
    const raw = node.getAttribute?.('src')
    const m = raw?.match(/#t=(?:npt:)?([0-9.eE+-]+)$/)
    if (!m || !Number.isFinite(+m[1]) || +m[1] < 0) return
    const parent = node.parentElement
    const container = node.localName === 'video' && parent?.localName === 'div' ? parent.parentElement : parent
    if (container?.localName !== 'foreignObject' || parent.childElementCount !== 1 ||
        node.hasAttribute('autoplay') || !node.hasAttribute('playsinline')) return
    if (node.localName === 'video' && (parent === container || container.childElementCount !== 1)) return
    const target = +m[1]
    node.pause()
    const nativeVideo = node.localName === 'video' && win.location?.protocol === 'motif:'
    // The isolated renderer gets the actual picture from AVFoundation.
    // Skipping seekMedia alone still lets preload start a WebKit decoder
    // for every sample, starving the live stage after a two-video move.
    // A trackless provider takes precedence over src without opening a
    // device or changing any attribute used by the cascade or tracer.
    const pictureOnly = nativeVideo && options.offscreen
    if (pictureOnly && node.srcObject == null && typeof win.MediaStream === 'function') {
      inertVideo ??= new win.MediaStream()
      node.srcObject = inertVideo
    }
    const seek = pictureOnly ? target : await seekMedia(node,raw,target,m)
    // A hardware-backed video layer does not appear in WebKit snapshots.
    // Use the decoded picture at this exact source time without replacing
    // the element, its authored style, or any DOM identity.
    if (nativeVideo && Number.isFinite(seek)) {
      const source = new URL(raw,doc.baseURI)
      source.hash = ''
      source.searchParams.set('_frame',seek)
      const response = await win.fetch(source.href,{headers:{Accept:'image/png'}})
      if (!response.ok) throw Error('视频帧读取失败')
      const blob = await response.blob()
      const picture = await new Promise((resolve,reject)=>{
        const reader = new win.FileReader()
        reader.onload = () => resolve(reader.result)
        reader.onerror = () => reject(reader.error)
        reader.readAsDataURL(blob)
      })
      if (!videoSheet) {
        videoSheet = new win.CSSStyleSheet()
        doc.adoptedStyleSheets = [...doc.adoptedStyleSheets, videoSheet]
      }
      const image = new win.Image()
      image.src = picture
      await image.decode()
      const selector = 'video[src="'+win.CSS.escape(raw)+'"]'
      videoSheet.insertRule('foreignObject>div:only-child:has(> '+selector+':only-child) { background: center / contain no-repeat url("'+picture+'") !important; }')
      videoSheet.insertRule('foreignObject>div:only-child>'+selector+':only-child { opacity:0!important }')
    }
  }

  async function drive(seconds, render) {
    if (!render) restoreSVG()
    const api = win.animationReview ?? win.motionReview
    const authored = !render && (win.animationReview?.seekTime || win.__seek || win.motionReview?.seek || api?.seek)
    if (authored) {
      for (const svg of containers()) freeze(svg,true)
      for (const animation of effects()) freeze(animation,false)
    }
    if (render) {
      videoSheet?.replaceSync('')
      await render(seconds)
      await Promise.all([...doc.querySelectorAll('video[src],audio[src]')].map(mediaFrame))
    }
    else if (typeof win.animationReview?.seekTime === 'function') await win.animationReview.seekTime(seconds)
    else if (typeof win.__seek === 'function') await win.__seek(seconds)
    else if (typeof win.motionReview?.seek === 'function') await win.motionReview.seek(seconds)
    else if (typeof api?.seek === 'function') {
      const fps = api.meta?.fps ?? options.sourceFps ?? 24
      const frames = api.meta?.frameCount ?? options.sourceFrames ?? Infinity
      await api.seek(Math.min(frames-1, Math.round(seconds*fps)))
    } else library(seconds)
    for (const svg of containers()) {
      const clock = freeze(svg,true)
      if (clock.author) continue
      ;(original.setCurrentTime ?? svg.setCurrentTime)?.call(svg,seconds)
      clock.last = clock.now()
      if (original.pauseAnimations && original.unpauseAnimations && original.setCurrentTime &&
          Number.isFinite(clock.last)) heldSVG.set(svg,{seconds,observed:clock.last})
    }
    for (const effect of effects()) {
      const clock = freeze(effect,false)
      const rate = effect.playbackRate ?? 1
      if (clock.author || !rate || !Number.isFinite(rate)) continue
      const end = rate < 0 ? effect.effect?.getComputedTiming?.().endTime : 0
      if (!Number.isFinite(end)) continue
      const time = end + seconds*1000*rate
      if (original.currentTime) original.currentTime.call(effect,time)
      else effect.currentTime = time
      clock.last = clock.now()
    }
  }
  drive.restoreSVG = restoreSVG
  return drive
}
