// A navigation study. Only the fictional fixtures in books.js are used.
const $ = s => document.querySelector(s)
const sheet = $('#sheet'), reader = $('#reader')
const escapeText = s => s.replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;')
paths.folder = 'M2 7V5q0-1 1-1h6l2 3h10q1 0 1 1v11q0 1-1 1H3q-1 0-1-1ZM2 10h20'
paths.expand = 'm6 9 6 6 6-6'
paths.settings = 'M4 7h5m5 0h6M4 17h10m5 0h1M14 7a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0ZM19 17a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0Z'
const nav = [['books','书架'],['folder','文件夹'],['note','笔记']]
const filters = ['全部藏书','在读','想读','已读','已下载']
const data = initialLibrary(), user = data.readers[0]
const folders = ['','文学','自然','旅行','艺术','生活','童书']
const library = data.order.filter(id => id !== 11)
for (const b of books.filter(b => library.includes(b.id))) {
  b.path = b.genre + '/' + b.author
  folders.push(b.path)
}
let tab = 0, path = '', filter = 0, query = '', current = 0
const trash = []
const visible = id => !trash.includes(id)
const locationName = dir => dir ? escapeText(dir.split('/').join(' / ')) : '根目录'
const folderLink = dir => 'folder:' + folders.indexOf(dir)
const position = id => user.positions[id] ?? 0
const pageLabel = (id,p) => '第 ' + (p+1) + ' 页 · ' + books[id].pages[p][0]
const mainButton = (action, text) => '<button class="primary" data-action="'+action+'">'+text+'</button>'
const round = (action, symbol, title) => '<button class="round" data-action="'+action+'" aria-label="'+title+'">'+icon(symbol)+'</button>'
const choice = (action, title, symbol, checked=false) =>
  '<button class="choice" data-action="'+action+'">'+(symbol ? icon(symbol,18) : '')+title+(checked ? icon('check',17) : '')+'</button>'
function row(action, lead, title, info='') {
  return '<button class="row" data-action="'+action+'">'+lead+'<span><b>'+escapeText(title)+'</b>'+
    (info ? '<small>'+escapeText(info)+'</small>' : '')+'</span>'+icon('right',16)+'</button>'
}
function dialog(title, body) {
  sheet.innerHTML = '<div class="sheet-header"><h2 id="sheet-title">'+title+'</h2>'+round('close','close','关闭')+'</div>'+body
  if (!sheet.open) sheet.showModal()
}
function draw() {
  const links = nav.map(([symbol,title],i) => '<button data-action="tab:'+i+'" '+(i===tab?'aria-current="page"':'')+'>'+icon(symbol)+title+'</button>').join('')
  $('#sidebar').innerHTML = '<div class="brand">'+logo+'家庭图书馆</div><nav>'+links+'</nav><div class="who">'+choice('settings','设置','settings')+'</div>'
  $('#tabs').innerHTML = links
  $('#header').innerHTML = '<span class="phone">'+round('settings','settings','设置')+'</span><h1>'+(query?'搜索结果':nav[tab][1])+'</h1>'+
    (query ? '<button class="soft" data-action="reset">退出搜索</button>' :
      '<button class="search" aria-label="搜索" data-action="search">'+icon('search',18)+'<span>搜索书库</span><kbd>⌘ K</kbd></button>'+
      '<button class="primary add" aria-label="添加" data-action="add">'+icon('plus',18)+'<span>添加</span></button>')
  $('#content').innerHTML = query ? results() : [shelf,directory,notes][tab]()
}
function shelf() {
  const resume = user.current.find(visible)
  const b = books[resume]
  const hero = filter || !b ? '' : '<button class="hero paper" data-action="read:'+resume+'">'+panorama+'<span class="frost"></span>'+
    '<span class="feature">'+cover(b)+'</span><span class="resume"><span class="eyebrow">'+icon('book',17)+'上次读到</span>'+
    '<span class="bigtitle">'+b.title+'</span><span class="byline">'+b.author+'　'+pageLabel(resume,position(resume))+'</span>'+
    '<span class="primary start">接着读'+icon('arrow',17)+'</span></span></button>'
  const ids = [library,user.current,user.wanted,user.finished,user.downloaded][filter].filter(visible)
  return hero+'<div class="section-head"><h2><button data-action="filter">'+filters[filter]+icon('expand',18)+'</button></h2><small>'+ids.length+' 本</small></div>'+
    (ids.length ? '<div class="cards">'+ids.map(id => {
      const b = books[id]
      return '<div class="tile"><button class="book" data-action="read:'+id+'">'+cover(b)+'<span class="caption"><strong>'+b.title+
        '</strong><small>'+b.author+'</small></span></button>'+round('more:'+id,'more',b.title+'的更多操作')+'</div>'
    }).join('')+'</div>' : '<p class="hint">这里暂时没有书。</p>'+mainButton('filter:0','查看全部藏书'))
}
function directory() {
  let steps = ['']
  if (path) for (const part of path.split('/')) steps.push([steps.at(-1),part].filter(Boolean).join('/'))
  const trail = steps.map(dir => '<button data-action="'+folderLink(dir)+'">'+(dir?escapeText(dir.split('/').at(-1)):'根目录')+'</button>').join(icon('right',14))
  const children = folders.filter(dir => dir && dir.split('/').slice(0,-1).join('/')===path)
  const items = children.map(dir => row(folderLink(dir),icon('folder',24),dir.split('/').at(-1))).join('')+
    library.filter(id => visible(id) && books[id].path===path).map(id =>
      '<div class="entry">'+row('read:'+id,cover(books[id]),books[id].title,books[id].author)+
      round('more:'+id,'more',books[id].title+'的更多操作')+'</div>').join('')+
    notes(n => n.path===path)
  return '<div class="crumbs">'+trail+'</div>'+(items || '<p class="hint">空文件夹。点右上角的「＋」添加文件。</p>')
}
function notes(include=()=>true) {
  return user.notes.map((n,i) => include(n) ? row('note:'+i,icon('note'),n.text,n.id==null?'独立笔记':books[n.id].title+' · '+pageLabel(n.id,n.page)) : '').join('')
}
function results() {
  const match = s => s.toLowerCase().includes(query.toLowerCase())
  const items = folders.filter(dir => dir && match(dir.split('/').at(-1))).map(dir => row(folderLink(dir),icon('folder'),dir)).join('')+
    library.filter(visible).map(id => {
      const b = books[id], page = b.pages.findIndex(p => p.some(match))
      if (match(b.title) || match(b.author)) return row('read:'+id,cover(b),b.title,b.path)
      return page<0 ? '' : row('jump:'+id+':'+page,cover(b),b.title,pageLabel(id,page))
    }).join('')+notes(n => match(n.text))
  return '<button class="soft" data-action="search">'+icon('search',16)+escapeText(query)+'</button>'+(items || '<p class="hint">没有找到匹配内容。</p>')
}

