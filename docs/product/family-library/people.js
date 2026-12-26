// Design preview. All changes, including the correspondence log, live on this page only.
(() => {
'use strict'
Object.assign(paths, {
  folder:'M2 7V5q0-1 1-1h6l2 3h10q1 0 1 1v11q0 1-1 1H3q-1 0-1-1ZM2 10h20',
  discover:'M2 8 12 2l10 6H2zM5 11v7m5-7v7m4-7v7m5-7v7M3 21h18',
  expand:'m6 9 6 6 6-6', clock:'M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0M12 7v5l3 2',
  settings:'M4 7h5m5 0h6M4 17h10m5 0h1M14 7a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0ZM19 17a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0Z',
  place:'M20 10c0 5-8 12-8 12s-8-7-8-12a8 8 0 0 1 16 0ZM15 10a3 3 0 1 0-6 0 3 3 0 1 0 6 0Z',
  leaf:'M4 16C1 5 13 6 20 3c0 12-3 19-14 15m-3 3 12-12',
  circle:'M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0Z',
  copy:'M9 8H21V21H9zM15 5V2H3v13h3',
})
const $ = sel => document.querySelector(sel)
const esc = text => String(text ?? '').replaceAll('&','&amp;').replaceAll('<','&lt;')
  .replaceAll('>','&gt;').replaceAll('"','&quot;').replaceAll("'",'&#39;')
const sheet = $('#sheet')
const compact = matchMedia('(max-width: 1020px)')
const routes = [['books','书架'], ['folder','文件夹'], ['note','笔记'], ['discover','找书'], ['people','人物']]
const itemIDs = initialLibrary().order
const positions = {0:2}
const notes = [
  { title:'旧地图里的木桥', text:'去林场前，先找一本旧地图。把还能听到水声的地方都圈出来，回家后再按声音重新画一遍。', book:0, part:2 },
  { title:'书店的声音采集计划', text:'在同一个位置录三次，开店之前、散场以后，还有雨天。问问大家记得哪一种声音。' },
  { title:'读《造物之手》', text:'看过几十个杯把，才明白一个弧度也有许多种可能。', book:3, part:1 }
]
const profiles = [
  { name:'林岚', alias:'小岚', city:'杭州', job:'声音设计师', group:'山野读书会', level:'朋友',
    met:'去年秋天，许棠在运河边的读书会上介绍我们认识。',
    focus:'她在为杭州的老街做声音地图，正找老桥和水声的线索。',
    tags:['声音','地图','木桥','河流','邮局','录音','溪流'], ref:1,
    log:[['周二 · 微信','聊到旧地图上消失的桥。她想在入冬前录一段桥下的水声。'],['11 月 8 日 · 见面','在运河边试了新录音笔，她教我怎么滤掉风声。']] },
  { name:'许棠', alias:'小许', city:'上海', job:'独立书店主理人', group:'山野读书会', level:'好友',
    met:'三年前一起办过一次旧书交换会。', focus:'每个月策划一次共读，最近在收集写给远方朋友的信。',
    tags:['书店','信封','读书会','来信','回信','邮戳','书信'], log:[['上周六 · 见面','她推荐了《山间来信》，说第三节特别适合朗读。']] },
  { name:'陈序', alias:'小陈', city:'杭州', job:'建筑师', group:'大学同学', level:'好友',
    met:'大学时一起参加了摄影社。', focus:'正在做老街的建筑测绘，常常翻旧地图。',
    tags:['地图','建筑','旧城','木匠','木桥','测绘'], log:[['12 月 5 日 · 电话','想请他帮忙认一认照片上的老房子。']] },
  { name:'周宁', alias:'阿宁', city:'上海', job:'纪录片导演', group:'影像小组', level:'朋友',
    met:'在老电影放映后的讨论会上认识。', focus:'在拍最后几家胶片影院。', tags:['电影','胶片','放映','电影院','银幕'], log:[['11 月 25 日 · 见面','聊了《旧城放映室》里最后一排的故事。']] },
  { name:'陈禾', alias:'小陈', city:'深圳', job:'植物插画师', group:'自然观察', level:'有过互动',
    met:'上个月交换了两张手绘明信片。', focus:'在收集庭院植物和柑橘的地方品种。',
    tags:['植物','种子','果园','柑橘','树叶','橘树','翅果','梧桐'], log:[['11 月 19 日 · 微信','她分享了新画的橘树花。']] },
  { name:'苏楠', city:'杭州', job:'摄影师', group:'影像小组', level:'朋友',
    met:'在摄影工作坊一起冲洗过照片。', focus:'最近在拍海边的暮色。', tags:['摄影','黄昏','落日','海面','港口','海鸥','海岸','慢船'], log:[['10 月 7 日 · 见面','一起去看了海港摄影展。']] },
  { name:'唐一川', city:'北京', job:'陶艺师', group:'自然观察', level:'朋友',
    met:'一起上过半年陶艺课。', focus:'喜欢研究老手艺和日用器皿。', tags:['陶匠','陶艺','杯子','工坊','手艺人','修伞'], log:[['9 月 16 日 · 电话','讨论器物展的展陈方式。']] }
]
// Both directions use one link. A private association is never treated as an interaction.
const links = [
  {person:0, book:0, part:2, reason:'想和她聊聊', quote:books[0].pages[2][2]},
  {person:0, note:1, reason:'一起筹备'},
  {person:1, book:0, reason:'她推荐给我的'},
  {person:3, book:5, reason:'聊过这本书'},
  {person:6, note:2, reason:'上课时聊过'}
]
const promises = [
  {person:0, text:'把《山间来信》写木桥的那段发给她', book:0, part:2, when:'今天'},
  {person:1, text:'确认下次读书会的选书', when:'周日'}
]
let view = {tab:0}, historyStack = [], peopleFilter = '', list = false
let pending, receipt, timer, sequence = 0
const undone = []
const person = i => profiles[i]
const seal = i => '<span aria-hidden="true" class="seal c'+i%5+'">'+esc(person(i).name[0])+'</span>'
const button = (act, text, cls='action') => '<button class="'+cls+'" data-do="'+act+'">'+text+'</button>'
const round = (act, glyph, name) => '<button class="round" data-do="'+act+'" aria-label="'+esc(name)+'" title="'+esc(name)+'">'+icon(glyph)+'</button>'
const option = (act, glyph, text, checked=false) => button(act,icon(glyph,19)+'<span>'+esc(text)+'</span>'+(checked?icon('check',17):''),'option')
const line = (act, lead, title, sub='', end=icon('right',16)) =>
  button(act,lead+'<span><b>'+esc(title)+'</b>'+(sub?'<small>'+esc(sub)+'</small>':'')+'</span>'+end,'line')
const subtitle = text => '<h3 class="subhead">'+esc(text)+'</h3>'
const quiet = text => '<p class="quiet">'+esc(text)+'</p>'
const rule = '<hr class="rule">'
const empty = text => '<div class="empty">'+icon('leaf',30)+quiet(text)+'</div>'
function dialog(title, content, focus) {
  delete sheet.dataset.book
  sheet.innerHTML = '<div class="sheet-header"><h2 id="sheet-title">'+esc(title)+'</h2>'+round('close','close','关闭')+'</div>'+content
  if (!sheet.open) sheet.showModal()
  sheet.scrollTop = 0
  if (focus) $(focus)?.focus()
}
function notify(text, action='') {
  clearTimeout(timer)
  $('#feedback').innerHTML = '<span>'+esc(text)+'</span>'+action
  timer = setTimeout(() => $('#feedback').replaceChildren(),action ? 9000 : 3200)
}
function go(next, reset=false) {
  sheet.close()
  if (reset) historyStack = []
  else historyStack.push({...view,y:window.scrollY})
  view = next
  draw()
  window.scrollTo(0,0)
}
function back() {
  sheet.close()
  view = historyStack.pop() || {tab:view.tab}
  draw()
  window.scrollTo(0,view.y || 0)
  if (view.reopenBook!=null) {
    const id=view.reopenBook
    delete view.reopenBook
    showInfo(id)
  }
}
function bookLabel(id, part) {
  return books[id].title+(part==null ? '' : ' · '+(books[id].format==='PDF'?'第 '+(part+1)+' 页':'第 '+(part+1)+' 节')+'「'+books[id].pages[part][0]+'」')
}
const refKey = ref => ref.note!=null ? 'note:'+ref.note : ref.part==null ? 'info:'+ref.book : 'read:'+ref.book+':'+ref.part
const refName = ref => ref.note!=null ? notes[ref.note].title : bookLabel(ref.book,ref.part)
const refImage = ref => ref.note!=null ? '<span class="note-icon">'+icon('note',20)+'</span>' : cover(books[ref.book])
const sourceLine = ref => line(refKey(ref),refImage(ref),refName(ref),ref.reason || ref.quote || '回到原文')
const personLine = (i, sub, active=false) => '<div class="'+(active?'current':'')+'">'+line('person:'+i,seal(i),person(i).name,sub || [person(i).city,person(i).job || person(i).group].filter(Boolean).join(' · '))+'</div>'
const hasSource = (link,ref) => ref.note!=null ? link.note===ref.note : link.book===ref.book
const associated = ref => links.filter(l=>hasSource(l,ref))
function associatedSection(ref) {
  if (!authorized) return ''
  const items = associated(ref)
  const suffix = ref.note!=null?'n:'+ref.note:'b:'+ref.book+':'+(ref.part??'')
  return '<div class="apart"><h3>相关人物</h3>'+button('match:'+suffix,icon('people',18)+'想起谁')+'</div>'+
    (items.length?items.map(l=>personLine(l.person,l.reason+(l.part!=null?' · '+books[l.book].pages[l.part][0]:''))).join(''):quiet('可以记下谁推荐了它，或想找谁聊聊。'))
}

function draw() {
  const reading = view.read!=null || view.note!=null
  const detail = view.who!=null && (compact.matches || view.solo)
  const search = view.query!=null
  const name = search?'搜索结果':view.folder || routes[view.tab][1]
  const nav = routes.slice(0,authorized?5:4).map(([symbol,label],i)=>'<button data-do="tab:'+i+'" '+(view.tab===i&&!search?'aria-current="page"':'')+'>'+icon(symbol)+label+'</button>').join('')
  document.body.classList.toggle('reading', reading)
  $('#sidebar').innerHTML = '<div class="brand">'+logo+'家庭图书馆</div><nav aria-label="主导航">'+nav+'</nav><div class="who">'+option('settings','settings','设置')+'</div>'
  $('#tabs').innerHTML = nav
  document.title = (reading?(view.read!=null?books[view.read].title:notes[view.note].title):name)+' · 家庭图书馆'
  if (reading) return renderReading()
  const roster = view.tab===4
  const header = $('#header')
  if (search) {
    header.innerHTML = '<h1>搜索结果</h1><div class="search edit">'+icon('search',18)+'<input id="query" type="search" value="'+esc(view.query)+'" aria-label="搜索" placeholder="搜书、笔记或人物"></div>'+button('back','取消')
    if (!authorized) $('#query').placeholder='搜书、笔记'
    $('#query').oninput = e => { view.query=e.target.value; renderResults() }
    renderResults()
    return
  }
  const lead = detail || view.folder ? button('back',icon('left',18)+(detail?'返回':'上一级')):'<span class="phone">'+round('settings','settings','设置')+'</span>'
  header.innerHTML = lead+(detail?'<h1></h1>'+button('capture:'+view.who,icon('plus',18)+'记一笔','primary') :
    '<h1>'+esc(name)+'</h1>'+ (view.tab===3?'':'<button class="search" data-do="search" aria-label="搜索">'+icon('search',18)+
    '<span>'+(roster?'搜人名、城市或聊过的事':'搜书名、作者、文件夹或正文')+'</span><kbd>⌘ K</kbd></button>'+
    '<button class="primary add" data-do="'+(roster?'capture':'add')+'" aria-label="'+(roster?'记一笔':'添加')+'">'+icon('plus',20)+'<span>'+(roster?'记一笔':'添加')+'</span></button>'))
  $('#content').innerHTML = detail ? profile(view.who,true) : [shelf,folders,notebook,discover,rosterPage][view.tab]()
}
function shelf() {
  const current = books[0]
  const hero = '<button class="hero paper" data-do="read:0">'+panorama+'<span class="feature">'+cover(current)+'</span><span class="resume">'+
    '<span class="eyebrow">'+icon('book',17)+'上次读到</span><span class="bigtitle">'+current.title+'</span><span class="byline">'+current.author+
    ' · 第 '+(positions[0]+1)+' / '+current.pages.length+' 节</span><span class="primary start">接着读'+icon('arrow',17)+'</span></span></button>'
  const ids = itemIDs.filter(i=>!view.filter || books[i].format===view.filter)
  return hero+'<div class="section-head"><h2>'+button('shelf-filter',(view.filter || '全部藏书')+icon('expand',17))+'</h2><small>'+ids.length+' 项</small>'+
    round('layout',list?'grid':'list',list?'封面视图':'列表视图')+'</div><div class="'+(list?'list':'cards')+'">'+ids.map(id=>
      '<div class="tile">'+button('read:'+id,cover(books[id])+'<span class="caption"><strong>'+books[id].title+'</strong><small>'+books[id].author+'</small></span>','book')+
      round('info:'+id,'more',books[id].title+'的更多操作')+'</div>').join('')+'</div>'
}
function folders() {
  return view.folder ? itemIDs.filter(i=>books[i].genre===view.folder).map(i=>line('read:'+i,cover(books[i]),books[i].title,books[i].author)).join('')
    : [...new Set(itemIDs.map(i=>books[i].genre))].map(genre=>line('folder:'+genre,icon('folder',24),genre,itemIDs.filter(i=>books[i].genre===genre).length+' 本')).join('')
}
function notebook() {
  return notes.map((n,i)=>line('note:'+i,icon('note',22),n.title,n.book!=null?bookLabel(n.book,n.part):n.text)).join('')
}
function discover() {
  return subtitle('外置书源 · 示例')+line('discover-info',cover(books[11]),books[11].title,books[11].author+' · '+books[11].format)+quiet('找书只查外置书源。这个预览不连接网络。')
}
function renderReading() {
  const isNote = view.note!=null
  const n = notes[view.note], b = books[view.read], part = view.part
  const src = isNote?'n:'+view.note:'b:'+view.read+':'+part
  $('#header').innerHTML = button('back',icon('left',18)+'返回')+'<strong>'+esc(isNote?n.title:b.title)+'</strong>'+round('reading-menu:'+src,'more','更多操作')
  if (isNote) {
    $('#content').innerHTML = '<article><h2>'+esc(n.title)+'</h2><p>'+esc(n.text)+'</p>'+(n.book!=null?sourceLine(n):'')+
      '<div class="related">'+associatedSection({note:view.note})+'</div></article>'
  } else {
    positions[view.read] = part
    const [heading,...paragraphs] = b.pages[part]
    const location = b.format==='PDF'?'页':'节'
    $('#content').innerHTML = '<article><small>'+b.author+'　·　第 '+(part+1)+' '+location+'</small><h2>'+heading+'</h2>'+
      paragraphs.map(text=>'<p>'+esc(text)+'</p>').join('')+'</article><div class="reader-foot">'+
      (part>0?button('turn:'+(part-1),icon('left',16)+'上一'+location):'<span></span>')+'<small>'+(part+1)+' / '+b.pages.length+'</small>'+
      (part<b.pages.length-1?button('turn:'+(part+1),'下一'+location+icon('right',16)):button('back','读完了'))+'</div>'
  }
}
function showInfo(id) {
  const b = books[id]
  dialog('图书详情','<div class="details">'+cover(b)+'<div><h2>'+b.title+'</h2><p>'+b.author+' · '+b.format+'</p>'+
    button('read:'+id,'打开阅读','primary')+'</div></div><p class="hint">'+b.summary+'</p>'+
    (authorized ? rule+associatedSection({book:id})+option('recommended:'+id,'book','记下推荐人') : ''))
  sheet.dataset.book = String(id)
}
function rosterPage() {
  if (!profiles.length) return '<div class="empty">'+icon('people',36)+'<h2>记下你认识的第一个人</h2>'+
    '<p>一句话就够了，想起更多时再补上。</p>'+button('capture','记一笔','primary')+
    (undone.length?'<br>'+button('records','查看待整理'):'')+'</div>'
  const all = profiles.map((_,i)=>i)
  const ids = all.filter(i=>!peopleFilter || [person(i).city,person(i).group].includes(peopleFilter))
  const selected = ids.includes(view.who)?view.who:ids[0]
  const due = promises.filter(p=>!p.done && !p.snoozed && ids.includes(p.person))
  const next = due[0]
  const prompt = !next?'':button('todo',icon('clock',18)+'<span><b>近期约定 · '+due.length+' 件</b><small>'+
    esc(due.slice(0,2).map(t=>t.when+' · '+person(t.person).name).join('　'))+'</small></span>'+icon('right',16),'next')
  const index = '<div class="index">'+prompt+'<div class="section-head"><h2>'+button('roster-filter',esc(peopleFilter || '全部人物')+icon('expand',16))+
    '</h2><small>'+ids.length+' 人</small>'+round('people-menu','more','人物的更多操作')+'</div>'+
    ids.map(i=>personLine(i,'',!compact.matches && i===selected)).join('')+'</div>'
  return '<div class="spread">'+index+(!compact.matches && selected!=null?profile(selected,false):'')+'</div>'
}
function profile(i,solo) {
  const p = person(i)
  const todo = promises.filter(t=>t.person===i && !t.done)
  const sources = links.filter(l=>l.person===i)
  const introduced = profiles.flatMap((x,j)=>x.ref===i?[j]:[])
  return '<section class="profile"><div class="identity">'+seal(i)+'<div><h2>'+esc(p.name)+'</h2><small>'+
    esc([p.city,p.job,p.group].filter(Boolean).join(' · ') || '新认识的人')+'</small></div>'+round('person-info:'+i,'more','查看人物资料')+'</div>'+
    '<div class="memory">'+(p.met?'<p>'+esc(p.met)+'</p>':'')+(p.focus?'<p>'+esc(p.focus)+'</p>':'')+'</div>'+
    (todo.length?'<div class="commitment">'+todo.map(t=>line('task:'+promises.indexOf(t),icon('circle',20),t.text,t.snoozed?'已延后 7 天':'答应过的事 · '+t.when)).join('')+'</div>':'')+
    '<div class="apart"><h3>书与笔记</h3>'+button('link-source:'+i,icon('plus',16)+'关联')+'</div>'+
    (sources.length?sources.map(sourceLine).join(''):quiet('可以记下对方推荐的书，或一起讨论过的笔记。'))+
    '<div class="apart"><h3>最近往来</h3>'+(solo?'':button('capture:'+i,icon('note',17)+'追加一句'))+'</div>'+
    (p.log.map(([at,text])=>'<div class="moment"><small>'+esc(at)+'</small><p>'+esc(text)+'</p></div>').join('')||quiet('还没有往来记录。'))+
    (p.ref!=null?subtitle('引荐人')+personLine(p.ref):'')+
    (introduced.length?subtitle('经'+esc(p.name)+'认识')+introduced.map(j=>personLine(j)).join(''):'')+'</section>'
}
function renderResults() {
  const query = view.query.trim()
  const scope = view.scope || '全部'
  const wantsPeople = /^(我要见|帮我回忆一下|谁推荐|下周去)|见谁|在哪|做什么/.test(query)
  const term = query.replace(/^(我要见|帮我回忆一下|下周去|谁推荐了?)|[？?]|见谁|在哪(里)?|是?做什么的?|[《》]/g,'').trim()
  const match = x => String(x||'').toLowerCase().includes(term.toLowerCase())
  const bookHits = itemIDs.filter(i=>match(books[i].title)||match(books[i].author)|| (books[i].format==='PDF' && books[i].pages.flat().some(match)))
  const noteHits = notes.flatMap((n,i)=>match(n.title)||match(n.text)?[i]:[])
  const recs = links.filter(l=>l.book!=null && l.reason.includes('推荐') && match(books[l.book].title))
  const found = !authorized?[]:profiles.flatMap((p,i)=>{
    const field = [p.name,p.alias,p.city,p.group,p.job,...p.tags,p.focus,...p.log.map(e=>e[1])].find(v=>v && match(v))
    const ref = links.find(l=>l.person===i && match(refName(l)))
    if (query.startsWith('谁推荐')?!recs.some(l=>l.person===i):!field && !ref) return []
    return [{i,reason:query.startsWith('谁推荐')?'推荐了《'+books[recs.find(l=>l.person===i).book].title+'》':
      [p.name,p.alias,p.city].includes(field)?[p.city,p.job].filter(Boolean).join(' · '):field || refName(ref)}]
  })
  const groups = {人物:found,图书:bookHits,笔记:noteHits}
  const count = found.length+bookHits.length+noteHits.length
  const filters = ['全部','图书','笔记','人物'].slice(0,authorized?4:3).map(key=>button('scope:'+key,key+' '+(key==='全部'?count:groups[key].length),key===scope?'active':'')).join('')
  let html = '<div class="scopes">'+filters+'</div>'
  if (!query) {
    html += subtitle('试试这样找')+(authorized && !emptyTrial?['林岚','谁推荐了《山间来信》','下周去杭州见谁','小陈','木桥']:['山间来信','造物之手']).map(q=>option('try:'+q,'search',q)).join('')
  } else {
    const personGroup = found.length && ['全部','人物'].includes(scope) ? subtitle('人物')+found.map(({i,reason})=>personLine(i,reason)).join(''):''
    let docs = ''
    if (bookHits.length && ['全部','图书'].includes(scope)) docs += subtitle('图书')+bookHits.map(i=>{
      const page = books[i].format==='PDF'?books[i].pages.findIndex(p=>p.some(match)):-1
      return line('read:'+i+(page>=0?':'+page:''),cover(books[i]),books[i].title,books[i].author+(page>=0?' · 第 '+(page+1)+' 页':''))
    }).join('')
    if (noteHits.length && ['全部','笔记'].includes(scope)) docs += subtitle('笔记')+noteHits.map(i=>line('note:'+i,icon('note'),notes[i].title,notes[i].text)).join('')
    const priority = wantsPeople || view.tab===4 || found.some(({i})=>[person(i).name,person(i).alias].includes(term))
    html += (priority?personGroup+docs:docs+personGroup) || empty('没有找到匹配的内容。试试名字、城市或书名。')
  }
  $('#content').innerHTML=html
}

// Explicit recording is separate from browsing and external search.
function capture(i, text='') {
  pending = {i,text}
  dialog(i==null?'记一笔':'记给'+person(i).name,
    '<textarea id="raw" maxlength="600" aria-label="记录原文" placeholder="'+(i==null?'认识了谁，和谁聊过什么…':'你们聊了什么…')+'">'+esc(text)+'</textarea>'+
    '<div class="apart">'+quiet('只在我的设备间同步')+button('save','记下','primary')+'</div>'+
    (i==null?subtitle('试一句')+option('example:0','plus','今天认识了程野，杭州，做建筑摄影')+
      (emptyTrial?'':option('example:1','people','昨天和小陈喝咖啡，聊了旧地图')+option('example:2','note','今天和林岚在桥边录了水声')):'')+
    rule+quiet('设计预览使用示例规则。内容只在当前页面保留，刷新即清空。'),'#raw')
}
function saveInput() {
  const raw = $('#raw').value.trim()
  if (!raw) return $('#raw').focus()
  pending.text = raw
  if (pending.i!=null) return writeLog(pending.i)
  const ids = profiles.flatMap((p,i)=>[p.name,p.alias].some(s=>s && raw.includes(s))?[i]:[])
  if (/删除|删掉|移除/.test(raw)) {
    dialog('查找人物',quiet('这句话不会删除资料。')+ids.map(i=>personLine(i)).join('')+button('revise','修改原文'))
    return
  }
  if (ids.length===1) return writeLog(ids[0])
  if (ids.length>1) return dialog('你说的是哪一位？',quiet(raw)+ids.map(i=>
    line('pick:'+i,seal(i),person(i).name,[person(i).city,person(i).job,person(i).group].filter(Boolean).join(' · '))).join('')+option('new-person','plus','是另一个人')+option('revise','note','修改原文'))
  const match = raw.match(/^(?:今天|昨天)?(?:刚)?(?:新)?认识了?([\u4e00-\u9fff]{2,4})(?:[，,。 ]|$)/)
  if (match) return createPerson(match[1])
  manualPerson()
}
function manualPerson() {
  dialog('补一个名字',quiet(pending.text)+'<input id="name" maxlength="24" aria-label="姓名" placeholder="姓名或称呼">'+
    '<div class="apart">'+button('revise','修改原文')+button('create','记为新人','primary')+'</div>','#name')
}
function createPerson(name) {
  if (!name) return $('#name').focus()
  const text = pending.text
  const [,city,job] = text.split(/[，,]/)
  const p = {name,city:city?.trim() || '',job:job?.trim() || '',level:'有过互动',tags:[],met:text,log:[]}
  profiles.push(p)
  peopleFilter=''
  const i=profiles.indexOf(p)
  saveReceipt(i,true,undefined,text)
}
function writeLog(i) {
  const entry = [pending.text.startsWith('昨天')?'昨天 · 补记':'今天 · 记录',pending.text]
  person(i).log.unshift(entry)
  saveReceipt(i,false,entry,pending.text)
}
function saveReceipt(i,created,entry,text) {
  receipt = {i,created,entry,text,sequence:++sequence}
  go({tab:4,who:i},true)
  notify('已'+(created?'记下 ':'追加到 ')+person(i).name,button('undo','撤销')+button('records','回执'))
}
function undo() {
  if (!receipt || sequence!==receipt.sequence) return dialog('无法撤销',quiet('已有更新，保留后来的改动。'))
  const {i,created,text,entry} = receipt
  if (created) profiles.splice(i,1)
  else person(i).log.splice(person(i).log.indexOf(entry),1)
  receipt = undefined
  undone.push(text)
  go({tab:4},true)
  notify('已撤销，原文保留在待整理',button('records','查看'))
}
function records() {
  dialog('记录与待整理',(receipt?subtitle('最近一次写入')+quiet(receipt.text)+button('undo','撤销写入'):'')+
    (undone.length?subtitle('待整理')+undone.map((s,i)=>line('retry:'+i,icon('note'),s,'重新整理')).join(''):'')+
    (!receipt&&!undone.length?quiet('还没有待整理的记录。'):''))
}

// The prototype ranks its fictional profiles by explicit topic overlap. It never sends anything.
function matchSource(ref, all=false) {
  const b = books[ref.book]
  const text = ref.quote || (ref.note!=null?notes[ref.note].text:ref.part!=null?b.pages[ref.part].slice(1).join(' '):b.title+b.summary)
  const hits = profiles.map((p,i)=>({i,tags:p.tags.filter(tag=>text.includes(tag))}))
    .filter(hit=>all || hit.tags.length).sort((a,b)=>b.tags.length-a.tags.length)
  const quote = ref.quote || (ref.part!=null?bestPassage(ref,hits[0]?.tags||[]):text)
  pending = {ref,text,all}
  dialog(all?'选择人物':'想起谁',
    '<div class="source">'+refImage(ref)+'<div><b>'+esc(refName(ref))+'</b>'+quiet(quote)+'</div></div>'+
    (hits.length ? subtitle(all?'全部人物':'也许想和他们聊聊') : quiet('暂时没有合适的人，可以自己选。'))+
    hits.slice(0,all?undefined:5).map(({i,tags})=>line('choose:'+i,seal(i),person(i).name,
    (tags.length?'相关话题「'+tags.join('、')+'」 · ':'')+(person(i).focus || person(i).job || '新认识的人'))).join('')+
    (!profiles.length?option('capture','plus','记下第一个人'):all?'':option('all-people','people','自己选一个人')))
}
function bestPassage(ref,tags) {
  const score = paragraph => tags.filter(t=>paragraph.includes(t)).length
  return books[ref.book].pages[ref.part].slice(1).sort((a,b)=>score(b)-score(a))[0]
}
function choosePerson(i) {
  const ref = pending.ref
  pending.i=i
  const match = links.find(l=>l.person===i && hasSource(l,ref) && l.part===ref.part)
  const task = promises.find(t=>!t.done && t.person===i && ref.book!=null && t.book===ref.book && t.part===ref.part)
  pending.task = task
  const quote = ref.quote || (ref.part!=null?bestPassage(ref,person(i).tags):'')
  const greeting = ref.note!=null?'我整理了「'+refName(ref)+'」这篇笔记，想到你，想听听你的看法。':
    '读《'+books[ref.book].title+'》时想到了你。'+(quote?'有一段写得真好，“'+quote+'”':'有机会一起聊聊这本书吧。')
  dialog('和'+person(i).name+'聊聊','<div class="source">'+refImage(ref)+'<div><b>'+esc(refName(ref))+'</b>'+
    quiet(task?'你答应过把这段发给对方。':'不会发送消息或附上原文件。')+'</div></div>'+
    (match?quiet('已关联到'+person(i).name+'的「书与笔记」。'):option('remember','mark','先记在人物页，留到下次聊'))+
    rule+'<label for="greeting">开场白</label><textarea id="greeting">'+esc(greeting)+'</textarea>'+
    '<div class="apart">'+button('copy',icon('copy',16)+'复制文字')+button('shared',task?'已分享，完成约定':'我已分享','primary')+'</div>'+
    '<p class="quiet" id="copy-status">复制不会记为已经联系。</p>'+button('choose-again',icon('left',16)+'重新选人'))
}
function linkSource(i,ref,reason) {
  const match = links.find(l=>l.person===i && hasSource(l,ref) && l.part===ref.part)
  if (!match) links.unshift({person:i,...ref,reason})
  else if (!match.reason.includes(reason)) {
    if (reason==='已分享' && match.reason.startsWith('想和')) match.reason = reason
    else match.reason += ' · '+reason
  }
  sequence++
}
function shareDone() {
  const {i,ref,task}=pending
  const reason = ref.note!=null?'分享了笔记「'+refName(ref)+'」':'分享了《'+books[ref.book].title+'》'+(ref.part!=null?'里的「'+books[ref.book].pages[ref.part][0]+'」':'')
  linkSource(i,ref,'已分享')
  person(i).log.unshift(['今天 · 分享',reason])
  if (task) task.done = true
  done('已记入'+person(i).name+'的往来'+(task?'，约定已完成':''),button('person:'+i,'查看'))
}
function done(text,action) {
  sheet.close()
  draw()
  notify(text,action)
}
function taskDialog(index) {
  const t = promises[index]
  const name = person(t.person).name
  dialog(name+' · '+(t.snoozed?'已延后':t.when),'<p class="task-text">'+esc(t.text)+'</p>'+
    (t.book!=null?sourceLine(t)+option('task-match:'+index,'send','准备分享的文字'):'')+
    option('complete:'+index,'done','已完成，记入往来')+(!t.snoozed?option('later:'+index,'clock','延后 7 天'):'')+
    option('person:'+t.person,'user','查看'+name))
}
function directoryFilter(field, name) {
  const options = [...new Set(profiles.map(p=>p[field]).filter(Boolean))]
  dialog(name,option('filter:','people','全部人物',!peopleFilter)+options.map(v=>option('filter:'+v,field==='city'?'place':'people',v,peopleFilter===v)).join(''))
}

let authorized=true, emptyTrial=false
function emptyStart() {
  profiles.length=links.length=promises.length=undone.length=0
  pending=receipt=undefined
  peopleFilter=''
  emptyTrial=true
  go({tab:4},true)
}
function settings() {
  dialog('设置',option('theme',document.documentElement.classList.contains('dark')?'sun':'moon','切换日间与夜晚')+
    option('device','lock',authorized?'预览未授权的设备':'返回我的设备')+
    quiet(authorized?'我的设备可以查看人物和私人关联。':'未授权设备只显示原有书库，人物和相关提示一起隐藏。')+
    rule+(authorized?option('privacy','leaf','模型处理 · 仅本地')+option(emptyTrial?'reset':'empty',emptyTrial?'people':'user',emptyTrial?'重新载入示例人物':'试用空白人物库'):'')+
    quiet('交互设计预览 · 仅用虚构数据模拟两种可见范围。未连接书库、设备授权服务或外部模型。刷新页面可重置。'))
}
function perform(action) {
  const [cmd,a,b,c] = action.split(':')
  const i = a==null?undefined:Number(a)
  const ref = a==='n'?{note:+b}:{book:+b,...(c?{part:+c}:{})}
  switch (cmd) {
    case 'close': return sheet.close()
    case 'back': return back()
    case 'tab': peopleFilter=''; return go({tab:i},true)
    case 'settings': return settings()
    case 'privacy': return dialog('模型处理',quiet('当前仅在本机整理人物和匹配话题。外部模型默认关闭。')+
      subtitle('假如要向外部模型请求开场白')+quiet('先核对收件方和处理后的内容。如果还认得出是谁，就留在本机。')+
      option('redaction','lock','查看一条例子的脱敏结果')+button('settings','返回设置'))
    case 'redaction': return dialog('发送前核对 · 示例',subtitle('原文只在本机')+quiet('林岚在杭州为老街录音，微信是 [示例账号]。我想和她聊聊《山间来信》里的木桥。')+
      subtitle('处理后的片段')+quiet('对方喜欢采集声音。请用“木桥下的水声”写一句简短的问候。')+
      rule+quiet('预览没有配置外部服务，不能发送。')+button('settings','保持仅本地','primary'))
    case 'empty': return dialog('试用空白人物库',quiet('重新开始将重置本次预览里的人物与往来。示例书架和笔记仍会保留。')+button('begin-empty','从空库开始','primary'))
    case 'begin-empty': return emptyStart()
    case 'reset': return location.replace(location.pathname+'?demo=1')
    case 'theme': document.documentElement.classList.toggle('dark'); return settings()
    case 'device':
      authorized=!authorized
      $('#feedback').replaceChildren()
      pending=undefined
      peopleFilter=''
      return go({tab:0},true)
    case 'search': go({tab:view.tab,query:'',scope:view.tab===4?'人物':'全部'}); return $('#query').focus()
    case 'scope': view.scope=a; return renderResults()
    case 'try': view.query=a; draw(); return $('#query').focus()
    case 'add': return dialog('添加',quiet('添加到「'+(view.folder||'根目录')+'」')+option('sample','down','导入文件')+option('sample','note','新建笔记')+
      option('tab:3','discover','从外置书源拉取')+option('sample','folder','新建文件夹')+
      (authorized?rule+option('capture','people','记一笔人物往来')+quiet('只存入我的人物，不放入文件夹。'):''))
    case 'sample': return dialog('书库操作',quiet('预览只演示人物和已有资料的互动。导入、创建文件等操作请在原生 App 使用。'))
    case 'discover-info': return dialog('声音地图',quiet('这本书还在外置书源中。入藏前不参与人物匹配。'))
    case 'shelf-filter': return dialog('筛选藏书',['','PDF','EPUB'].map(x=>option('format:'+x,'books',x || '全部藏书',(view.filter||'')===x)).join(''))
    case 'format': sheet.close(); view.filter=a; return draw()
    case 'layout': list=!list; return draw()
    case 'folder': return go({tab:1,folder:a})
    case 'read': return go({tab:view.tab,read:i,part:b!=null?+b:positions[i]||0})
    case 'turn': view.part=i; draw(); return window.scrollTo(0,0)
    case 'info': return showInfo(i)
    case 'recommended': {
      const candidates=profiles.flatMap((p,k)=>links.some(l=>l.person===k && l.book===i && l.reason.includes('推荐'))?[]:
        [line('recommender:'+i+':'+k,seal(k),p.name,[p.city,p.job].filter(Boolean).join(' · '))])
      return dialog('谁推荐了《'+books[i].title+'》？',quiet('仅自己可见，书架上的推荐语保持原样。')+
        candidates.join('')+(profiles.length?'':option('capture','plus','先记下这个人'))+button('info:'+i,'返回图书详情'))
    }
    case 'recommender':
      linkSource(+b,{book:i},'对方推荐给我的')
      draw()
      return showInfo(i)
    case 'note': return go({tab:view.tab,note:i})
    case 'reading-menu': {
      const selected = window.getSelection()
      const quote = selected?.rangeCount && $('article').contains(selected.anchorNode) && $('article').contains(selected.focusNode)
        ? selected.toString().trim().slice(0,350):''
      pending = {quote}
      return dialog(refName(ref), (authorized?option('match-reading:'+a+':'+b+':'+(c??''),'people',quote?'这段文字让我想起谁':'想起谁'):'')+
        (a==='b'?option('info:'+b,'book','图书详情'):'')+option('back','back','返回'))
    }
    case 'match-reading': return matchSource({...ref,quote:pending?.quote})
    case 'match': return matchSource(ref)
    case 'choose-again': return matchSource(pending.ref,pending.all)
    case 'all-people': return matchSource(pending.ref,true)
    case 'choose': return choosePerson(i)
    case 'remember':
      linkSource(pending.i,pending.ref,'想和对方聊聊')
      return done('已记在'+person(pending.i).name+'的书与笔记里',button('person:'+pending.i,'查看'))
    case 'copy': {
      const field = $('#greeting'),status = $('#copy-status')
      if (navigator.clipboard) navigator.clipboard.writeText(field.value).then(()=>status.textContent='文字已复制，还没有记为联系。').catch(()=>{field.select();status.textContent='已选中文字，请手动复制。'})
      else { field.select();status.textContent='已选中文字，请手动复制。' }
      return
    }
    case 'shared': return shareDone()
    case 'person': {
      if (sheet.open && sheet.dataset.book) view.reopenBook=+sheet.dataset.book
      if (view.tab===4 && !view.solo && view.query==null && view.read==null && view.note==null && !compact.matches) {
        sheet.close()
        if (peopleFilter && ![person(i).city,person(i).group].includes(peopleFilter)) peopleFilter=''
        view.who=i
        draw()
        window.scrollTo(0,0)
      } else go({tab:4,who:i,solo:true})
      return
    }
    case 'people-menu': return dialog('人物',option('todo','clock','答应过的事')+option('records','note','记录与待整理')+
      option('city','place','按城市找人')+option('group','people','按圈子找人'))
    case 'roster-filter': return dialog('筛选人物',option('filter:','people','全部人物',!peopleFilter)+option('city','place','按城市')+option('group','people','按圈子'))
    case 'city': return directoryFilter('city','按城市')
    case 'group': return directoryFilter('group','按圈子')
    case 'filter': peopleFilter=a; return go({tab:4},true)
    case 'person-info': {
      const p=person(i)
      return dialog(p.name,[['称呼',p.alias],['所在城市',p.city],['圈子',p.group],['关系',p.level],['共同话题',p.tags.join('、')]].filter(v=>v[1])
        .map(([k,v])=>'<div class="apart attr"><small>'+k+'</small><span>'+esc(v)+'</span></div>').join('')+rule+
        option('capture:'+i,'note','记一笔')+option('link-source:'+i,'book','关联书或笔记'))
    }
    case 'link-source': {
      const available = [...itemIDs.map(book=>({book})),...notes.map((_,note)=>({note}))]
        .filter(r=>!links.some(l=>l.person===i && hasSource(l,r) && l.part==null))
      return dialog('关联到'+person(i).name,quiet('只保留私人关联，不改动书目和笔记。')+available.map(r=>
        line('link:'+i+':'+(r.note!=null?'n:'+r.note:'b:'+r.book),refImage(r),refName(r),r.note!=null?'笔记':books[r.book].author)).join(''))
    }
    case 'link':
      pending = {i,ref:b==='n'?{note:+c}:{book:+c}}
      return dialog(refName(pending.ref),quiet('这份资料与'+person(i).name+'有什么关系？')+
        ['对方推荐给我的','想和对方聊聊','一起讨论过'].map(s=>option('reason:'+s,'mark',s)).join(''))
    case 'reason': linkSource(pending.i,pending.ref,a); return done('已关联到'+person(pending.i).name)
    case 'todo': return dialog('答应过的事',promises.map((t,k)=>line('task:'+k,icon('clock'),person(t.person).name+' · '+(t.snoozed?'已延后':t.when),t.text))
      .filter((_,k)=>!promises[k].done && (!peopleFilter || [person(promises[k].person).city,person(promises[k].person).group].includes(peopleFilter))).join('') || quiet('暂时没有待完成的事。'))
    case 'task': return taskDialog(i)
    case 'task-match': {
      const t=promises[i]
      pending={ref:{book:t.book,part:t.part,quote:books[t.book].pages[t.part][2]}}
      return choosePerson(t.person)
    }
    case 'complete': {
      const t=promises[i]
      if (t.done) return
      t.done=true
      person(t.person).log.unshift(['今天 · 完成约定',t.text])
      sequence++
      return done('已完成，记入'+person(t.person).name+'的往来')
    }
    case 'later': promises[i].snoozed=true; return done('已延后 7 天')
    case 'capture': return capture(i)
    case 'example': $('#raw').value=sheet.querySelectorAll('.option')[i].innerText.trim(); return $('#raw').focus()
    case 'save': return saveInput()
    case 'pick': return writeLog(i)
    case 'revise': return capture(pending.i,pending.text)
    case 'new-person': return manualPerson()
    case 'create': return createPerson($('#name').value.trim())
    case 'undo': return undo()
    case 'records': return records()
    case 'retry': pending={text:undone[i]}; return capture(undefined,undone[i])
  }
}
document.addEventListener('click',e=>{
  const action=e.target.closest('[data-do]')?.dataset.do
  if (action) { $('#feedback').replaceChildren(); perform(action) }
})
document.addEventListener('keydown',e=>{
  if (sheet.open) {
    if (e.key==='Enter' && (e.metaKey||e.ctrlKey) && $('#raw')) saveInput()
    return
  }
  if (e.key==='Escape' && historyStack.length) back()
  if (!(e.metaKey||e.ctrlKey) || view.read!=null || view.note!=null) return
  if (e.key==='k' && view.tab!==3) { e.preventDefault(); if (view.query==null) perform('search'); else $('#query').focus() }
  if (/^[1-5]$/.test(e.key) && (authorized || e.key!=='5')) { e.preventDefault(); perform('tab:'+(+e.key-1)) }
})
compact.addEventListener('change',draw)
document.documentElement.classList.toggle('dark',matchMedia('(prefers-color-scheme:dark)').matches)
if (location.hash==='#empty') emptyStart()
if (location.hash==='#people') view={tab:4}
if (location.hash==='#reader') view={tab:0,read:0,part:2}
draw()
})()
