const $=selector=>document.querySelector(selector)
const sheet=$('#sheet')
const safe=s=>String(s).replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;').replaceAll('"','&quot;')
let lib=initialLibrary(), page='home', genre='全部', layout='grid'
let night=false, size=19, notification, readerPanel='', activeId
const me=()=>lib.readers[lib.person]
const nav=[
  ['home','home','首页'],['all','books','全部藏书'],['family','people','家人推荐'],
  ['current','book','在读'],['wanted','mark','想读'],['finished','done','已读'],
  ['notes','note','我的摘记'],['downloaded','down','已下载']
]
const mine=nav.slice(3)
const mobileNav=[nav[0],['all','books','藏书'],['family','people','推荐'],['personal','user','我的']]
const findTitle=()=>page.startsWith('shelf') ? shelves[Number(page.slice(5))].name : nav.find(r=>r[0]===page)?.[2] || '我的阅读'
function flash(text){
  clearTimeout(notification)
  $('#toast').textContent=text
  $('#toast').classList.add('visible')
  notification=setTimeout(()=>$('#toast').classList.remove('visible'),2200)
}
const roundButton=(action,name,glyph,cls='')=>`<button class="round ${cls}" data-do="${action}" aria-label="${name}" title="${name}">${icon(glyph)}</button>`
function navLinks(rows,tab=false) {
  return rows.map(([key,glyph,label])=>{
    const selected=page===key || tab && (key==='personal'&&mine.some(n=>n[0]===page)||key==='all'&&page.startsWith('shelf'))
    const count=me()[key]?.length
    return `<button data-do="go:${key}" ${selected?'aria-current="page"':''}>${icon(glyph,tab?23:19)}${label}${!tab&&count!=null?`<small>${count}</small>`:''}</button>`
  }).join('')
}
function shelfLinks(){
  return shelves.map((s,i)=>`<button data-do="go:shelf${i}" ${page==='shelf'+i?'aria-current="page"':''}><span style="color:${s.color}">${icon('shelf',19)}</span>${s.name}</button>`).join('')
}
function memberButton(){
  return `<button class="member" data-do="switch">${portrait(lib.person)}<span>${people[lib.person]}<small>${lib.person?'家庭成员':'图书管理员'}</small></span>${icon('swap',17)}</button>`
}
function render(){
  $('#sidebar').innerHTML=`<div class="brand">${logo}家庭图书馆</div>
    <nav aria-label="图书馆">${navLinks(nav.slice(0,3))}
      <h3>我的阅读</h3>${navLinks(mine)}
      <h3>家庭书架</h3>${shelfLinks()}
    </nav>
    <div class="who">${memberButton()}${roundButton('storage','原件盘与原型设置','drive',lib.available?'':'warn')}</div>`
  $('#tabs').innerHTML=navLinks(mobileNav,true)
  const title=page==='home'?`${greeting()}，${people[lib.person]}`:findTitle()
  $('#header').innerHTML=`<button class="phone avatar-btn" data-do="switch" aria-label="切换成员">${portrait(lib.person)}</button>
    <h1>${safe(title)}</h1>
    <button class="search" data-do="search" aria-label="搜索书名、作者">${icon('search',18)}<span>搜索书名、作者</span><kbd>⌘ K</kbd></button>
    ${lib.person===0?`<button class="primary add" data-do="add" aria-label="添加图书">${icon('plus',18)}<span>添加图书</span></button>`:''}`
  const offline=!lib.available?`<button class="warning" data-do="storage">${icon('drive',18)}原件盘未连接，可阅读已下载的书 ${icon('right',15)}</button>`:''
  let body
  if(page==='home') body=home()
  else if(page==='personal') body=`<div class="personal">${memberButton()}<nav>${navLinks(mine)}<button data-do="storage">${icon('drive')}原件盘与原型设置</button></nav></div>`
  else if(page==='family') body=recommendations()
  else if(page==='notes') body=notes()
  else body=catalog()
  $('#content').innerHTML=offline+body
}
function greeting(){
  const hour=new Date().getHours()
  return hour<6?'夜深了':hour<12?'早上好':hour<14?'中午好':hour<18?'下午好':'晚上好'
}
function go(key){
  if(sheet.open) sheet.close()
  page=key;genre='全部'
  render()
  window.scrollTo(0,0)
}
const chapter=(b,p)=>`第${'一二三四五六'[p]}章　${b.pages[p][0]}`
const progress=(b,p)=>Math.round((p+1)/b.pages.length*100)
const bar=percent=>`<span class="bar"><i style="width:${percent}%"></i></span>`
const readable=id=>lib.available||me().downloaded.includes(id)
function hero(){
  const r=me(),id=r.current[0], b=books[id??lib.order[0]],p=r.positions[id]??0
  const percent=progress(b,p)
  return `<section class="hero paper">
    ${panorama}<div class="frost"></div>
    <button class="feature" data-do="detail:${b.id}" aria-label="${b.title}的详情">${cover(b)}</button>
    <div class="resume">
      <div class="eyebrow">${icon('book',18)}${id!=null?'继续阅读':'最近入藏'}</div>
      <button data-do="detail:${b.id}" class="bigtitle">${b.title}</button>
      <div class="byline">${b.author}<span>·</span>${id!=null?chapter(b,p):b.genre}</div>
      ${id!=null?`<div class="meter">${bar(percent)}${percent}%</div>`:''}
      <button class="primary start" data-do="${readable(b.id)?'read':'detail'}:${b.id}">${!readable(b.id)?'查看详情':id!=null?'接着读':'开始阅读'}${icon('arrow',17)}</button>
    </div>
  </section>`
}
const sectionHead=(title,key,link)=>`<div class="section-head"><h2>${title}</h2><button data-do="go:${key}">${link}${icon('right',15)}</button></div>`
function home(){
  return hero()+sectionHead('最近入藏','all','全部藏书')+cards(lib.order.slice(0,6),'recent')+
    sectionHead('家人推荐','family','查看全部')+recommendations(2)
}
function card(id,showProgress=false){
  const b=books[id], r=me(), p=r.positions[id]??0, active=r.current.includes(id)
  return `<button class="book" data-do="detail:${id}" aria-label="${b.title}，${b.author}">
    ${cover(b)}<span class="caption"><strong>${b.title}</strong><small>${b.author}${!lib.available?` · ${readable(id)?'已下载':'待连接'}`:''}</small></span>
    ${showProgress?`<span class="format">${b.format}</span>`:''}
    ${showProgress&&active?`<span class="meter">${bar(progress(b,p))}${progress(b,p)}%</span>`:''}
  </button>`
}
const cards=(ids,cls)=>`<div class="cards ${cls}">${ids.map(id=>card(id,cls!=='recent')).join('')}</div>`
function recommendations(limit){
  if(!lib.recommendations.length) return empty('还没有推荐','打开一本书的详情，写几句话推荐给家人。')
  return `<div class="recommendations">${lib.recommendations.slice(0,limit).map(({sender,id,text})=>{
    const b=books[id]
    return `<article><button class="rec" data-do="detail:${id}">${cover(b)}
      <span><span class="from">${portrait(sender)}${sender===lib.person?'我':people[sender]} 推荐了《${b.title}》</span><span class="quote">${safe(text)}</span></span></button>
      ${sender===lib.person&&!limit?`<button class="withdraw" data-do="withdraw:${id}">撤回推荐</button>`:''}</article>`
  }).join('')}</div>`
}
function empty(title,desc){
  return `<div class="empty">${icon('book',38)}<h2>${title}</h2><p>${desc}</p><button class="soft" data-do="go:all">浏览藏书</button></div>`
}
function catalog(){
  const ids=page==='all'?lib.order:page.startsWith('shelf')?shelves[Number(page.slice(5))].ids:me()[page]
  const categories=['全部',...new Set(ids.map(id=>books[id].genre))]
  const shown=ids.filter(id=>genre==='全部'||books[id].genre===genre)
  return `${page==='all'?`<nav class="phone shelves">${shelfLinks()}</nav>`:''}
    <div class="filters"><div class="pills">${categories.map(c=>`<button data-do="filter:${c}" aria-pressed="${c===genre}">${c}</button>`).join('')}</div>
    <span>${shown.length} 本</span>${roundButton('layout',layout==='grid'?'列表视图':'封面视图',layout==='grid'?'list':'grid')}</div>
    ${shown.length?cards(shown,layout):empty(`还没有${findTitle()}的书`,{current:'开始读一本书，下次就能从这里继续。',downloaded:'在图书详情中选择下载，断开原件盘后也能读。',wanted:'在图书详情中点「想读」，留给以后的自己。',finished:'读到最后一页，选择「标为已读」。'}[page]||'换一个分类看看。')}`
}
function notes(){
  const notes=me().notes
  return `<p class="privacy">${icon('lock',16)}仅 ${people[lib.person]} 可见</p>`+(notes.length?`<div class="annotations">${notes.map(({id,page,text})=>
    `<button data-do="note:${id}:${page}">${cover(books[id])}<span><small>${books[id].title} · ${chapter(books[id],page)}</small>${safe(text)}</span>${icon('right',18)}</button>`).join('')}</div>`:empty('还没有摘记','阅读时点笔记图标，随手记下想法。'))
}
function modal(title,body,cls='',back='close'){
  sheet.className=cls
  sheet.innerHTML=`<div class="sheet-header"><h2 id="sheet-title">${title}</h2>${roundButton(back,back==='close'?'关闭':'返回',back==='close'?'close':'left')}</div>${body}`
  if(!sheet.open) sheet.showModal()
  sheet.scrollTop=0
}
function detail(id){
  const b=books[id],r=me(),got=r.downloaded.includes(id),reading=r.current.includes(id),done=r.finished.includes(id),want=r.wanted.includes(id)
  const own=lib.recommendations.find(x=>x.id===id&&x.sender===lib.person)
  const p=r.positions[id]??0
  modal('图书详情',`<div class="details">
    ${cover(b)}<div><h2>${b.title}</h2><p>${b.author}　·　${b.genre}　·　${b.format}</p>
    ${reading?`<small>${chapter(b,p)}</small><div class="meter">${bar(progress(b,p))}${progress(b,p)}%</div>`:done?'<p>已读完</p>':''}
    <button class="primary" data-do="read:${id}" ${readable(id)?'':'disabled'}>${icon('book',18)}${!readable(id)?'原件暂不可用':done?'重新阅读':reading?'继续阅读':'开始阅读'}</button></div>
    </div>
    ${readable(id)?'':`<button data-do="storage" class="warning">请连接 MacDisk 后再试 ${icon('right',15)}</button>`}
    <p class="summary">${b.summary}</p>
    <div class="actions">
    ${reading||done?`<button data-do="finish:${id}">${icon('done',18)}${done?'移回在读':'标为已读'}</button>`:`<button data-do="want:${id}" aria-pressed="${want}">${icon('mark',17,want)}${want?'已想读':'想读'}</button>`}
    <button data-do="download:${id}" ${got||!lib.available?'disabled':''}>${icon(got?'check':'down',18)}${got?'已下载':'下载'}</button>
    <button data-do="share:${id}">${icon('send',17)}${own?'编辑推荐':'推荐给家人'}</button>
    </div>
    <div class="links">${shelves.map((s,i)=>s.ids.includes(id)?`<button data-do="go:shelf${i}">${icon('shelf',17)}${s.name}${icon('right',14)}</button>`:'').join('')}</div>`)
}
function share(id){
  const existing=lib.recommendations.find(x=>x.id===id&&x.sender===lib.person)
  modal('推荐给家人',`<form id="recommend" data-id="${id}">
    <h3>《${books[id].title}》</h3><label for="message">用一句话说说喜欢它的理由</label>
    <textarea id="message" name="message" maxlength="100" required placeholder="写一条新推荐…">${safe(existing?.text||'')}</textarea>
    <p class="hint">家人会看到你的名字、这本书和这段话。进度和摘记仍然保密。此演示仅在当前页面生效。</p>
    <button class="primary">${existing?'更新推荐':'发布推荐'}</button>
  </form>`,'',`detail:${id}`)
}
function switchMember(){
  modal('谁在阅读？',`<p class="hint">切换演示成员，查看同一本书各自的阅读位置。</p><div class="profiles">${people.map((p,i)=>`<button data-do="person:${i}">${portrait(i)}<strong>${p}</strong><small>${i?'家庭成员':'图书管理员'}</small>${lib.person===i?icon('check'):''}</button>`).join('')}</div><button class="text-btn" data-do="storage">${icon('drive',18)}原件盘与原型设置</button>`)
}
function storage(){
  modal('原件盘与原型设置',`<p class="hint">这里模拟全家共用一块原件盘。开关只影响本页，不会操作硬盘或连接服务器。</p>
    <div class="disk">${icon('drive',26)}<span><strong>MacDisk</strong><small>${lib.available?'已连接':'未连接'} · ${lib.order.length} 本家庭藏书</small></span><button class="soft" data-do="disk">${lib.available?'模拟断开':'模拟连接'}</button></div>
    <button class="text-btn" data-do="go:downloaded">${icon('down',18)}${people[lib.person]} 已下载 ${me().downloaded.length} 本 ${icon('right',16)}</button>
    <p class="hint">所有书目、格式、阅读片段和成员均为示例。刷新页面会恢复初始状态。</p>
    <button class="soft" data-do="reset">重置演示</button>`)
}
function add(){
  if(lib.person!==0) return
  if(!lib.available) return storage()
  const b=books[11]
  if(lib.order.includes(b.id)) return modal('图书已在藏书中',`<p class="hint">已根据文件内容找到这本示例书，保留原来的书目和阅读记录。</p><button class="primary" data-do="detail:11">查看《声音地图》</button>`)
  modal('添加图书',`<div class="details">${cover(b)}<div><h2>${b.title}</h2><p>${b.author}　·　${b.genre}　·　PDF</p><small>模拟选中的文件<br>声音地图.pdf</small></div></div>
    <p class="hint">将这本书放入家庭藏书，所有成员都能阅读。这里使用预置示例，不会访问你的文件。</p>
    <button class="primary" data-do="confirm-add">确认加入家庭藏书</button>`)
}
function search(){
  modal('搜索家庭藏书',`<input type="search" id="query" aria-label="书名或作者" placeholder="输入书名或作者" autocomplete="off"><div id="matches"></div>`,'search-modal')
  $('#query').focus();match('')
}
function match(text){
  const ids=lib.order.filter(i=>(books[i].title+' '+books[i].author).includes(text.trim()))
  $('#matches').innerHTML=ids.length?cards(ids,'list'):'<p class="hint">这次没有找到，试试缩短书名或输入作者。</p>'
}

