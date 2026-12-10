'use strict';
const $ = id => document.getElementById(id);
const esc = text => String(text ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const icon = name => `<svg aria-hidden="true"><use href="#i-${name}"/></svg>`;
const documents = [
  {name:'后台验收-星漩采样纪要.md', tags:'后台验收 · 轨道观测', learning:'在学', review:'未开始', date:'2026-12-06', chunks:2},
  {name:'概念手册-每个名词从零讲清.md', tags:'无标签', learning:'没学', review:'已评阅 1 / 5', date:'2026-11-27', chunks:580},
  {name:'产品设计个人总结.md', tags:'无标签', learning:'没学', review:'已评阅 0 / 5', date:'2026-11-27', chunks:166},
  {name:'Excel教学验收样例.md', tags:'无标签', learning:'没学', review:'已评阅 0 / 5', date:'2026-11-23', chunks:4}
];
let selected=1, page=0, tab='preview', filter='all', mode='content', readerPage=0, query='', results=[], highlight=null;
let snapshots=[];
const current = () => documents[selected];
const source = (id=selected) => snapshots.find(item => item.name === documents[id].name);
const sourceItems = () => source()?.items || [];
let toastTimer;
function toast(message){$('toast').textContent=message;$('toast').hidden=false;clearTimeout(toastTimer);toastTimer=setTimeout(()=>$('toast').hidden=true,3800)}
function dialog(title,html){$('dialog-title').textContent=title;$('dialog-content').innerHTML=html;$('info-dialog').showModal()}
function closeDialog(){$('info-dialog').close()}
function syncScope(){$('scope-name').textContent=$('scope').value==='current'?current().name:'当前知识库的 4 份资料'}
function renderList(){
  const needle=$('search-documents').value.trim().toLowerCase();
  const shown=documents.map((doc,id)=>({doc,id})).filter(({doc})=>doc.name.toLowerCase().includes(needle)&&(filter==='all'||(filter==='learning'?doc.learning==='在学':doc.learning==='没学')));
  $('documents').innerHTML=shown.length?shown.map(({doc,id})=>`<button class="document ${selected===id?'selected':''}" data-doc="${id}" aria-pressed="${selected===id}" title="${esc(doc.name)}"><span class="doc-icon">MD</span><span class="doc-description"><span class="doc-name">${esc(doc.name.replace(/\.md$/,''))}</span><span class="doc-meta"><span class="dot"></span><span>就绪</span><span>·</span><span>${doc.learning==='在学'?'在学':doc.review}</span><span class="doc-date">${doc.date.slice(5).replace('-','/')}</span></span></span></button>`).join(''):'<div class="empty-state">没有找到匹配的资料。<br>可以尝试其他名称或筛选条件。</div>';
  document.querySelectorAll('[data-doc]').forEach(el=>el.onclick=()=>selectDoc(Number(el.dataset.doc)));
}
function selectDoc(id){selected=id;page=0;tab='preview';mode='content';highlight=null;render();$('workspace').classList.add('show-detail');if(innerWidth<=760)window.scrollTo(0,0)}
function render(){
  const doc=current();$('detail-title').textContent=doc.name.replace(/\.md$/,'');
  $('metadata').innerHTML=`<span class="badge">✓ 已就绪</span><span>${doc.review}</span><span>·</span><span>${esc(doc.tags)}</span><span class="meta-date">· 更新 ${doc.date}</span>`;
  document.querySelectorAll('[data-tab]').forEach(el=>{const active=el.dataset.tab===tab;el.classList.toggle('active',active);el.setAttribute('aria-selected',String(active))});
  syncScope();renderList();renderBody();
}
function blockMarkup(block){
  const heading=block.kind==='heading';
  const tag=heading?(block.heading_level===1?'h3':'h4'):'p';
  return `<article class="source-block ${highlight===block.ordinal?'highlight':''}" id="block-${block.ordinal}" tabindex="-1"><div class="source-line"><span class="block-number">第 ${block.ordinal+1} 块</span><span class="kind">${heading?'标题':'正文'}</span><span class="source-location">Markdown · 第 ${block.locator?.line||'—'} 行</span></div><${tag}>${esc(block.text)}</${tag}></article>`;
}
function renderBody(){
  const body=$('detail-body');body.scrollTop=0;
  const showExcerpt = tab === 'preview' && mode === 'content';
  $('body-toolbar').hidden = showExcerpt;
  $('detail-foot').hidden = showExcerpt;
  if(mode==='search'){renderSearch();return}
  if (showExcerpt) {
    const items = sourceItems().slice(0, 5);
    if (!items.length) {
      body.innerHTML = '<div class="empty-state">此草图提供「概念手册」和「星漩采样纪要」的文字节选。</div>';
      return;
    }
    const excerpt = items.map(block => {
      if (block.kind === 'heading') {
        const tag = block.heading_level === 1 ? 'h2' : 'h3';
        return `<${tag}>${esc(block.text)}</${tag}>`;
      }
      return `<p>${esc(block.text)}</p>`;
    }).join('');
    body.innerHTML = `<article class="reading-excerpt">${excerpt}</article>`;
  }else if(tab==='parsed'){
    const items=sourceItems();
    $('body-toolbar').innerHTML=`<div class="heading-group"><h2>已解析正文</h2><span class="count">${source()?`共 ${source().total} 块`:''}</span></div><button class="text-btn" id="contents-toggle">${icon('book')}目录与章节</button>`;
    $('contents-toggle').onclick=showContents;
    body.innerHTML=items.length?`<div class="blocks">${items.slice(page*3,page*3+3).map(blockMarkup).join('')}</div>`:'<div class="empty-state"><h3>此资料未载入草图示例</h3><p>可选择「概念手册」或「星漩采样纪要」，查看分块正文与出处的布局效果。实际资料内容没有改动。</p></div>';
    const pages=Math.ceil(items.length/3);
    $('detail-foot').innerHTML=items.length?`<span class="foot-note">草图节选 · 已载入 ${items.length} 块</span><div class="paging"><button id="prev-page" ${page===0?'disabled':''}>上一段</button><span>示例 ${page*3+1}–${Math.min(page*3+3,items.length)} / ${items.length} 块</span><button id="next-page" ${page>=pages-1?'disabled':''}>下一段</button></div>`:'<span>设计草图 · 仅包含部分资料的文字样例</span>';
    if($('prev-page'))$('prev-page').onclick=()=>{page--;highlight=null;renderBody()};
    if($('next-page'))$('next-page').onclick=()=>{page++;highlight=null;renderBody()};
  }else if(tab==='info'){
    $('body-toolbar').innerHTML='<div class="heading-group"><h2>资料信息</h2><span class="count">保留原有管理入口</span></div>';
    const rows=[['资料名称',current().name],['格式','Markdown'],['正文内容',source()?`${source().total} 块正文`:'此草图未载入正文'],['索引状态',`已就绪 · ${current().chunks} 个索引片段`],['标签',current().tags],['学习状态',current().learning],['最后更新',current().date]];
    body.innerHTML=`<table class="info-table"><tbody>${rows.map(([key,value])=>`<tr><th>${key}</th><td>${esc(value)}</td></tr>`).join('')}</tbody></table>`;
    $('detail-foot').innerHTML='<span>正文块与索引片段是两种统计，分别展示。</span><button class="text-btn" id="edit-info">编辑资料信息</button>';
    $('edit-info').onclick=()=>dialog('资料信息','<p>这个入口沿用原有资料编辑功能。本轮草图只确认布局，不保存任何修改。</p>');
  }else{
    const isKnowledge=tab==='knowledge';
    $('body-toolbar').innerHTML=`<div class="heading-group"><h2>${isKnowledge?'知识整理':'学习记录'}</h2><span class="count">沿用 V3 的页签位置</span></div>`;
    body.innerHTML=`<div class="empty-state"><h3>${isKnowledge?'资料主题与知识整理':'这份资料的学习记录'}</h3><p>${isKnowledge?'原有主题整理、知识卡片和整理结果仍在这个页签中展示。':'原有章节记录与评阅信息仍在这个页签中展示。'}</p><p>本轮草图重点展示上传、检索与已解析正文，未载入此处的业务数据。</p><button class="button" id="return-preview">返回已解析正文</button></div>`;
    $('detail-foot').innerHTML='<span>静态设计示例</span>';
    $('return-preview').onclick=()=>{tab='parsed';render()};
  }
}
function showContents(){
  const headings=sourceItems().filter(item=>item.kind==='heading');
  dialog('目录与章节',`<p>草图列出已载入文字中的章节；正式页面沿用完整目录。</p><div class="directory-list">${headings.length?headings.map(block=>`<button data-jump="${block.ordinal}">${esc(block.text)}</button>`).join(''):'此资料未载入目录示例。'}</div>`);
  document.querySelectorAll('[data-jump]').forEach(el=>el.onclick=()=>{closeDialog();jumpToBlock(selected,Number(el.dataset.jump))});
}
function jumpToBlock(id,ordinal){selected=id;tab='parsed';mode='content';page=Math.floor(ordinal/3);highlight=ordinal;render();requestAnimationFrame(()=>{const block=$(`block-${ordinal}`);if(block){block.scrollIntoView({block:'nearest',behavior:'smooth'});block.focus({preventScroll:true})}})}
function highlightText(text){return esc(text).split(esc(query)).join(`<mark>${esc(query)}</mark>`)}
function runSearch(event){
  event?.preventDefault();query=$('query').value.trim();if(!query)return;
  results=[];
  documents.forEach((doc,id)=>{if($('scope').value==='current'&&id!==selected)return;for(const block of source(id)?.items||[]){if(block.text.includes(query))results.push({doc,id,block})}});
  mode='search';tab='parsed';render();$('workspace').classList.add('show-detail');if(innerWidth<=760)window.scrollTo(0,0);
}
function renderSearch(){
  $('body-toolbar').innerHTML=`<div class="heading-group"><h2>检索结果</h2><span class="count">“${esc(query)}” · ${results.length} 条示例匹配</span></div><button class="text-btn" id="back-content">返回已解析正文</button>`;
  $('back-content').onclick=()=>{mode='content';renderBody()};
  $('detail-body').innerHTML=results.length?results.map(({doc,id,block},index)=>`<article class="search-result"><div class="result-head"><strong>${esc(doc.name.replace(/\.md$/,''))}</strong><button class="text-btn" data-result="${index}">定位正文 ${icon('arrow')}</button></div><p>${highlightText(block.text)}</p><div class="result-source">第 ${block.ordinal+1} 块 · Markdown 第 ${block.locator?.line} 行</div></article>`).join(''):'<div class="empty-state"><h3>已载入的示例中没有匹配内容</h3><p>可用「构建工具」检索概念手册，或选择全部资料后检索「滤光片」。</p><p>草图仅做本地文字匹配，不代表正式检索结果。</p></div>';
  $('detail-foot').innerHTML='<span>草图演示：仅检索已载入的 9 块文字，未调用业务检索服务。</span>';
  document.querySelectorAll('[data-result]').forEach(el=>el.onclick=()=>{const result=results[Number(el.dataset.result)];jumpToBlock(result.id,result.block.ordinal)});
}
function renderReader(){
  const items=sourceItems();const pages=Math.max(1,Math.ceil(items.length/3));
  $('reader-title').textContent=current().name;
  $('reader-page').innerHTML=items.length?items.slice(readerPage*3,readerPage*3+3).map(block=>block.kind==='heading'?`<h${block.heading_level===1?1:2}>${esc(block.text)}</h${block.heading_level===1?1:2}>`:`<p>${esc(block.text)}</p>`).join(''):'<p>此资料的原文未载入草图。</p>';
  $('reader-status').textContent=`节选 ${readerPage+1} / ${pages} 页`;
  $('reader-prev').disabled=readerPage===0;$('reader-next').disabled=readerPage>=pages-1;
  document.querySelector('.reader-scroll').scrollTop=0;
}
function fileDemo(file){if(!file)return;dialog('已选择文件',`<p><strong>${esc(file.name)}</strong></p><p>这里演示资料上传入口。文件不会上传，也不会导入知识库。实际接入后，将在此显示上传与解析进度。</p>`);$('file-input').value=''}
document.querySelectorAll('[data-tab]').forEach(el=>el.onclick=()=>{tab=el.dataset.tab;mode='content';render()});
document.querySelectorAll('[data-filter]').forEach(el=>el.onclick=()=>{filter=el.dataset.filter;document.querySelectorAll('[data-filter]').forEach(button=>button.classList.toggle('active',button===el));renderList()});
document.querySelectorAll('[data-demo]').forEach(el=>el.onclick=()=>dialog(el.dataset.demo,`<p>保留「${esc(el.dataset.demo)}」入口及原有功能。本草图仅展示知识库页面，不切换业务页面或创建数据。</p>`));
$('library-nav').onclick=()=>{$('workspace').classList.remove('show-detail');mode='content';tab='preview';render();if(innerWidth<=760)window.scrollTo(0,0)};
$('back-list').onclick=()=>{$('workspace').classList.remove('show-detail');window.scrollTo(0,0)};
const mobileToolbar=document.createElement('div');mobileToolbar.className='mobile-tools mobile-only';
$('back-list').before(mobileToolbar);mobileToolbar.append($('back-list'));
const mobileActions=document.createElement('div');mobileActions.innerHTML=`<button class="text-btn" id="mobile-upload">${icon('upload')}上传</button><button class="text-btn" id="mobile-search">${icon('search')}检索</button>`;mobileToolbar.append(mobileActions);
$('mobile-upload').onclick=()=>$('file-input').click();
$('mobile-search').onclick=()=>{$('workspace').classList.remove('show-detail');$('query').scrollIntoView({block:'center'});$('query').focus({preventScroll:true})};
$('search-documents').oninput=renderList;$('scope').onchange=syncScope;$('search-form').onsubmit=runSearch;
$('choose-file').onclick=()=>$('file-input').click();$('file-input').onchange=()=>fileDemo($('file-input').files[0]);
$('drop-zone').ondragover=event=>{event.preventDefault();$('drop-zone').classList.add('dragover')};
$('drop-zone').ondragleave=()=>$('drop-zone').classList.remove('dragover');
$('drop-zone').ondrop=event=>{event.preventDefault();$('drop-zone').classList.remove('dragover');fileDemo(event.dataTransfer.files[0])};
$('import-limits').onclick=()=>dialog('导入说明','<p>支持 PDF、DOCX、Markdown 和 HTML，单文件最多 5 MiB。</p><p>扫描件需要先转成可读取的文字。当前草图不上传文件、不展示图片。</p>');
$('search-debug').onclick=()=>dialog('检索调试','<p>保留原有检索调试入口，作为次要文字操作放在检索区右上方。</p><p>此草图可演示关键词查找和定位正文，实际检索能力仍由现有服务提供。</p>');
$('list-settings').onclick=()=>dialog('资料列表','<p>列表与详情默认约为 32 : 68。拖动中间分隔条可调整宽度，双击恢复默认。</p><p>也可以选中分隔条，用左右方向键调整。</p>');
$('detail-more').onclick=()=>dialog('资料管理','<p>编辑元数据、重新索引和删除资料等管理操作，继续收纳在「资料信息」及更多操作中。</p><p>常用的阅读、学习、提问三个入口始终直接可见。</p>');
$('close-dialog').onclick=closeDialog;$('dialog-ok').onclick=closeDialog;
$('open-reader').onclick=()=>{readerPage=0;renderReader();$('reader').showModal()};
$('close-reader').onclick=()=>$('reader').close();
$('reader-prev').onclick=()=>{readerPage--;renderReader()};$('reader-next').onclick=()=>{readerPage++;renderReader()};
let ratio=.32;try{ratio=Math.min(.44,Math.max(.26,Number(localStorage.getItem('library-v4-split'))||.32))}catch{}
function setRatio(value,persist=false){const container=document.querySelector('.panes').clientWidth;const min=Math.max(.26,Math.min(.36,310/container));const max=Math.min(.44,Math.max(.34,1-580/container));ratio=Math.max(min,Math.min(max,value));$('workspace').style.setProperty('--left',`${ratio*100}%`);$('divider').setAttribute('aria-valuenow',String(Math.round(ratio*100)));if(persist)try{localStorage.setItem('library-v4-split',String(ratio))}catch{}}
setRatio(ratio);
$('divider').onpointerdown=event=>{event.preventDefault();$('divider').setPointerCapture(event.pointerId);$('divider').dataset.drag='true'};
$('divider').onpointermove=event=>{if($('divider').dataset.drag!=='true')return;const rect=document.querySelector('.panes').getBoundingClientRect();setRatio((event.clientX-rect.left)/rect.width)};
$('divider').onpointerup=()=>{delete $('divider').dataset.drag;setRatio(ratio,true)};
$('divider').ondblclick=()=>setRatio(.32,true);
$('divider').onkeydown=event=>{if(event.key==='ArrowLeft'||event.key==='ArrowRight'){event.preventDefault();setRatio(ratio+(event.key==='ArrowRight'?.01:-.01),true)}else if(event.key==='Home'){setRatio(.32,true)}};
window.addEventListener('resize',()=>{if(innerWidth>760)setRatio(ratio)});
function openParsedLink() {
  if (location.hash !== '#parsed') return;
  tab = 'parsed';
  mode = 'content';
  $('workspace').classList.add('show-detail');
  render();
}
window.addEventListener('hashchange', openParsedLink);
openParsedLink();
fetch('../library-workspace-v4/content.json').then(response=>{if(!response.ok)throw new Error('Content unavailable');return response.json()}).then(data=>{snapshots=data;render()}).catch(()=>{render();toast('草图示例文字加载失败，请通过本地预览地址打开。')});
