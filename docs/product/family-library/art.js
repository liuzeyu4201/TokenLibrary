/* All artwork is drawn locally. Seeded textures stay put when the UI updates. */
const paths = {
  home:'M3 10 12 3l9 7v10a1 1 0 0 1-1 1h-5v-7H9v7H4a1 1 0 0 1-1-1Z',
  books:'M3 4v16M7 4v16M11 8v12M15 4l6 15M16 8l3-1',
  book:'M12 6Q8 3 2 5v14q6-2 10 1 4-3 10-1V5q-6-2-10 1v14',
  mark:'M6 4q0-1 1-1h10q1 0 1 1v17l-6-4-6 4Z',
  heart:'M20.5 5.7a5.1 5.1 0 0 0-7.3 0L12 7l-1.2-1.3a5.1 5.1 0 0 0-7.3 7.2L12 21l8.5-8.1a5 5 0 0 0 0-7.2Z',
  people:'M15 20v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2M12.5 7.5a4 4 0 1 0-8 0 4 4 0 0 0 8 0M16 4a4 4 0 0 1 0 7.5M22 20v-2a4 4 0 0 0-4-4',
  done:'M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0M8 12l3 3 5-6',
  note:'M13 4H5a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2h13q2 0 2-2v-8M8 16l4-1L22 5l-3-3L9 12Z',
  down:'M12 3v12m-5-5 5 5 5-5M4 16v3q0 2 2 2h12q2 0 2-2v-3',
  search:'M17 10a7 7 0 1 0-14 0 7 7 0 1 0 14 0M15 15l6 6',
  right:'m9 5 7 7-7 7', left:'m15 5-7 7 7 7', arrow:'M4 12h16m-7-7 7 7-7 7',
  close:'M5 5l14 14M19 5 5 19', plus:'M5 12h14M12 5v14', check:'M4 12l5 5L20 6',
  shelf:'M5 4a2 2 0 0 1 2-2h12v16H7q-2 0-2 2ZM19 22H7a2 2 0 0 1 0-4M10 2v7l2-2 2 2V2',
  swap:'m8 8 4-4 4 4m-8 8 4 4 4-4', back:'M20 12H4m7-7-7 7 7 7',
  lock:'M5 11h14v10H5ZM8 11V7a4 4 0 0 1 8 0v4M12 15v2',
  drive:'M2 14l3-10h14l3 10v6H2ZM2 14h20m-16 3h.2m3.8 0h.2',
  more:'M4 12h.4m7.3 0h.4m7.3 0h.4', menu:'M4 6h16M4 12h16M4 18h16',
  grid:'M3 3h7v7H3zM14 3h7v7h-7zM3 14h7v7H3zM14 14h7v7h-7z',
  user:'M16 8a4 4 0 1 1-8 0 4 4 0 1 1 8 0M4 21a8 6 0 0 1 16 0',
  send:'M21 3 3 10l8 3 3 8 7-18ZM11 13 21 3',
  list:'M4 6h1m4 0h11M4 12h1m4 0h11M4 18h1m4 0h11',
  moon:'M20.8 13.8A9 9 0 0 1 10.2 3.2a9 9 0 1 0 10.6 10.6Z',
  sun:'M16 12a4 4 0 1 1-8 0 4 4 0 1 1 8 0M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1 1m12 12 1 1M5 19l1-1M18 6l1-1'
}
function icon(id, size=20, solid=false) {
  return `<svg width="${size}" height="${size}" viewBox="0 0 24 24" aria-hidden="true" fill="${solid?'currentColor':'none'}" stroke="currentColor" stroke-width="${id==='more'?3:1.7}" stroke-linecap="round" stroke-linejoin="round"><path d="${paths[id]}"/></svg>`
}
const logo = `<svg aria-hidden="true" width="36" height="36" viewBox="0 0 40 40"><path fill="#235349" d="M2 12 20 1l18 11v23l-18 4-18-4z"/><path fill="#f9f7ed" d="M6 13q6-1 13 3v18q-6-4-13-3zm28 0q-6-1-13 3v18q6-4 13-3z"/><path fill="#ce7949" d="m25 12 5-1v12l-2.5-2-2.5 3Z"/></svg>`
function portrait(index) {
  const [base,shirt,skin,hair]=[
    ['#f1d6ae','#2a6456','#f8c88e','M7 42Q4 2 25 5q19 1 15 37ZM11 24l15-7q-1-7 0-7l12 13-4-9-16-5Z'],
    ['#cfdedc','#425777','#eeb989','M8 21Q5 3 20 6q22-6 21 9l-4 10-5-10-18 7-4 5Z'],
    ['#efd1ca','#c45d3c','#f9cea6','M7 30q-4-23 16-22t17 23Z']
  ][index]
  return `<svg class="avatar" aria-hidden="true" viewBox="0 0 48 48"><rect width="48" height="48" fill="${base}"/><path d="${hair}" fill="#3b342e"/>${index===2?'<circle cx="32" cy="9" r="7" fill="#3b342e"/>':''}<ellipse cx="24" cy="51" rx="19" ry="15" fill="${shirt}"/><ellipse cx="24" cy="25" rx="12" ry="14" fill="${skin}"/><path d="${['M11 24Q17 22 23 14q5 7 14 8l-3-11-18-1Z','M10 23Q24 21 32 14l5 8-2-13-21 1Z','M11 21h15l2-5 1 5h10l-6-10-15-1Z'][index]}" fill="#3b342e"/><path stroke="#372f29" stroke-linecap="round" stroke-width="2.4" d="M19 25h.1m10 0h.1"/><path d="M21 31q3 3 6 0" stroke="#a05137" stroke-linecap="round" fill="none"/>${index===1?'<path fill="none" stroke="#42302e" d="M23 25a4 4 0 1 1-8 0 4 4 0 1 1 8 0m10 0a4 4 0 1 1-8 0 4 4 0 1 1 8 0M23 25h2"/>':''}</svg>`
}
function seeded(n){
  return ()=>((n=Math.imul(1664525,n)+1013904223>>>0)/4294967296)
}
const repeat=(count,fn)=>Array.from({length:count},(_,i)=>fn(i)).join('')
const shape=(d,c,extra='')=>`<path d="${d}" fill="${c}" ${extra}/>`
const circle=(x,y,r,c)=>`<circle cx="${x}" cy="${y}" r="${r}" fill="${c}"/>`
const group=(attr,body)=>`<g ${attr}>${body}</g>`
const label=(text,x,y,size,color,space=0,weight=600)=>`<text x="${x}" y="${y}" font-size="${size}" fill="${color}" letter-spacing="${space}" font-weight="${weight}" text-anchor="middle">${text}</text>`
function ridge(points, color, seed=14, rough=3) {
  const rand=seeded(seed)
  function edge(x,y,X,Y) {
    if(X-x<4) return `L${Math.round(X)} ${Math.round(Y)}`
    const m=(x+X)/2, n=(y+Y)/2+(rand()-.5)*Math.sqrt(X-x)*rough
    return edge(x,y,m,n)+edge(m,n,X,Y)
  }
  const [x,y]=points[0]
  return shape(`M${x} ${y}`+points.slice(1).map(([X,Y],i)=>edge(...points[i],X,Y)).join('')+`V390H${x}Z`,color)
}
function pine(x,y,h,c,seed) {
  const r=seeded(seed),f=Math.round
  let d=`M${x} ${y}l${-Math.max(1,f(h/80))} 0L${x} ${y-h}l${Math.max(1,f(h/80))} ${h}Z`
  const count=h>60?26:9
  for(const s of [-1,1]){
    for(let i=1;i<=count;i++){
      const t=i/count,w=s*(.03+t*.17)*h*(.6+r()*.55),b=y-h+.78*h*t
      d+=`M${x} ${f(b-h*.11)}q${f(w*.4)} ${f(h*.1)} ${f(w)} ${f(h*(.10+r()*.06))}l${-f(w*.43)} ${-f(h*.016)}l${f(w*.13)} ${f(h*.025)}L${x} ${f(b+h*.01)}Z`
    }
  }
  return shape(d,c)
}
function gulls(x,y,c) {
  return group(`transform="translate(${x} ${y})"`,shape('M0 0q8-1 12 5 3-7 13-8-9 3-12 11Q8 2 0 0m32-12q6-1 9 2 2-4 8-5-5 2-8 7-4-4-9-4m-56 25q5-1 8 2 2-4 8-6-5 3-8 8-4-4-8-4',c))
}
function landscape(){
  const random=seeded(124)
  return `<svg viewBox="0 0 720 320" preserveAspectRatio="xMaxYMax slice" class="landscape" aria-hidden="true">
    <defs><linearGradient id="sky" x2="0" y2="1"><stop stop-color="#d4e0d8"/><stop offset=".6" stop-color="#fbecd3"/><stop offset="1" stop-color="#d4dace"/></linearGradient></defs>
    <rect width="720" height="320" fill="url(#sky)"/>
    ${circle(482,99,46,'#e6aa70')}
    ${shape('M42 90q29-5 64-4t42-5q12-11 27-5 26-26 73-1l87 4-89 4-86 7ZM398 119l66-7 8-4q7-3 13 0 11-9 22 0 19-1 29 4l47 2-154 6Z','#fdf5e2','opacity=".75"')}
    ${ridge([[0,150],[178,120],[216,138],[315,89],[402,154],[450,147],[497,155],[590,91],[720,115]],'#b5c5b6',14,2.3)}
    ${ridge([[0,160],[140,120],[344,186],[385,172],[405,193],[560,129],[630,87],[662,97],[720,44]],'#809e90',23,2)}
    ${ridge([[0,112],[114,111],[195,130],[265,170],[402,205],[520,170],[585,156],[680,95],[720,91]],'#537c71',37,1.7)}
    ${ridge([[0,143],[162,170],[210,150],[370,213],[554,201],[594,174],[663,136],[720,105]],'#356258',24,1.6)}
    ${shape('M0 211H544l-34 3 55 4-102 12 32 4-6 12 95 80H0Z','#bed1c5')}
    ${repeat(115,()=>shape(`M${~~(random()*460)+75} ${~~(random()*90)+214}h${~~(random()*44)+6}l-25 1Z`,random()<.55?'#eee5c8':'#85b1a5','opacity=".82"'))}
    ${shape('M720 150 588 201 505 217 538 222 462 236 373 251 325 266l122 19-37 2-62 33h372Z','#244e44')}
    ${repeat(68,i=>pine(~~(365+i*5.4),~~(266-i*1.22),~~(7+random()*(8+i*.9)),'#244e44',i))}
    ${ridge([[0,185],[240,280],[378,310],[413,299],[496,279],[580,260],[720,220]],'#173f36',3,1.4)}
    ${repeat(36,i=>pine(~~(434+i*8.4),~~(319-i*1.9),~~(19+random()*(10+i*3)),'#173f36',i))}
    ${pine(608,321,147,'#173d34',8)+pine(663,302,221,'#173d34',9)+pine(708,315,267,'#173d34',10)}
    ${gulls(366,73,'#36544b')}
    </svg>`
}
const panorama=landscape()