function without(list,id){return list.filter(k=>k!==id)}
function begin(id,p){
  if(!readable(id)) return detail(id)
  const r=me()
  r.positions[id]=p??(r.finished.includes(id)?0:r.positions[id]??0)
  r.wanted=without(r.wanted,id)
  r.finished=without(r.finished,id)
  r.current=[id,...without(r.current,id)]
  activeId=id
  readerPanel=''
  drawReader()
}
function drawReader(){
  const id=activeId,b=books[id],r=me(),p=r.positions[id],parts=b.pages[p]
  const old=r.notes.find(n=>n.id===id&&n.page===p)
  const tools=`<div class="toolbar">
    ${roundButton('exit','退出阅读','back')}
    <strong id="sheet-title">${b.title}</strong>
    ${roundButton('chapters','目录','list')}
    <button class="round" aria-label="阅读设置" data-do="type">Aa</button>
    ${roundButton('write','我的摘记','note',old?'marked':'')}
  </div>`
  const body=`<div class="reading-body"><article style="font-size:${size}px">
    <small>第${'一二三四五六'[p]}章</small><h2>${parts[0]}</h2>
    ${parts.slice(1).map(s=>`<p>${s}</p>`).join('')}
    ${old?`<button class="my-note" data-do="write">${icon('lock',16)}<span>${safe(old.text)}</span></button>`:''}
    </article></div>`
  const foot=`<div class="reader-foot">
    <button data-do="prev" ${p===0?'disabled':''}>${icon('left',16)}上页</button>
    <div>${bar(progress(b,p))}<small>示例节选　${p+1} / ${b.pages.length}</small></div>
    ${p===b.pages.length-1?`<button data-do="finish:${id}">标为已读 ${icon('done',16)}</button>`:`<button data-do="next">下页${icon('right',16)}</button>`}
  </div>`
  let panel=''
  if(readerPanel==='chapters') panel=b.pages.map((_,i)=>`<button data-do="jump:${i}" ${p===i?'aria-current="page"':''}>${chapter(b,i)}</button>`).join('')
  if(readerPanel==='type') panel=`<div class="actions"><button data-do="smaller" ${size<=16?'disabled':''}>字号 −</button><button data-do="larger" ${size>=28?'disabled':''}>字号 ＋</button><button data-do="night">${icon(night?'sun':'moon',16)}${night?'白天':'夜晚'}</button></div>`
  if(readerPanel==='write') panel=`<form id="write"><label for="message">${icon('lock',15)}私密摘记 · 仅 ${people[lib.person]} 可见</label><textarea maxlength="500" id="message" name="message" required placeholder="记下这一页的想法…">${safe(old?.text??'')}</textarea><button class="primary">保存摘记</button></form>`
  sheet.className='reader'+(night?' night':'')
  sheet.innerHTML=tools+body+foot+(panel?`<section class="reader-tools">${roundButton('hide-panel','收起','close')}${panel}</section>`:'')
  if(panel) for(const el of sheet.querySelectorAll('.reader-foot,.reading-body,.toolbar')) el.inert=true
  if(!sheet.open) sheet.showModal()
  if(readerPanel==='write') $('#message').focus()
  else if(panel) $('.reader-tools button').focus()
  else {
    $('.reading-body').setAttribute('tabindex','0')
    $('.reading-body').focus()
  }
}
function exitReader(){
  sheet.close()
  readerPanel=''
  activeId=undefined
  render()
}
function readerAction(action,value){
  const r=me(),id=activeId,p=r.positions[id],last=books[id].pages.length-1
  if(readerPanel==='write'&&action!=='hide-panel') return
  if(action==='exit') return exitReader()
  if(action==='next'||action==='prev'||action==='jump'){
    if(action!=='jump'&&readerPanel) return
    const newPage=action==='jump'?value:p+(action==='next'?1:-1)
    if(newPage<0||newPage>last) return
    r.positions[id]=newPage;readerPanel=''
  }
  if(['write','type','chapters'].includes(action)) readerPanel=readerPanel===action?'':action
  if(action==='hide-panel') readerPanel=''
  if(action==='night') night=!night
  if(action==='larger') size=Math.min(28,size+2)
  if(action==='smaller') size=Math.max(16,size-2)
  drawReader()
}
function dispatch(raw){
  const [action,arg,pos]=raw.split(':'), id=Number(arg), r=me()
  if(activeId!=null&&action!=='finish') return readerAction(action,id)
  if(activeId!=null&&readerPanel) return
  switch(action){
    case 'go': return go(arg)
    case 'filter': genre=arg;return render()
    case 'layout': layout=layout==='grid'?'list':'grid';return render()
    case 'close': return sheet.close()
    case 'switch': return switchMember()
    case 'person': lib.person=id;night=false;size=19;return go('home')
    case 'storage': return storage()
    case 'disk': lib.available=!lib.available;render();return storage()
    case 'reset': lib=initialLibrary();night=false;size=19;layout='grid';return go('home')
    case 'add': return add()
    case 'confirm-add':
      if(lib.available&&lib.person===0&&!lib.order.includes(11)) lib.order.unshift(11)
      return go('all')
    case 'search': return search()
    case 'detail': return detail(id)
    case 'read': return begin(id)
    case 'note': return begin(id,Number(pos))
    case 'finish':
      if(r.finished.includes(id)){
        r.finished=without(r.finished,id);r.current.unshift(id)
      }else{
        r.current=without(r.current,id);r.finished.unshift(id)
      }
      return exitReader()
    case 'want':
      r.wanted=r.wanted.includes(id)?without(r.wanted,id):[id,...r.wanted]
      render();return detail(id)
    case 'download':
      if(lib.available&&!r.downloaded.includes(id)) r.downloaded.push(id)
      render();return detail(id)
    case 'share':return share(id)
    case 'withdraw':
      lib.recommendations=lib.recommendations.filter(x=>x.sender!==lib.person||x.id!==id)
      render();return flash('已撤回推荐')
  }
}
document.addEventListener('submit',event=>{
  event.preventDefault()
  const form=event.target, text=form.elements.message.value.trim()
  if(!text){form.elements.message.focus();return}
  if(form.id==='write'){
    const r=me(),id=activeId,page=r.positions[id]
    r.notes=[{id,page,text},...r.notes.filter(n=>n.id!==id||n.page!==page)]
    readerPanel='';drawReader()
  }else if(form.id==='recommend'){
    const sender=lib.person,id=Number(form.dataset.id)
    lib.recommendations=[{sender,id,text},...lib.recommendations.filter(x=>x.sender!==sender||x.id!==id)]
    go('family');flash('已加入家人推荐 · 仅限本页演示')
  }
})
document.addEventListener('click',event=>{
  const control=event.target.closest('button[data-do]')
  if(control) dispatch(control.dataset.do)
})
document.addEventListener('input',e=>{if(e.target.id==='query') match(e.target.value)})
sheet.addEventListener('cancel',e=>{
  if(activeId==null) return
  e.preventDefault()
  if(readerPanel) readerAction('hide-panel')
  else exitReader()
})
document.addEventListener('keydown',e=>{
  if(e.isComposing) return
  if((e.metaKey||e.ctrlKey)&&e.key==='k'&&!sheet.open){e.preventDefault();return search()}
  if(activeId!=null&&!readerPanel&&(e.key==='ArrowRight'||e.key==='ArrowLeft')){
    e.preventDefault();readerAction(e.key==='ArrowLeft'?'prev':'next')
  }
})
render()
