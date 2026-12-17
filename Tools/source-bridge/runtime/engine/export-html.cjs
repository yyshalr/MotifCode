'use strict'
const fs = require('node:fs/promises')
const path = require('node:path')
const {randomUUID,createHash} = require('node:crypto')
const parse5 = require('parse5')
const {mime} = require('../poc/resources.cjs')
const {parseScript,localReference,resourceBase,markupText,markupReferences,cssReferences,componentFrames} = require('./source-scope.cjs')
const {sourceIndex,fieldName} = require('./source-graph.cjs')

const marker = '/* MOTION_REVIEW_ANIMATION */'
const fail = (code,message) => Object.assign(Error(message),{code})
const ext = file => path.extname(file).toLowerCase()
const encodePath = file => file.split('/').map(encodeURIComponent).join('/')
const literal = value => JSON.stringify(value).replaceAll('<','\\u003c')
const sourceText = value => Buffer.isBuffer(value) ? value.toString('utf8') : value
const assetPath = name => typeof name==='string' && !/[\\\0]/.test(name) &&
  name.split('/').every(part=>part && part!=='.' && part!=='..')
const isLocal = ref => ref && !ref.startsWith('#') && !ref.startsWith('//') && !/^[a-z][\w+.-]*:/i.test(ref)
const isExternal = ref => ref.startsWith('//') || /^(?:https?|ftp|file|shalr):/i.test(ref)
const dataURL = (name,bytes) => 'data:' + (mime[ext(name)] ?? 'application/octet-stream') + ';base64,' + bytes.toString('base64')
const stylesheetText = value => value.replace(/<\/style(?=[\s>\/])/gi,'<\\/style')
const audioExtension = /\.(?:aac|flac|m4a|mp3|ogg|opus|wav)$/i
const textNode = (parentNode,value) => ({nodeName:'#text',value,parentNode})

// file:// and srcdoc cannot reliably fetch sibling files under the review CSP.
// Only embed local resources actually referenced by fetch. Unknown URLs still
// use the browser's own CSP and are reported during packaging.
function installSnapshotFetch(entry, table) {
  const native = window.fetch.bind(window)
  const local = new Map(table)
  const base = new URL(entry, 'https://source.invalid/')
  // A URL constructed with import.meta.url is rebased for images as well
  // as fetch. Recognize those rebased addresses without making a file: request.
  const aliases = new Map()
  for (const [name,[type,encoded,url]] of local) {
    const address = url ? new URL(url,document.baseURI).href : 'data:'+type+';base64,'+encoded
    aliases.set(address,name)
  }
  window.fetch = async function(input, init) {
    const raw = input instanceof Request ? input.url : String(input)
    const method = (init?.method ?? input?.method ?? 'GET').toUpperCase()
    let key
    try {
      const url = new URL(raw,base)
      if (url.origin===base.origin) key = decodeURIComponent(url.pathname.slice(1))
      else if (url.protocol==='file:') {
        const dir = new URL('.',document.baseURI).pathname
        if (url.pathname.startsWith(dir))
          key = decodeURIComponent(new URL(url.pathname.slice(dir.length),base).pathname.slice(1))
      }
    } catch {}
    const item = local.get(aliases.get(raw) ?? key)
    if (!item || !['GET','HEAD'].includes(method)) return native(input,init)
    const signal = init?.signal ?? input?.signal
    signal?.throwIfAborted()
    const [type,encoded] = item
    const bytes = Uint8Array.from(atob(encoded), c=>c.charCodeAt(0))
    return new Response(method==='HEAD'?null:bytes, {headers:{'Content-Type':type,'Content-Length':String(bytes.length)}})
  }
}

function installModuleMap(modules) {
  const imports = Object.fromEntries(modules.map(([name,mime,source]) => [
    name, URL.createObjectURL(new Blob([source],{type:mime}))
  ]))
  const map = document.createElement('script')
  map.type = 'importmap'
  map.textContent = JSON.stringify({imports})
  document.head.append(map)
}

function reviewEntries(list,kind,fps,titles) {
  return (Array.isArray(list) ? list : []).flatMap((item,index) => {
    if (!item) return []
    const id = item.id ?? item.mode ?? String(index + 1).padStart(2,'0')
    const start = item.start ?? item.startSeconds ?? item.inTime ?? (item.inFrame / fps)
    if (!Number.isFinite(start)) return []
    const name = item.name ?? item.title ?? item.label ?? titles?.[id] ?? id
    if (kind!=='cue') return [{id,name,start}]
    const end = item.end ?? item.endSeconds ?? item.outTime ?? (item.outFrame / fps)
    return Number.isFinite(end) ? [{id,start,end,text:item.text ?? item.label ?? name}] : []
  }).sort((a,b)=>a.start-b.start)
}