function artwork(b) {
  const paper='#f6efd9',ink='#172f33',rand=seeded(b.id+72)
  const title=(y,size,c,space=3,x=124)=>label(b.title,x,y,size,c,space,800)
  const small=(y,c,text=b.author,x=123)=>label(text,x,y,10,c,3,500)
  const vertical=(x,y,size,c)=>b.title.split('').map((v,i)=>label(v,x,y+i*(size+6),size,c,0,800)).join('')
  const stroke=(d,c,w=1)=>shape(d,'none',`stroke="${c}" stroke-width="${w}"`)
  const water=(base,c)=>repeat(60,()=>stroke(`M${~~(rand()*240)} ${~~(base+rand()*(360-base))}l${~~(rand()*40)+7} -1`,c))
  const stars=()=>repeat(65,()=>circle(~~(rand()*240),~~(rand()*360),rand()*1.8,paper))
  let ground,art
  switch(b.id) {
    case 0:
      ground='#103e3e'
      art=circle(121,189,71,'#e7a86d')+
        ridge([[0,219],[61,161],[93,193],[141,147],[204,205],[240,184]],'#f5e7c8',12,1.5)+
        ridge([[0,218],[61,169],[93,202],[141,159],[176,192],[213,202],[240,193]],'#81a9a0',12,1.8)+
        shape('M21 238 61 168 52 199 57 193 46 224 118 188 142 156 122 198 135 194 93 251Z','#417777')+
        ridge([[0,182],[80,223],[151,235],[240,186]],'#30635c',3,1.5)+
        shape('M0 232H240V360H0Z','#a7c8b3')+water(232,'#f4e6c3')+
        shape('M0 214 167 269 111 272 240 307V360H0Z','#1d554b')+
        shape('M240 229 103 256 222 254 21 322 0 298V360H240Z','#123f39')+
        repeat(24,i=>pine(i*4-3,~~(263+i*1.5),~~(28+rand()*103-i*3),'#0c3834',i))+
        repeat(25,i=>pine(141+i*4,321-i,~~(25+rand()*(15+i*4)),'#103b35',i))+
        title(78,39,paper,7)+small(34,paper,'山 野 文 库')+small(109,paper,'LETTERS   FROM   THE   HILLS')+small(329,paper)+gulls(179,143,'#163d3c')
      break
    case 1:
      ground='#efe9d6'
      art=stroke('M40 360Q210 200 192 99M100 296Q110 219 23 126M159 203Q220 166 257 165','#3b5740',4)+
        repeat(13,i=>group(`transform="translate(${[24,38,99,151,159,149,195,205,97,160,54,97,169][i]} ${[157,173,227,206,159,151,150,185,255,207,260,281,266][i]}) rotate(${[42,-46,36,-11,35,-30,-59,55,-55,29,-103,86,88][i]})"`,
          shape('M0 0Q-47-46 4-99 36-42 0 0',i%2?'#435a30':'#203d2a')+stroke('M0 0 2-86','#97a77a')))+
        [ [71,196,52],[173,262,65],[41,324,47],[223,126,36] ].map(([x,y,r],i)=>circle(x,y,r,i%2?'#e47110':'#f3a51b')+group(`transform="translate(${x-10} ${y-r+12})"`,shape('M0 0-12-3-4 4-7 11 2 5 13 8 6 2 7-5 2-1Z','#384b22'))).join('')+
        title(59,34,ink)+small(82,ink,'A CITRUS STORY')+label(b.author,124,106,13,ink,2)
      break
    case 2:
      ground='#1f52a1'
      art=circle(152,176,52,'#e9cb99')+ridge([[0,168],[79,213],[178,242],[240,214]],'#112f69',15,1)+
        shape('M0 230H240V360H0Z','#337dba')+water(232,'#73abd0')+
        repeat(31,i=>stroke(`M${~~(159-(1+rand())*i)} ${230+3*i}h${~~(14+rand()*i*2)}`,'#f8d799',2))+
        shape('M0 277 88 320 166 346 240 349V360H0Z','#102247')+title(72,40,'#edf2f7')+small(101,paper,'THE BLUE HOUR')+small(335,paper)+gulls(60,156,paper)
      break
    case 3:
      ground='#f2e5c9'
      art=shape('M0 292H240V360H0Z','#191e1b')+
        circle(127,193,89,'#c74327')+shape('M66 244 129 138 184 226 104 254Z','#1b2625')+
        repeat(14,i=>stroke(`M${80+i*5} ${235-i*1.6} 117 ${211-i*4}l${48-i*2} ${i*5}`,'#f1e7c9',1.5))+
        title(61,38,'#192324',4)+small(85,ink,'FORM & FUNCTION')+small(331,paper)
      break
    case 4:
      ground='#87c5be'
      art=repeat(15,i=>shape(`M0 ${153+i*14}q45 -36 99 -4t141 -13v200H0Z`,['#b7dad1','#478f8e','#23646b','#20465a'][Math.floor(i/4)])+stroke(`M0 ${153+i*14}q45 -36 99 -4t141 -13`,'#f3f0d6',2))+
        shape('M46 179H118L108 189H57ZM87 116V175H51ZM91 130 112 175H91Z','#fef5db')+
        gulls(63,71,'#1b4850')+shape('M143 0H206V248H143Z','#f4efd9')+vertical(175,60,35,'#143b40')+small(228,ink,b.author,176)
      break
    case 5:
      ground='#9f342f'
      art=shape('M0 0H240V98L0 181Z','#31242a')+
        repeat(9,i=>shape(`M${i*29-1} ${140-i*10}l25-8v24l-25 8Z`,i%3?'#ebaa67':'#f1d9a5'))+
        shape('M0 195 240 133V144L0 209ZM0 231 240 161V181L0 245Z','#431e22')+
        shape('M0 311 240 242V360H0Z','#242129')+
        repeat(6,i=>shape(`M${i*43} ${306-i*12}v-45l33 -9v45Z`,i===2?'#ffc982':'#64282a'))+
        title(65,30,paper,4)+small(94,paper,'CINEMA OF MEMORIES')+small(338,paper)
      break
    case 6:
      ground='#33355c'
      art=stars()+circle(115,180,79,'#ffcf72')+circle(86,149,69,ground)+
        shape('M61 213q19-42 55-16 14 8 14 20 20-3 31 13H27q10-21 34-17','#f9ebce')+
        group('transform="translate(108 164) rotate(14)"',shape('M0 0H61V39H0Z','#f4ead6')+stroke('M0 0 31 24 61 0M0 39 22 19M61 39 40 19','#c46b48',2)+circle(31,23,6,'#c96938'))+
        title(72,36,'#ffdf95',6)+small(95,paper,'MOONLIGHT POST')+small(322,paper)
      break
    case 7:
      ground='#e4d9b6'
      art=repeat(18,i=>group(`transform="translate(${~~(rand()*270)} ${~~(rand()*180)+163}) rotate(${i*42})"`,shape('M0 0Q-23-29 3-74Q31-31 0 0',i%2?'#3a6957':'#6f7749')+stroke('M0 9 3-68',paper)))+title(64,31,ink)+small(95,ink)
      break
    case 8:
      ground='#dc815b'
      art=circle(120,202,84,'#ffcf98')+repeat(14,i=>shape(`M${-10+20*i} 360v-${~~(rand()*120)+77}h21V360Z`,i%2?'#75362f':'#4d3442'))+title(65,35,'#401b21')+small(94,ink)+gulls(78,167,ink)
      break
    case 9:
      ground='#101e38'
      art=stars()+repeat(5,i=>group(`transform="rotate(-30 120 220)"`, `<ellipse cx="120" cy="220" rx="${65+i*24}" ry="${24+i*10}" fill="none" stroke="#a4c4d1"/>`))+circle(120,220,31,'#f09962')+circle(198,187,8,paper)+title(63,34,paper)+small(90,paper)
      break
    case 10:
      ground='#f3e6cb'
      art=circle(115,204,78,'#f0af96')+shape('M0 341Q121 121 240 254V360H0Z','#995343')+shape('M0 288Q84 229 240 355V360H0Z','#43392d')+vertical(182,51,32,ink)+small(79,ink,b.author,114)
      break
    default:
      ground='#e8b642'
      art=repeat(7,i=>circle(185,280,138-i*19,i%2?'#e8b642':'#23373a'))+title(67,35,ink)+small(97,ink)
  }
  return `<svg viewBox="0 0 240 360" aria-hidden="true"><rect width="240" height="360" fill="${ground}"/>${art}</svg>`
}
const illustrations=new Map()
function cover(b) {
  if(!illustrations.has(b.id)) illustrations.set(b.id,artwork(b))
  return `<span class="cover paper">${illustrations.get(b.id)}</span>`
}
