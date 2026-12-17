const fs = require('node:fs')
const path = require('node:path')
const {createHash} = require('node:crypto')
const snapshotBytes = 8*1024*1024
const openFlags = fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK
const identity = stat => [stat.dev,stat.ino,stat.ctimeNs,stat.size].join('/')

function checkedAsset(location, expected, read) {
  if (fs.realpathSync(location)!==location) throw Error('Symbolic link in asset path')
  const fd=fs.openSync(location,openFlags)
  try {
    const stat=fs.fstatSync(fd,{bigint:true})
    if (!stat.isFile() || stat.nlink!==1n) throw Error('Expected single-linked regular asset')
    const current=identity(stat)
    if (expected!==undefined && current!==expected) throw Error('Resource changed: '+location)
    const result=read(fd,Number(stat.size),current)
    const live=fs.lstatSync(location,{bigint:true})
    if (!live.isFile() || live.nlink!==1n || current!==identity(live) || fs.realpathSync(location)!==location)
      throw Error('Resource changed while reading: '+location)
    return result
  } finally { fs.closeSync(fd) }
}

function readBytes(fd,start,length) {
  const bytes=Buffer.alloc(length)
  for (let offset=0; offset<length;) {
    const count=fs.readSync(fd,bytes,offset,length-offset,start+offset)
    if (!count) throw Error('Resource ended while reading')
    offset+=count
  }
  return bytes
}

const mime = {
  '.html':'text/html; charset=utf-8', '.css':'text/css; charset=utf-8',
  '.js':'text/javascript; charset=utf-8', '.svg':'image/svg+xml',
  '.htm':'text/html; charset=utf-8','.mjs':'text/javascript; charset=utf-8',
  '.png':'image/png','.jpg':'image/jpeg','.jpeg':'image/jpeg','.gif':'image/gif','.webp':'image/webp',
  '.avif':'image/avif','.ico':'image/x-icon','.bmp':'image/bmp',
  '.aiff':'audio/aiff','.aif':'audio/aiff','.wav':'audio/wav','.mp3':'audio/mpeg','.ogg':'audio/ogg','.opus':'audio/ogg','.m4a':'audio/mp4',
  '.aac':'audio/aac','.flac':'audio/flac','.mp4':'video/mp4','.webm':'video/webm',
  '.woff':'font/woff','.woff2':'font/woff2','.ttf':'font/ttf','.otf':'font/otf',
  '.glb':'model/gltf-binary','.gltf':'model/gltf+json','.bin':'application/octet-stream',
  '.mov':'video/quicktime','.m4v':'video/mp4',
  '.json':'application/json','.lrc':'text/plain; charset=utf-8','.vtt':'text/vtt; charset=utf-8'
}

// Capture small assets by value and large assets by file identity. Only admitted paths can be opened.
function captureResources(root, paths) {
  root = fs.realpathSync(root)
  const items = new Map()
  const sums = []
  for (const name of [...paths].sort()) {
    if (name.split('/').some(p => !p || p === '.' || p === '..') || name.includes('\\') || name.includes('\0')) throw Error('Invalid asset path')
    const location = path.join(root, name)
    const item=checkedAsset(location,undefined,(fd,size,id)=>size<=snapshotBytes
      ? {size,id,bytes:readBytes(fd,0,size)} : {size,location,id})
    items.set(name,item)
    sums.push([name,createHash('sha256').update(item.bytes??'file:'+item.id).digest('hex')])
  }
  const hashes=new Map(sums)
  function read(item,start,length) {
    return checkedAsset(item.location,item.id,fd=>readBytes(fd,start,length))
  }
  return Object.freeze({digest:createHash('sha256').update(JSON.stringify(sums)).digest('hex'), hash:name=>hashes.get(name),
    stamps:Object.freeze(Object.fromEntries([...items].map(([name,item])=>[name,item.id]))),
    read(name) {
      const item=items.get(name)
      if (item) return item.bytes ? Buffer.from(item.bytes) : read(item,0,item.size)
    }
  })
}

function versionWithResources(source, resources) {
  const id = createHash('sha256').update(JSON.stringify([source.id,resources.digest])).digest('hex')
  return Object.freeze({...source, id, sourceId:source.id, resources})
}

module.exports = {mime,snapshotBytes,readBytes,captureResources,versionWithResources}
