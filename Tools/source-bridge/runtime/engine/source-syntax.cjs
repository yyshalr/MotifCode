'use strict';
const parse5=require('parse5');
const {SaxesParser}=require('saxes');
const acorn=require('acorn');
const postcss=require('postcss');

function parseMarkup(file,source,fail) {
  if (!/\.svg$/i.test(file)) return parse5.parse(source,{sourceCodeLocationInfo:true,onParseError:e=>{
    if (e.code!=='missing-doctype') fail(e.startOffset,e.code);
  }});
  // Saxes validates XML and namespaces without fetching any declared external entities.
  const parser=new SaxesParser({xmlns:true});
  const root={childNodes:[]}, stack=[root];
  let start,cursor,locations;
  parser.on('error',e=>fail(Math.min(source.length,Math.max(0,parser.position-1)),e.message));
  parser.on('opentagstart',tag=>{
    start=source.lastIndexOf('<',parser.position-1);
    cursor=start+1+tag.name.length;
    locations=Object.create(null);
  });
  parser.on('attribute',attr=>{
    while (/\s/.test(source[cursor]??'')) cursor++;
    locations[attr.name]={startOffset:cursor,endOffset:parser.position};
    cursor=parser.position;
  });
  parser.on('opentag',tag=>{
    const node={tagName:tag.local,namespaceURI:tag.uri,attrs:Object.values(tag.attributes).map(a=>({name:a.name,value:a.value})),
      childNodes:[],sourceCodeLocation:{startOffset:start,endOffset:parser.position,
        startTag:{startOffset:start,endOffset:parser.position},attrs:locations}};
    stack.at(-1).childNodes.push(node);
    stack.push(node);
  });
  parser.on('closetag',tag=>{
    const loc=stack.pop().sourceCodeLocation;
    loc.endOffset=parser.position;
    if (!tag.isSelfClosing) loc.endTag={startOffset:source.lastIndexOf('</',parser.position-1),endOffset:parser.position};
  });
  parser.write(source).close();
  return root;
}

function embedded(node,source) {
  const loc=node.sourceCodeLocation;
  let start=loc.startTag.endOffset;
  let text=source.slice(start,loc.endTag?.startOffset??loc.endOffset);
  if (node.namespaceURI==='http://www.w3.org/2000/svg') {
    const m=/^(\s*<!\[CDATA\[)([\s\S]*)\]\]>\s*$/.exec(text);
    if (m) {start+=m[1].length;text=m[2];}
  }
  return {start,text};
}

function validateSource(file,text) {
  const fail=(offset,message)=>{
    const lines=text.slice(0,offset).split(/\r\n|\r|\n/);
    throw Object.assign(Error(message),{code:'SYNTAX',file,line:lines.length,column:lines.at(-1).length+1});
  };
  function css(body,base) {
    try {postcss.parse(body,{from:undefined});}
    catch (e) {fail(base+(body.startsWith('\uFEFF')?1:0)+e.input.offset,e.reason);}
  }
  function js(body,base,mode) {
    try {acorn.parse(body,{ecmaVersion:'latest',sourceType:mode});}
    catch (e) {fail(base+e.pos,e.message);}
  }
  if (/\.css$/i.test(file)) css(text,0);
  else if (/\.mjs$/i.test(file)) js(text,0,'module');
  else if (/\.c?js$/i.test(file)) {
    // A detached .js file may later be referenced by either a classic or module script tag.
    try {js(text,0,'script');} catch {js(text,0,'module');}
  } else if (/\.(?:html?|svg)$/i.test(file)) {
    const doc=parseMarkup(file,text,fail);
    function visit(node) {
      if (node.tagName==='style' || node.tagName==='script') {
        const a=Object.fromEntries(node.attrs.map(a=>[a.name,a.value])), type=(a.type||'').trim().toLowerCase();
        const block=embedded(node,text);
        if (node.tagName==='style' && (!type||type==='text/css')) css(block.text,block.start);
        if (node.tagName==='script' && !a.src && (!type || ['module','application/javascript','text/javascript'].includes(type)))
          js(block.text,block.start,type==='module'?'module':'script');
      }
      for(const child of node.childNodes||[]) visit(child);
    }
    visit(doc);
  }
}
module.exports={parseMarkup,embedded,validateSource};