function read(id, page=position(id)) {
  current=id
  user.positions[id]=page
  if (!user.downloaded.includes(id)) user.downloaded.push(id)
  if (!user.finished.includes(id)) {
    user.wanted=user.wanted.filter(i => i!==id)
    user.current=[id,...user.current.filter(i => i!==id)]
  }
  const b=books[id], [chapter,...paragraphs]=b.pages[page]
  reader.innerHTML='<div class="toolbar">'+round('back','left','返回')+'<strong>'+b.title+'</strong>'+round('write','note','记笔记')+'</div>'+
    '<div class="reading-body"><article><h2>'+chapter+'</h2>'+paragraphs.map(s => '<p>'+s+'</p>').join('')+'</article></div>'+
    '<div class="reader-foot"><button data-action="prev" '+(page?'':'disabled')+'>'+icon('left',16)+'上页</button><small>示例节选　'+(page+1)+' / '+b.pages.length+
    '</small><button data-action="next" '+(page===b.pages.length-1?'disabled':'')+'>下页'+icon('right',16)+'</button></div>'
  if (!reader.open) reader.showModal()
  $('.reading-body').scrollTop=0
}
reader.onclose = () => {
  const scroll = window.scrollY
  draw()
  window.scrollTo(0,scroll)
}
function promptFor(title, field, label, submit) {
  dialog(title,'<form>'+field+'<button class="primary">'+label+'</button></form>')
  const control=sheet.querySelector('[name=value]')
  control.focus()
  sheet.querySelector('form').onsubmit = event => {
    event.preventDefault()
    const value=control.value.trim()
    if (value && submit(value)!==false) { sheet.close();draw() }
  }
}
function add() {
  const dir=tab===1 ? path : ''
  dialog('添加到「'+locationName(dir)+'」',choice('import','导入文件','down')+choice('new','新建文件夹','folder')+choice('write','新建笔记','note')+
    '<p class="hint outline">预览只使用示例文件，刷新后重置。</p>')
}
function importSample() {
  const candidates=books.filter(b=>!library.includes(b.id))
  dialog('导入示例文件',candidates.map(b => row('import:'+b.id,cover(b),b.title+'.pdf',b.author)).join('') ||
    '<p class="hint">示例已全部导入。刷新页面可重新体验。</p>')
}
function more(id) {
  const b=books[id]
  dialog(b.title,choice('info:'+id,'图书详情','book')+(tab!==1 || query ? choice('locate:'+id,'在文件夹中显示','folder') : '')+
    choice('move:'+id,'移动到…','arrow')+'<div class="outline danger">'+choice('trash:'+id,'移入回收站…','')+'</div>')
}
function info(id) {
  const b=books[id]
  dialog('图书详情','<div class="details">'+cover(b)+'<div><h2>'+b.title+'</h2><p>'+b.author+' · '+locationName(b.path)+'</p>'+
    mainButton('read:'+id,'打开阅读')+'</div></div><p class="summary">'+b.summary+'</p><div class="actions">'+
    ['current','wanted','finished'].map((key,i)=>'<button data-action="state:'+id+':'+i+'" aria-pressed="'+user[key].includes(id)+'">'+filters[i+1]+'</button>').join('')+'</div>')
}
function handle(action,id,index) {
  const b=books[id], dir=tab===1 ? path : ''
  switch (action) {
    case 'close': return sheet.close()
    case 'settings': return dialog('设置',choice('bin','回收站（'+trash.length+'）','')+'<p class="hint outline">精简导航预览 · 示例数据只在当前页面中有效。</p>')
    case 'bin': return dialog('回收站',trash.map(i=>choice('restore:'+i,'恢复《'+books[i].title+'》','back')).join('') || '<p class="hint">回收站是空的。</p>')
    case 'restore': trash.splice(trash.indexOf(id),1); break
    case 'tab': tab=id;query='';filter=0;break
    case 'reset': query='';break
    case 'folder': tab=1;query='';path=folders[id];break
    case 'locate': return handle('folder',folders.indexOf(b.path))
    case 'filter':
      if (id==null) return dialog('筛选',filters.map((name,i)=>choice('filter:'+i,name,'',i===filter)).join(''))
      filter=id; break
    case 'search':
      promptFor('搜索书库','<input name="value" aria-label="搜索关键词" placeholder="书名、作者、文件夹或正文" maxlength="64" required>','搜索',value=>{query=value;window.scrollTo(0,0)})
      sheet.querySelector('input').value=query
      return
    case 'add': return add()
    case 'import':
      if (id==null) return importSample()
      b.path=dir;library.unshift(id);filter=0
      if(tab===2)tab=0
      break
    case 'new': return promptFor('新建文件夹','<input name="value" aria-label="文件夹名称" placeholder="文件夹名称" maxlength="45" required><small role="alert"></small>','创建',name=>{
      const target=[dir,name].filter(Boolean).join('/')
      if (name.includes('/') || folders.includes(target)) {
        sheet.querySelector('small').textContent='请换一个不含斜线、未被占用的名称。'
        return false
      }
      folders.push(target);path=target;tab=1;window.scrollTo(0,0)
    })
    case 'write': return promptFor(reader.open?pageLabel(current,position(current)):'新建笔记',
      '<textarea name="value" aria-label="笔记内容" placeholder="写下想法…" required></textarea>','保存',text=>{
        user.notes.unshift(reader.open?{text,id:current,page:position(current)}:{text,path:dir})
        if(!reader.open && tab===0)tab=2
      })
    case 'note': {
      const n=user.notes[id]
      return dialog('笔记','<p class="summary" style="overflow-wrap:anywhere;white-space:pre-wrap">'+escapeText(n.text)+'</p>'+
        (n.id==null?'':mainButton('jump:'+n.id+':'+n.page,'回到《'+books[n.id].title+'》第 '+(n.page+1)+' 页')))
    }
    case 'more': return more(id)
    case 'info': return info(id)
    case 'state':
      for (const [i,key] of ['current','wanted','finished'].entries()) {
        user[key]=user[key].filter(n=>n!==id)
        if (i===index) user[key].unshift(id)
      }
      break
    case 'move':
      if (index==null) return dialog('移动到',folders.map((p,i)=>p===b.path?'':choice('move:'+id+':'+i,locationName(p),'folder')).join(''))
      b.path=folders[index];break
    case 'trash': return dialog('移入回收站？','<p class="hint">《'+b.title+'》可在设置的回收站中恢复。</p>'+mainButton('confirm:'+id,'移入回收站'))
    case 'confirm': trash.push(id);break
    case 'read': case 'jump':
      if (trash.includes(id)) return dialog('已移入回收站',choice('restore:'+id,'恢复《'+b.title+'》','back'))
      sheet.close();return read(id,index)
    case 'prev': return read(current,position(current)-1)
    case 'next': return read(current,position(current)+1)
    case 'back': return reader.close()
  }
  sheet.close()
  draw()
  if (['tab','folder','reset','filter'].includes(action)) window.scrollTo(0,0)
}
document.addEventListener('click', event=>{
  const target=event.target.closest('[data-action]')
  if(!target) return
  const [action,...args]=target.dataset.action.split(':')
  handle(action,...args.map(Number))
})
document.addEventListener('keydown', event=>{
  if(sheet.open)return
  if(reader.open) {
    if(event.key==='ArrowLeft' && position(current)>0) handle('prev')
    if(event.key==='ArrowRight' && position(current)+1<books[current].pages.length) handle('next')
  } else if((event.metaKey || event.ctrlKey) && event.key.toLowerCase()==='k') {
    event.preventDefault();handle('search')
  }
})
draw()
