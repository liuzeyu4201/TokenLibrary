// In-memory notebook model for the design preview. A note has one home.
// A quote can keep its own provenance after the note changes homes.
function makeNotebooks(ui) {
  const { $, esc, button, round, option, line, quiet, dialog, sheet, go, back,
    draw, notify, current, getPerson, isAuthorized, itemIDs, label } = ui
  const tree = [
    { name:'笔记', parent:null },
    { name:'田野记录', parent:0 },
    { name:'声音采集', parent:1 },
    { name:'运河沿岸', parent:2 },
    { name:'日常随笔', parent:0 },
    { name:'工作室', parent:0 },
    { name:'展览筹备', parent:5 }
  ]
  const notes = [
    {book:0, title:'旧地图里的木桥', text:'去林场前，先找一本旧地图。把还能听到水声的地方都圈出来，回家后再按声音重新画一遍。', anchor:{book:0,part:2,quote:books[0].pages[2][2]}},
    {folder:2, title:'书店的声音采集计划', text:'在同一个位置录三次，开店之前、散场以后，还有雨天。问问大家记得哪一种声音。'},
    {book:3, title:'一个杯把的弧度', text:'看过几十个杯把，才明白一个弧度也有许多种可能。', anchor:{book:3,part:1,quote:books[3].pages[1][1]}},
    {book:0, title:'六封信里的季节', text:'再读的时候，试着按天气把这六封信排一遍。下雨的夜晚和结冰的湖面之间，隔了几封信？'},
    {folder:3, title:'桥洞下的回声', text:'清晨六点半，第一艘船经过。右岸更安静，能分辨出两道回声。'},
    {folder:4, title:'窗台上的第一片叶子', text:'昨天还以为是落在土里的茶梗。今天早起，已经长出两片叶子。'},
    {folder:6, title:'一条街的声音', text:'在入口挂一张手绘地图。让来访的人选一个熟悉的路口，听一分钟。'},
    {folder:0, title:'周末想做的几件事', text:'换一卷胶片，取冲好的照片。去河边的旧书摊看看。'},
    {person:0, title:'下次在运河边见面', text:'带上旧地图和一副监听耳机。她说，水面离桥洞还差半米时，回声最清楚。'},
    {folder:1, title:'出发之前', text:'录音笔、电池、防风罩。沿着旧堤走到渡口，傍晚坐船回来。'}
  ]
  let serial = 0
  const expanded = new Set([1,2,5])
  const all = -1
  const here = () => current().directory ?? all
  const destination = () => Math.max(0,here())
  function resetPrivate() {
    for(let k=notes.length-1;k>=0;k--) {
      if (notes[k].person!=null) notes.splice(k,1)
    }
  }
  const ids = (kind,id) => notes.flatMap((n,i)=>n[kind]!=null && (kind!=='person' || isAuthorized()) && (id===all || n[kind]===id)?[i]:[])
    .sort((a,b)=>(notes[b].edited||0)-(notes[a].edited||0))
  const path = id => {
    const result=[]
    while (id>0) { result.unshift(id); id=tree[id].parent }
    return result
  }
  const location = n => n.book!=null?'《'+books[n.book].title+'》 · 随书笔记':
    n.person!=null?getPerson(n.person).name+' · 私人笔记':
    path(n.folder).map(id=>tree[id].name).join(' / ') || '未分类'
  const count = id => ids('folder',all).filter(i=>id===all || (id===0?notes[i].folder===0:path(notes[i].folder).includes(id))).length
  const children = id => tree.flatMap((f,i)=>f.parent===id?[i]:[])
  const snippet = n => n.text.trim().split('\n').filter(Boolean)[0] || n.anchor?.quote || '空白笔记'
  const title = n => n.title || '未命名笔记'
  const noteIcon = '<span class="note-icon">'+icon('note',20)+'</span>'
  const noteLine = (i,sub,menu=true) => {
    const n=notes[i]
    return '<div class="note-line">'+line('note:'+i,noteIcon,title(n),sub ?? snippet(n),menu?'':icon('right',16))+
      (menu?round('nb-options:'+i,'more',title(n)+'的操作'):'')+'</div>'
  }
  const section = (name,number,action='') => '<div class="apart nb-section"><h2>'+esc(name)+'</h2><small>'+number+' 篇</small>'+action+'</div>'
  const folderChip = (id,wide) => {
    const kids=children(id)
    const glyph=id===all?'note':id===0?'tray':'folder'
    const name = id===all?'全部笔记':id===0?'未分类':tree[id].name
    const expand=wide && id>0 && kids.length ? round('nb-toggle:'+id,expanded.has(id)?'expand':'right',(expanded.has(id)?'折叠':'展开')+name):''
    return '<div class="branch'+(here()===id?' selected':'')+'">'+(expand||'<span class="indent"></span>')+
      button('nb-dir:'+id,icon(glyph,19)+'<span>'+esc(name)+'</span><small>'+count(id)+'</small>','folder-jump')+
      (id>0?round('nb-folder-options:'+id,'more',name+'的操作'):'')+'</div>'
  }
  function subtree(parent) {
    return children(parent).map(id=>folderChip(id,true)+(expanded.has(id)?'<div class="subtree">'+subtree(id)+'</div>':'')).join('')
  }
  function breadcrumb(id) {
    return '<div class="trail">'+button('nb-dir:-1',icon('left',14)+'笔记')+
      path(id).slice(0,-1).map(k=>icon('right',13)+button('nb-dir:'+k,esc(tree[k].name))).join('')+'</div>'
  }
  function searchFolders(match) {
    return tree.flatMap((f,i)=>i && match(f.name)?
      [line('nb-dir:'+i,icon('folder'),f.name,['笔记',...path(f.parent).map(k=>tree[k].name)].join(' / '))]:[])
  }
  function render() {
    const dir=here()
    const wide = !matchMedia('(max-width: 960px)').matches
    const list=ids('folder',dir)
    const rows=list.map(i=>noteLine(i,dir===all?location(notes[i])+' · '+snippet(notes[i]):snippet(notes[i]))).join('')
    const folderTree = wide?'<aside class="note-tree" aria-label="笔记文件夹">'+folderChip(all,true)+folderChip(0,true)+
      '<div class="apart"><h3>文件夹</h3>'+round('nb-folder','folderAdd','新建文件夹')+'</div>'+subtree(0)+'</aside>':''
    const branches=wide || dir===0?'':children(destination()).map(i=>folderChip(i,false)).join('')
    const heading=dir===all?'全部笔记':dir===0?'未分类':tree[dir].name
    return '<div class="notebooks">'+folderTree+'<section class="note-page">'+
      (dir===all?'':breadcrumb(dir))+
      (branches?'<div class="narrow-folders"><div class="apart"><h2>'+esc(dir===all?'文件夹':heading)+'</h2>'+
        round('nb-folder','folderAdd',dir===all?'新建文件夹':'新建子文件夹')+'</div>'+(dir===all?folderChip(0,false):'')+branches+'</div>':'')+
      section(dir>0 && branches?'本层笔记':heading,(wide && dir>0 && children(dir).length?'本层 ':'')+list.length,
        rows?round('nb-new','note','新建笔记'):'')+
      (rows || '<div class="empty">'+icon('note',28)+quiet('这里还没有笔记。')+button('nb-new','新建笔记','primary')+'</div>')+
      '</section></div>'
  }

  function navigate(id) {
    for(const parent of path(id)) expanded.add(parent)
    go({tab:2,directory:id},true)
  }
  function nameFolder(id) {
    const parent=id==null?destination():tree[id].parent
    dialog(id==null?'新建笔记文件夹':'重命名文件夹',
      quiet(['笔记',...path(parent).map(i=>tree[i].name)].join(' / '))+
      '<input id="folder-name" aria-label="文件夹名称" maxlength="60" placeholder="文件夹名称" value="'+esc(id==null?'':tree[id].name)+'">'+
      '<p class="quiet" id="folder-error" role="alert"></p><div class="apart">'+button('close','取消')+
      button('nb-name'+(id==null?'':':'+id),id==null?'新建':'完成','primary')+'</div>','#folder-name')
  }
  function saveFolder(id) {
    const input=$('#folder-name'), name=input.value.trim()
    const parent=id==null?destination():tree[id].parent
    const error= !name?'给文件夹取个名字。':/[\u0000-\u001f/]/.test(name)?'名称不能包含斜杠或控制字符。':
      children(parent).some(k=>id!==k && tree[k].name===name)?'这里已经有同名文件夹。':''
    if (error) { $('#folder-error').textContent=error; input.focus(); return }
    if (id==null) {
      tree.push({name,parent})
      navigate(tree.length-1)
    } else { tree[id].name=name; sheet.close(); draw() }
  }
  function folderPicker(kind,i) {
    const isDir=kind==='dir'
    const currentID = isDir ? tree[i].parent : notes[i].folder
    const allowed = id => !isDir || (!path(id).includes(i) && !children(id).some(k=>tree[k].name===tree[i].name && k!==i))
    const choice = id => id===currentID || !allowed(id)?'':
      option('nb-put:'+kind+':'+i+':'+id,'folder',id===0?'笔记根目录':path(id).map(k=>tree[k].name).join(' / '))
    dialog('移到笔记文件夹',tree.map((_,k)=>choice(k)).join('') || quiet('没有其他可用的文件夹。'))
  }
  function put(kind,i,id) {
    const previousBook=kind==='folder'?notes[i].book:null
    if (kind==='dir') {
      if (!i || path(id).includes(i)) return
      tree[i].parent=id
      for(const x of path(id)) expanded.add(x)
    } else {
      if (notes[i].person!=null) return
      const n=notes[i]
      delete n.book
      delete n.folder
      if (kind==='book') n.book=id
      else n.folder=id
      n.edited=++serial
    }
    sheet.close()
    draw()
    if (kind==='book') return collection(id)
    if (previousBook!=null) return collection(previousBook,'「'+title(notes[i])+'」已移至'+location(notes[i]))
    notify('已移至'+(id===0?'笔记根目录':tree[id].name),button('nb-dir:'+(kind==='dir'?i:id),'查看'))
  }

  function collection(id,feedback='') {
    const b=books[id], list=ids('book',id)
    const reading=current().read===id
    const selected=window.getSelection()
    const text=reading && selected?.rangeCount && $('article').contains(selected.anchorNode) && $('article').contains(selected.focusNode)
      ? selected.toString().trim().slice(0,350) : ''
    const quote=text?'<div class="clipping"><p id="clip">'+esc(text)+'</p>'+
      button('nb-quote:'+id,icon('note',16)+'摘录并写笔记')+'</div>':''
    const create=button('nb-new:'+id,icon('plus',16)+'新建')
    const header=reading?
      '<div class="volume-row apart">'+cover(b)+'<div><b>'+esc(b.title)+'</b><small>'+list.length+' 篇笔记</small></div>'+create+'</div>':
      '<div class="details volume">'+cover(b)+'<div><h2>'+esc(b.title)+'</h2><p>'+esc(b.author)+' · '+b.format+'</p>'+
      button('read:'+id,'打开阅读','primary')+'</div></div><p class="hint">'+esc(b.summary)+'</p>'+
      section('随书笔记',list.length,create)
    dialog(reading?'随书笔记':'图书详情',header+quote+(feedback?quiet(feedback):'')+
      (list.map(i=>noteLine(i)).join('')||quiet('在这本书里写下第一篇笔记。'))+
      option('nb-attach:'+id,'folder','从笔记文件夹移入'))
  }
  function attach(id) {
    dialog('移入《'+books[id].title+'》',quiet('移入后只在这本书里显示。可以随时移回笔记文件夹。')+
      (ids('folder',all).map(i=>line('nb-put:book:'+i+':'+id,noteIcon,title(notes[i]),location(notes[i]))).join('')||
      quiet('没有可移入的笔记。'))+button('info:'+id,'返回'))
  }
  function selectBook(i) {
    dialog('移入书中',quiet('「'+title(notes[i])+'」会从当前文件夹移到书里。')+
      itemIDs.map(id=>line('nb-put:book:'+i+':'+id,cover(books[id]),books[id].title,books[id].author)).join(''))
  }
  function open(i,draft) {
    const n=draft || notes[i]
    if (!n || (n.person!=null && !isAuthorized())) return
    if (n.book!=null && sheet.open) current().reopenBook=n.book
    go({tab:current().tab,note:i,draft:{...n}})
    if (i===-1) $('#note-name').focus()
  }
  function editor() {
    const {draft:n,note:i}=current()
    const a=n.anchor
    $('#header').innerHTML=button('nb-cancel',icon('left',18)+(i===-1?'取消':'返回'))+
      '<strong class="note-place">'+esc(location(n))+'</strong>'+button('nb-save','完成','primary')
    $('#content').innerHTML='<div class="note-paper">'+
      '<input id="note-name" maxlength="120" aria-label="笔记标题" placeholder="标题" value="'+esc(n.title)+'">'+
      (a?'<div class="clipping"><p>'+esc(a.quote)+'</p>'+button('source:'+a.book+':'+a.part,esc(label(a.book,a.part))+icon('right',15))+'</div>':'')+
      '<textarea id="note-body" aria-label="笔记正文" placeholder="写下你的想法…">'+esc(n.text)+'</textarea>'+
      (isAuthorized() && n.person==null?button('people-hint',icon('people',17)+'想起谁'):'')+'</div>'
    $('#note-name').oninput=e=>n.title=e.target.value
    $('#note-body').oninput=e=>n.text=e.target.value
  }
  function changed() {
    const {draft,note}=current(), n=notes[note]
    return (draft.title||'')!==(n?.title||'') || (draft.text||'')!==(n?.text||'')
  }
  function save() {
    const {draft,note}=current()
    if (!changed()) return back()
    const n={...draft,title:draft.title?.trim()||'',text:draft.text||''}
    if (!n.title && !n.text.trim()) {
      sheet.close()
      $('#note-name').focus()
      return notify('请填写标题或正文。')
    }
    n.edited=++serial
    if (note===-1) notes.push(n)
    else notes[note]=n
    if (n.person!=null) ui.onPrivateEdit()
    back()
  }
  function cancel() {
    if (!changed()) return back()
    dialog('保留这次修改吗？',option('nb-save','check','保存并返回')+option('back','back','放弃修改')+option('close','note','继续编辑'))
  }
  function perform(cmd,a,b,c) {
    const i=a==null?undefined:Number(a)
    switch(cmd) {
      case 'nb-add': return dialog('添加到笔记',quiet(['笔记',...path(destination()).map(k=>tree[k].name)].join(' / '))+
        option('nb-new','note','新建笔记')+option('nb-folder','folderAdd','新建文件夹'))
      case 'nb-dir': return navigate(i)
      case 'nb-toggle': expanded.has(i)?expanded.delete(i):expanded.add(i); return draw()
      case 'nb-folder': return nameFolder(i)
      case 'nb-name': return saveFolder(i)
      case 'nb-folder-options': return dialog(tree[i].name,
        option('nb-sub:'+i,'folderAdd','新建子文件夹')+option('nb-folder:'+i,'note','重命名')+option('nb-move:dir:'+i,'folder','移动文件夹'))
      case 'nb-sub': navigate(i); return nameFolder()
      case 'nb-options': return dialog(title(notes[i]),quiet(location(notes[i]))+
        option('note:'+i,'note','打开笔记')+option('nb-move:folder:'+i,'folder','移到笔记文件夹')+
        (notes[i].folder!=null?option('nb-select:'+i,'book','移入书中'):button('info:'+notes[i].book,'返回本书')))
      case 'nb-move': return folderPicker(a,+b)
      case 'nb-attach': return attach(i)
      case 'nb-select': return selectBook(i)
      case 'nb-put': return put(a,+b,+c)
      case 'nb-new': return open(-1,i==null?{folder:destination()}:{book:i})
      case 'nb-private': return open(-1,{person:i})
      case 'nb-quote': return open(-1,{book:i,anchor:{book:i,part:current().part,quote:$('#clip').textContent}})
      case 'nb-save': return save()
      case 'nb-cancel': return cancel()
    }
  }
  return {notes,ids,location,noteLine,render,collection,open,editor,perform,searchFolders,resetPrivate}
}