// Runs inside the exported document. Only the artwork iframe owns the scene clock.
function reviewClock(win, scene, options, resources) {
  const doc = win.document
  const target = doc.getElementById('stage')
  const drive = createSceneClock(win,options)
  async function render(seconds) {
    if (typeof scene.frameSVG === 'function') {
      const svg = await scene.frameSVG(seconds)
      if (typeof svg !== 'string') throw TypeError('frameSVG must return SVG markup')
      const template = doc.createElement('template')
      template.innerHTML = svg
      const root = template.content.firstElementChild
      if (!(root instanceof win.SVGSVGElement)) throw Error('frameSVG must return an SVG root')
      // Resolve artwork before inserting it, so WebKit never starts a fetch for an old path.
      const component = node => {
        if (node.localName !== 'iframe' || !node.hasAttribute('sandbox')) return
        const src = node.getAttribute('src')
        const key = src ? new URL(src,'https://source.invalid/').pathname.slice(1) : node.getAttribute('srcdoc')
        const page = options.components?.[src ? decodeURIComponent(key) : key]
        if (typeof page==='string') {
          node.removeAttribute('src')
          node.srcdoc = page
        }
      }
      const href = ref => {
        if (!ref || /^(?:#|\/\/|[a-z][\w+.-]*:)/i.test(ref)) return ref
        try {
          const url = new URL(ref,'https://source.invalid/')
          const key = decodeURIComponent(url.pathname.slice(1))
          if (url.origin==='https://source.invalid' && Object.hasOwn(resources,key)) return resources[key]+url.hash
        } catch {}
        return ref
      }
      const css = text => text.replace(/\/\*[\s\S]*?\*\/|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|url\(\s*(?:"([^"]*)"|'([^']*)'|([^\s)]+))\s*\)/gi,(all,a,b,c)=>{
        const ref = a ?? b ?? c
        if (ref==null) return all
        const url = href(ref)
        return url===ref ? all : 'url('+JSON.stringify(url)+')'
      })
      for (const el of [root, ...root.querySelectorAll('*')]) {
        component(el)
        if (el.localName==='audio' && options.ignoreAudioElements) el.removeAttribute('src')
        for (const attr of el.attributes) {
          if (attr.localName==='href' || attr.localName==='src') attr.value = href(attr.value)
          else if (/url\(/i.test(attr.value)) attr.value = css(attr.value)
        }
        if (el.localName==='style') el.textContent = css(el.textContent)
      }
      target.replaceChildren(root)
    }
  }
  const frame = typeof scene.frameSVG === 'function' ? render : undefined
  let pending = Promise.resolve()
  return seconds => {
    if (!Number.isFinite(seconds) || seconds<0) throw RangeError('Invalid review time')
    pending = pending.catch(()=>{}).then(()=>drive(seconds,frame))
    return pending
  }
}

async function reviewDocument(options, source, resources) {
  const stage = document.getElementById('stage')
  const frame = document.createElement('iframe')
  frame.title = options.title ?? options.fallbackTitle
  frame.tabIndex = -1
  frame.style.width = options.width + 'px'
  frame.style.height = options.height + 'px'
  // Both plain documents and module entry points inherit the offline CSP via srcdoc.
  await new Promise(resolve=>{
    frame.addEventListener('load',resolve,{once:true})
    frame.srcdoc = source
    stage.append(frame)
  })
  const win = frame.contentWindow, doc = win.document
  const loaded = await win.__motifReviewModules
  const scene = resources ? loaded : {}
  const api = win.animationReview ?? win.motionReview
  await api?.ready
  await api?.pause?.()
  for (const media of doc.querySelectorAll('audio')) {
    media.pause()
    media.muted = true
  }
  const seek = reviewClock(win,scene,options,resources)
  const entries = (list,kind)=>reviewEntries(list,kind,options.sourceFps,scene.sceneTitles)
  const cuts = scene.cuts ?? scene.CUTS ?? scene.timeline?.cuts ?? api?.meta?.cuts
  const shots = scene.shots ?? scene.SHOTS ?? scene.timeline?.shots ?? api?.meta?.shots
  // An export receipt uses the measured duration of the accepted revision,
  // which can include native effects longer than the author's metadata.
  const duration = Number.isSafeInteger(options.rangeFrameCount) ? options.duration :
    [scene.duration,scene.timeline?.duration,api?.meta?.duration,options.duration].find(value=>Number.isFinite(value) && value>0)
  return {
    ...options,
    title: options.title ?? scene.title ?? options.fallbackTitle,
    duration,
    scenes: entries(scene.sections?.length ? scene.sections : cuts ?? options.sections,'scene'),
    shots: entries(shots ?? options.shots,'shot'),
    cues: entries(scene.cues ?? options.cues,'cue'),
    mount() {
      const layout = () => {
        const scale = Math.min(stage.clientWidth/options.width,stage.clientHeight/options.height)
        frame.style.transform = 'translate(-50%, -50%) scale('+scale+')'
      }
      new ResizeObserver(layout).observe(stage)
      layout()
      let first = true
      return async seconds => {
        await seek(seconds)
        if (first) {
          first = false
          await doc.fonts.ready
        }
      }
    }
  }
}

const resourceNames = paths => Array.isArray(paths) || paths instanceof Set ? paths : Object.keys(paths ?? {})
const clockBootstrap = script => '<script>(()=>{'+script+'\nobserveSceneClocks(window)})()</script>'

function makePackage(snapshot, bundle, resourcePaths, moduleEntry) {
  const {files,resources,resourceData} = snapshot
  const assets = new Map(), modules = new Map(), warnings = new Set()
  const artwork = Object.create(null)
  const fetchedFiles = new Set(), embeddedModels = new Map()
  const three = require('./three.cjs').threeEvidence(files)
  const documentPath = moduleEntry ? 'index.html' : snapshot.entry
  function fetchScript() {
    if (!fetchedFiles.size && !embeddedModels.size) return ''
    const table = [...fetchedFiles].map(name => [name,[
      mime[ext(name)] ?? 'application/octet-stream', assets.get(name).bytes.toString('base64'), bundle ? assets.get(name).url : null
    ]])
    for (const [key,encoded] of embeddedModels) table.push([key,['model/gltf+json',encoded,null]])
    return '<script>('+installSnapshotFetch.toString()+')('+literal(encodePath(documentPath))+','+literal(table)+')</script>'
  }
  const source = name => Object.hasOwn(files,name) ? files[name] : readResource(name)
  const readResource = name => {
    const item = resourceData instanceof Map ? resourceData.get(name) :
      resourceData && Object.hasOwn(resourceData,name) ? resourceData[name] : undefined
    return item?.bytes ?? item ?? resources?.read?.(name) ??
      (resources instanceof Map ? resources.get(name) :
        resources && Object.hasOwn(resources,name) ? resources[name] : undefined)
  }
  const names = new Set([
    ...Object.keys(files), ...Object.keys(resources ?? {}).filter(assetPath),
    ...(resourceData instanceof Map ? resourceData.keys() : Object.keys(resourceData ?? {})),
    ...(resources instanceof Map ? resources.keys() : []),
    ...resourceNames(resourcePaths)
  ].filter(assetPath))
  function asset(name) {
    if (!assetPath(name)) return null
    if (!assets.has(name)) {
      const value = source(name)
      if (value==null) return null
      const bytes = Buffer.from(value)
      assets.set(name,{bytes,url:bundle ? './assets/'+encodePath(name) : dataURL(name,bytes)})
    }
    return assets.get(name).url
  }
  // FileLoader uses a Request, while a texture may be a native <img>.
  // Keep the original project bytes intact. Only the single-file loader's
  // private GLTF response needs inline dependencies. Plain fetch still
  // observes the original file, including its original relative references.
  function spatialAsset(ref) {
    const name=localReference(documentPath,ref)
    const url=name && asset(name)
    if (!url) throw fail('NOT_FOUND','离线包缺少三维资源 · '+ref)
    if (/\.(?:gltf|glb)$/i.test(name)) {
      const {gltfDocument}=require('../../asset-library.cjs')
      const model=gltfDocument(name,assets.get(name).bytes)
      let changed=false
      for (const data of [...model.buffers??[],...model.images??[]]) {
        if (!data.uri || /^data:/i.test(data.uri)) continue
        const child=isLocal(data.uri) && localReference(name,data.uri)
        const link=child && asset(child)
        if (!link) throw fail('NOT_FOUND','离线包缺少模型依赖 · '+data.uri)
        fetchedFiles.add(child)
        if (!bundle) { data.uri=link;changed=true }
      }
      if (changed) {
        if (ext(name)==='.glb') throw fail('UNSUPPORTED_MODULE','有外部依赖的 GLB 请先打包')
        const bytes=Buffer.from(JSON.stringify(model))
        embeddedModels.set('\0'+name,bytes.toString('base64'))
        return dataURL(name,bytes)
      }
    }
    fetchedFiles.add(name)
    return url
  }
  function rebase(from,ref) {
    if (isExternal(ref)) {
      warnings.add('离线包跳过外部资源 · '+ref)
      return ''
    }
    if (!isLocal(ref)) return ref
    const url = asset(localReference(from,ref))
    if (url) return url + (ref.match(/#.*$/)?.[0] ?? '')
    warnings.add('离线包缺少资源 · '+ref)
    return ''
  }
  function css(from,value,parents=new Set([from])) {
    let sites
    try { sites = cssReferences(value) }
    catch { warnings.add('离线包未能解析样式 · '+from); return value }
    function inline(ref,{layer,supports,media}) {
      const name = isLocal(ref) && localReference(from,ref)
      if (!name) { warnings.add('离线包跳过外部样式 · '+ref); return '' }
      if (parents.has(name)) return ''
      const text = sourceText(source(name))
      if (typeof text!=='string') { warnings.add('离线包缺少样式 · '+ref); return '' }
      let content = css(name,text,new Set([...parents,name]))
      if (media) content = '@media '+media+'{'+content+'}'
      if (supports) content = '@supports ('+supports+'){'+content+'}'
      if (layer!=null) content = '@layer '+layer+'{'+content+'}'
      return content
    }
    for (const site of sites.reverse()) {
      const {start,end} = site.rule ?? site
      const replacement = site.rule ? inline(site.ref,site.rule) : rebase(from,site.ref)
      value = value.slice(0,start)+replacement+value.slice(end)
    }
    return value
  }
  function moduleAlias(name) {
    if (!assetPath(name) || !/\.(?:m?js|json)$/i.test(name))
      throw fail('UNSUPPORTED_MODULE','离线包不支持模块 · '+name)
    const key = 'shalr-review:'+encodePath(name)
    if (modules.has(key)) return key
    const text = sourceText(source(name))
    if (typeof text!=='string') throw fail('NOT_FOUND','离线包缺少模块 · '+name)
    modules.set(key,null) // Reserve the alias before traversing cyclic imports.
    // Browsers fetch JSON module blobs through connect-src, which the review CSP blocks.
    const value = ext(name)==='.json' ? 'export default JSON.parse('+literal(text)+')' : script(name,text,true)
    modules.set(key,[key,'text/javascript',value])
    return key
  }
  const components = new Map()
  function script(from,text,asModule) {
    // A frameSVG string is inserted into the WebKit harness at the project root.
    // Plain image paths in that markup are document-relative, not import.meta-relative.
    function record(ref) {
      if (!isLocal(ref)) return
      const file = localReference('index.html',ref)
      if (!file || !mime[ext(file)]?.match(/^(?:image|font|video)\//)) return
      const url = asset(file)
      if (url) artwork[file] = url
    }
    function artworkReferences(node) {
      const markup=markupText(node)
      if (!markup) return
      // Template elements end before the time expression, with the closing quote in the next element.
      if (markup.endsWith('#t=')) for (const {ref} of markupReferences(node)) record(ref)
      for (const {attrs} of componentFrames(markup)) {
        if (!Object.hasOwn(attrs,'sandbox')) continue
        const {src,srcdoc} = attrs
        const file = isLocal(src) && localReference('index.html',src)
        if (file && /\.html?$/i.test(file) && files[file]!=null) components.set(file,{file})
        if (srcdoc) components.set(srcdoc,{file:'index.html',inline:srcdoc})
      }
      const fragments=markup.replace(/<style\b[^>]*>([\s\S]*?)<\/style>/gi,(_,body)=>{
        try { for (const site of cssReferences(body)) record(site.ref) } catch { /* a dynamic fragment */ }
        return ''
      })
      for (const match of fragments.matchAll(/\b(?:href|src)\s*=\s*(["'])(.*?)\1|url\(\s*(?:"([^"]*)"|'([^']*)'|([^\s)]+))\s*\)/gi))
        record(match[2] ?? match[3] ?? match[4] ?? match[5])
    }
    const replacements = []
    const stack = [parseScript(from,text,asModule)]
    const loads = new Set()
    for (const record of three?.records.values() ?? []) {
      if (record.site.file===from && record.mod.text===text && ['GLTF','Texture'].includes(record.site.kind))
        loads.add(record.node.argument.start)
    }
    let graph, scriptModule
    function binding(node) {
      if (!graph) {
        graph = sourceIndex(files[from]===text ? files : {...files,[from]:text})
        scriptModule = graph.moduleFor(from)
      }
      return scriptModule?.at.get(node.start)?.find(n=>n.type===node.type && n.end===node.end)
    }
    function fetched(node) {
      const callee = node.callee
      const owner = callee.type==='Identifier' && callee.name==='fetch' ? callee
        : callee.type==='MemberExpression' && fieldName(callee)==='fetch' &&
          ['window','self','globalThis'].includes(callee.object?.name) ? callee.object : null
      if (!owner) return
      const local = binding(owner)
      if (local && scriptModule.lookup(local)) return
      const first = node.arguments[0]
      const target = first && binding(first)
      const value = target && graph.resolve(scriptModule,target)?.node || first
      if (value?.type==='NewExpression' && value.callee.name==='URL' && typeof value.arguments[0]?.value==='string') {
        const owner=resourceBase(value,from,documentPath),ref=value.arguments[0].value
        const name=owner && isLocal(ref) && localReference(owner,ref)
        if (name && asset(name)) { fetchedFiles.add(name);return }
      }
      let ref, address = value
      while (address?.type==='BinaryExpression' && address.operator==='+') address = address.left
      const prefix = address?.type==='TemplateLiteral' ? address.quasis[0].value.cooked : address?.value
      if (typeof prefix==='string' && (address===value && !address.expressions?.length || /[?#]/.test(prefix)))
        ref = prefix
      if (!ref) {
        // Observations select existing snapshot entries. A URL reported by
        // the page can never grant direct access to the backing filesystem.
        let observed=false
        for (const name of snapshot.requestedData??[]) {
          if (!names.has(name) || !asset(name)) continue
          fetchedFiles.add(name)
          observed=true
        }
        warnings.add((observed ? '动态 fetch 仅包含本次预览已请求的资源 · ' : '离线包无法确认动态 fetch 地址 · ')+from)
        return
      }
      if (!isLocal(ref)) {
        warnings.add('离线包跳过外部请求 · '+ref)
        return
      }
      const name = localReference(documentPath,ref)
      if (!name || !asset(name)) { warnings.add('离线包缺少资源 · '+ref); return }
      fetchedFiles.add(name)
    }
    const set = (node,value) => replacements.push([node.start,node.end,value])
    while (stack.length) {
      const node = stack.pop()
      if (Array.isArray(node)) { stack.push(...node); continue }
      if (!node || typeof node!=='object') continue
      if (moduleEntry && (node.type==='Literal' || node.type==='TemplateElement')) artworkReferences(node)
      if (moduleEntry && node.type==='Literal' && typeof node.value==='string' &&
          /\.\w{2,5}(?:[?#].*)?$/.test(node.value)) record(node.value)
      if (['ImportDeclaration','ImportExpression','ExportNamedDeclaration','ExportAllDeclaration'].includes(node.type)) {
        const target = node.source?.value
        if (node.type==='ImportExpression' && typeof target!=='string') {
          // Preserve evaluation of the author's specifier (including side
          // effects). Resolve only modules actually loaded by this revision.
          const seen = []
          for (const name of snapshot.requestedModules??[]) {
            if (!names.has(name) || !/\.m?js$/i.test(name) || name===from && !asModule) continue
            seen.push([name,moduleAlias(name)])
          }
          if (seen.length) {
            const lookup = '((specifier)=>{const s=String(specifier);if(!/^(?:\\.{1,2})?\\//.test(s))return s;'+
              'return new Map('+literal(seen)+').get(('+localReference.toString()+')('+literal(from)+',s))??s})(('
            replacements.push([node.source.start,node.source.start,lookup],[node.source.end,node.source.end,'))'])
          }
          warnings.add((seen.length ? '动态 import 仅包含本次预览已加载的模块 · ' : '离线包无法确认动态 import 地址 · ')+from)
        } else if (typeof target==='string') {
          if (!isLocal(target) || (!target.startsWith('.') && !target.startsWith('/'))) {
            warnings.add('离线包无法加载外部模块 · '+target)
          } else {
            const name = localReference(from,target)
            const alias = literal(moduleAlias(name))
            if (ext(name)==='.json' && (node.attributes?.length || node.options)) {
              const end = node.end-Number(node.type==='ImportExpression' || text[node.end-1]===';')
              set({start:node.source.start,end},alias)
            } else set(node.source,alias)
          }
        }
      }
      if (node.type==='CallExpression') fetched(node)
      const ref = node.arguments?.[0]
      if (node.type==='CallExpression' && loads.has(node.start) && typeof ref?.value==='string' && isLocal(ref.value))
        set(ref,literal(spatialAsset(ref.value)))
      if (node.type==='NewExpression' && typeof ref?.value==='string' && isLocal(ref.value) &&
          ['URL','Audio'].includes(node.callee?.name)) {
        const base = resourceBase(node,from,documentPath)
        const url = base && asset(localReference(base,ref.value))
        if (url && node.callee.name==='URL') set(node,'new URL('+literal(url)+', document.baseURI)')
        else if (url) set(ref,literal(url))
      }
      stack.push(...Object.values(node))
    }
    for (const [start,end,replacement] of replacements.sort((a,b)=>b[0]-a[0]))
      text = text.slice(0,start)+replacement+text.slice(end)
    return text
  }
  return {assets,modules,names,warnings,artwork,components,asset,rebase,source,css,script,moduleAlias,fetchScript}
}

function packageHtml(entry, pack, includeAudio, clockScript, component) {
  const doc = parse5.parse(component?.inline ?? sourceText(pack.source(entry)))
  let head, title, soundtrack, moduleIndex = 0
  const tracks = []
  const setText = (node,text)=>{node.childNodes=[textNode(node,text)]}
  const srcset = value => [...value.matchAll(/(data:\S+|[^\s,]+)(\s+[^,]+)?(?:,\s*|$)/gi)]
    .map(([,url,descriptor=''])=>pack.rebase(entry,url)+descriptor).join(', ')
  function visit(node) {
    const attr = name=>node.attrs?.find(a=>a.name===name)
    const set = (name,value) => {
      const item = attr(name)
      if (item) item.value=value
      else node.attrs.push({name,value})
    }
    const remove = name => { node.attrs=node.attrs.filter(a=>a.name!==name) }
    const body = () => node.childNodes.map(child=>child.value??'').join('')
    const src = attr('src')?.value
    const href = attr('href')?.value
    const tag = node.tagName
    const ignored = (component && ['script','iframe','object','embed'].includes(tag)) || (tag==='base') || (tag==='meta' && /^(?:content-security-policy|refresh)$/i.test(attr('http-equiv')?.value)) ||
      (tag==='link' && /(?:^|\s)(?:prefetch|preconnect|dns-prefetch|modulepreload|preload|prerender)(?:\s|$)/i.test(attr('rel')?.value))
    if (ignored) {
      node.parentNode.childNodes = node.parentNode.childNodes.filter(child=>child!==node)
      return
    }
    if (tag==='head') head=node
    if (tag==='title') title=body()
    if (tag==='link' && href && /(?:^|\s)stylesheet(?:\s|$)/i.test(attr('rel')?.value)) {
      const name = isLocal(href) && localReference(entry,href), css = name && sourceText(pack.source(name))
      node.nodeName=node.tagName='style'
      node.attrs=node.attrs.filter(item=>item.name==='media')
      if (typeof css!=='string') pack.warnings.add('离线包缺少样式 · '+href)
      setText(node,typeof css==='string' ? stylesheetText(pack.css(name,css)) : '')
    }
    if (tag==='style') setText(node,stylesheetText(pack.css(entry,body())))
    if (tag==='script') {
      const type = attr('type')?.value.trim().toLowerCase() ?? ''
      if (type==='module' || /^(?:text|application)\/(?:java|ecma)script$/.test(type) || !type) {
        const name = src ? isLocal(src) && localReference(entry,src) : entry
        const text = src ? name && sourceText(pack.source(name)) : body()
        if (typeof text!=='string') pack.warnings.add('离线包缺少脚本 · '+src)
        const asModule = type==='module'
        const rewritten = typeof text!=='string' ? '' : asModule && src
          ? 'import '+literal(pack.moduleAlias(name)) : pack.script(name,text,asModule)
        if (asModule) {
          // The frame can await top-level module work before attaching its timeline.
          const key = 'shalr-review:inline-'+moduleIndex++
          pack.modules.set(key,[key,'text/javascript',rewritten])
          remove('type')
          setText(node,'window.__motifReviewModules=(window.__motifReviewModules || Promise.resolve()).then(() => import('+literal(key)+'));')
        } else {
          // Inject original JS as a text node so a string containing </script> stays JavaScript.
          const script = 'const script=document.createElement("script");script.textContent='+literal(rewritten)+';'
          setText(node,src && (attr('defer') || attr('async'))
            ? 'document.addEventListener("DOMContentLoaded",()=>{'+script+'document.head.append(script);},{once:true});'
            : '{'+script+'document.currentScript.after(script);}')
        }
        for (const name of ['src','defer','async','integrity','crossorigin']) remove(name)
      }
      return
    }
    if (tag==='audio') {
      const ref = src ?? node.childNodes.find(child=>child.tagName==='source')?.attrs.find(a=>a.name==='src')?.value
      if (ref) tracks.push({ref,preferred:!!attr('data-motion-audio')})
      for (const name of ['autoplay','controls']) remove(name)
      set('muted','')
      if (includeAudio) {
        if (src) set('src',pack.rebase(entry,src))
      } else {
        remove('src')
        node.childNodes=node.childNodes.filter(child=>child.tagName!=='source')
      }
    } else if (src && attr('src')) {
      const value = pack.rebase(entry,src)
      if (value) set('src',value)
      else remove('src')
    }
    if (href && ['image','use','link'].includes(tag) && attr('href')) set('href',pack.rebase(entry,href))
    if (attr('poster')) set('poster',pack.rebase(entry,attr('poster').value))
    if (attr('srcset')) set('srcset',srcset(attr('srcset').value))
    if (attr('style')) set('style',pack.css(entry,attr('style').value))
    for (const child of node.childNodes ?? []) visit(child)
    if (node.content) visit(node.content)
  }
  visit(doc)
  if (includeAudio) soundtrack = tracks.find(track=>track.preferred)?.ref ?? (tracks.length===1 ? tracks[0].ref : undefined)
  if (component) return {source:parse5.serialize(doc)}
  const bootstrap = pack.fetchScript() + '<style>html,body{margin:0;overflow:hidden}</style>' +
    clockBootstrap(clockScript) +
    (pack.modules.size ? '<script>('+installModuleMap.toString()+')('+literal([...pack.modules.values()])+');'+
      'window.__motifReviewModules=new Promise(resolve=>document.addEventListener("DOMContentLoaded",resolve,{once:true}));</script>' : '')
  head.childNodes.unshift(...parse5.parseFragment(bootstrap).childNodes)
  return {source:parse5.serialize(doc),title,soundtrack}
}

// Never move an existing directory into disposable staging. A bundle needs
// a fresh name. A regular file may only be replaced by explicit consent.
async function checkDestination(target, snapshot, overwrite, bundle) {
  const existing = await fs.lstat(target).catch(error => {
    if (error.code!=='ENOENT') throw error
  })
  if (existing && (!overwrite || bundle))
    throw fail('OUTPUT_EXISTS','目标已存在 · '+target)
  if (existing && (!existing.isFile() || existing.nlink!==1))
    throw fail('INVALID_OUTPUT','请选择普通文件 · '+target)
  if (snapshot.root) {
    const root = await fs.realpath(snapshot.root)
    // Resolve existing parents as well as aliases of the project folder.
    let dir = path.dirname(target), tail = path.basename(target)
    while (true) {
      const parent = await fs.realpath(dir).catch(error => {
        if (error.code!=='ENOENT') throw error
      })
      if (parent) {
        const rel = path.relative(root,path.join(parent,tail))
        if (!rel || (!rel.startsWith('../') && rel!=='..' &&
            (existing || rel.split('/').includes('.motif') || Object.hasOwn(snapshot.files,rel) ||
              new Set(resourceNames(snapshot.resourcePaths)).has(rel) || snapshot.resourceData?.has?.(rel))))
          throw fail('INVALID_OUTPUT','不能覆盖工程文件 · '+target)
        break
      }
      tail = path.join(path.basename(dir),tail)
      dir = path.dirname(dir)
    }
  }
  return existing
}

async function publish(tmp,target,previous,bundle) {
  if (previous) {
    const now = await fs.lstat(target)
    if (now.dev!==previous.dev || now.ino!==previous.ino || now.ctimeMs!==previous.ctimeMs)
      throw fail('OUTPUT_EXISTS','导出期间目标已变化 · '+target)
    await fs.rename(tmp,target)
    return
  }
  try {
    if (!bundle) { await fs.link(tmp,target); return }
    await fs.mkdir(target)
  } catch (error) {
    if (error.code==='EEXIST') throw fail('OUTPUT_EXISTS','目标已存在 · '+target)
    throw error
  }
  try { await fs.rename(tmp,target) }
  catch (error) { await fs.rmdir(target).catch(()=>{}); throw error }
}

async function exportHtmlReview({snapshot,meta={},config={},resolved={},signal,audio,resourcePaths=snapshot?.resourcePaths}) {
  const {packageMode='single-file'} = config
  const overwrite = config.overwrite===true
  if (!['single-file','bundle-dir'].includes(packageMode) || typeof config.outputPath!=='string' || !config.outputPath.trim())
    throw fail('INVALID_ARGUMENT','请选择 HTML 审片台打包方式与输出路径')
  const outputPath = path.resolve(config.outputPath)
  const entry = snapshot?.entry ?? config.entry ?? meta.moduleEntry
  if (!assetPath(entry) || !snapshot?.files || !Object.hasOwn(snapshot.files,entry))
    throw fail('NOT_FOUND','快照缺少动画入口')
  signal?.throwIfAborted()
  const bundle = packageMode==='bundle-dir'
  const previous = await checkDestination(outputPath,snapshot,overwrite,bundle)
  const isModule = /\.m?js$/i.test(entry)
  const includeAudio = config.includeAudio!==false && resolved.includeAudio!==false
  let mix
  if (includeAudio && snapshot.mixedAudio) {
    const bytes=Buffer.from(snapshot.mixedAudio,'base64')
    if (bytes.toString('ascii',0,4)!=='RIFF' || bytes.toString('ascii',8,12)!=='WAVE') throw fail('INVALID_AUDIO','无效的混音快照')
    mix='review-mix-'+createHash('sha256').update(bytes).digest('hex')+'.wav'
    const resourceData=new Map(snapshot.resourceData)
    resourceData.set(mix,bytes)
    snapshot={...snapshot,resourceData}
  }
  const pack = makePackage(snapshot,bundle,resourcePaths,isModule)
  const clockScript = await fs.readFile(path.join(__dirname,'scene-clock.js'),'utf8')
  const doc = isModule ? null : packageHtml(entry,pack,includeAudio,clockScript)
  const sourceFps = meta.fps ?? 60
  const sourceFrames = meta.frameCount ?? Math.ceil((meta.duration ?? 30)*sourceFps)
  const options = {
    title:config.title ?? meta.title ?? doc?.title,
    fallbackTitle:path.basename(entry,ext(entry)),
    ignoreAudioElements:!includeAudio || !!mix,
    duration:meta.duration ?? sourceFrames/sourceFps,
    fps:resolved.fpsNum ? resolved.fpsNum/resolved.fpsDen : sourceFps,
    width:meta.width ?? 1920,
    height:meta.height ?? 1080,
    sourceFps,sourceFrames,rangeFrameCount:resolved.rangeFrameCount,
    sections:meta.sections ?? meta.scenes ?? meta.cuts,
    shots:meta.shots,cues:meta.cues
  }
  if (config.rangeMode!=='full' && [config.rangeMode,config.inTime,config.outTime,config.inFrame,config.outFrame].some(value=>value!=null)) {
    options.inTime = resolved.inSeconds ?? config.inTime ?? (config.inFrame==null ? undefined : config.inFrame/sourceFps)
    options.outTime = resolved.outSeconds ?? config.outTime ?? (config.outFrame==null ? undefined : config.outFrame/sourceFps)
  }
  let audioUrl
  if (includeAudio) {
    const requested = mix ?? audio?.path ?? config.audioPath ?? meta.audioPath
    const folder = path.posix.dirname(entry)
    const conventional = [...pack.names].find(name=>
      [path.posix.join(folder,'../assets'),path.posix.join(folder,'assets'),'assets'].includes(path.posix.dirname(name)) &&
      /^song\./i.test(path.posix.basename(name)) && audioExtension.test(name))
    const track = requested ?? (doc?.soundtrack && isLocal(doc.soundtrack) ? localReference(entry,doc.soundtrack) : undefined) ??
      conventional
    audioUrl = track ? pack.asset(track) : doc?.soundtrack?.startsWith('data:audio/') ? doc.soundtrack : undefined
    if (track && !audioUrl) pack.warnings.add('离线包缺少音轨 · '+track)
    options.audio=audioUrl
    options.audioOffsetSeconds=audio?.offsetSeconds ?? config.audioOffsetSeconds ?? 0
  }

  let source = doc?.source
  if (isModule) {
    const root = pack.moduleAlias(entry)
    if (pack.components.size) options.components=Object.fromEntries([...pack.components].map(([key,info])=>
      [key,packageHtml(info.file,pack,false,clockScript,info).source]))
    const fonts = [...pack.names].filter(name=>/(?:^|\/)assets\/fonts\/.*\.(?:woff2?|ttf|otf)$/i.test(name))
    const styles = fonts.map(name=>{
      const family = path.basename(name,ext(name))
      return '@font-face{font-family:'+JSON.stringify(family)+';src:url('+JSON.stringify(pack.asset(name))+')}'
    }).join('\n')
    source = '<!doctype html><meta charset="utf-8"><style>html,body{margin:0;overflow:hidden}'+
      '#stage{width:100vw;height:100vh;display:flex;align-items:center;justify-content:center;position:relative}'+
      '#stage>svg{width:100%;height:100%;display:block}'+stylesheetText(styles)+'</style><div id="stage"></div>'+
      pack.fetchScript()+clockBootstrap(clockScript)+'<script>('+installModuleMap.toString()+')('+literal([...pack.modules.values()])+');'+
      'window.__motifReviewModules=import('+literal(root)+');</script>'
  }
  const adapter = [
    clockScript,
    reviewEntries.toString(),reviewClock.toString(),reviewDocument.toString(),
    'window.reviewAnimation = reviewDocument('+literal(options)+','+literal(source)+','+literal(isModule ? pack.artwork : null)+');'
  ].join('\n')
  const template = await fs.readFile(path.join(__dirname,'templates/motion-review.html'),'utf8')
  const output = template.replace(marker,()=>adapter)
  const parent = path.dirname(outputPath)
  signal?.throwIfAborted()
  await fs.mkdir(parent,{recursive:true})
  const dir = await fs.mkdtemp(path.join(parent,'.motion-review-'))
  const tmp = path.join(dir,bundle ? 'bundle' : 'review.html')
  let totalBytes = Buffer.byteLength(output), fileCount = 1
  try {
    if (bundle) {
      await fs.mkdir(tmp)
      for (const [name,{bytes}] of pack.assets) {
        const file = path.join(tmp,'assets',name)
        await fs.mkdir(path.dirname(file),{recursive:true})
        await fs.writeFile(file,bytes,{flag:'wx',signal})
        fileCount++
        totalBytes += bytes.length
      }
    }
    await fs.writeFile(bundle ? path.join(tmp,'index.html') : tmp,output,{flag:'wx',signal})
    signal?.throwIfAborted()
    await publish(tmp,outputPath,previous,bundle)
  } finally {
    await fs.rm(dir,{recursive:true,force:true})
  }
  return {outputPath,packageMode,fileCount,totalBytes,audioIncluded:!!audioUrl,warnings:[...pack.warnings]}
}

module.exports = {exportHtmlReview}
