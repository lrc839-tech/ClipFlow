let pendingHistoryLimit=null;
function setLimit(value){if(value==='0'){pendingHistoryLimit=null;$('limitConfirmation').hidden=true;send('historyLimit:0');return;}pendingHistoryLimit=value;$('pendingLimit').textContent=value;$('limitConfirmation').hidden=false}
function confirmLimit(){if(pendingHistoryLimit===null)return;const value=pendingHistoryLimit;pendingHistoryLimit=null;$('limitConfirmation').hidden=true;send('historyLimit:'+value)}
function cancelLimit(){pendingHistoryLimit=null;$('limitConfirmation').hidden=true;$('historyLimit').value=$('historyLimit').dataset.accepted||'0'}
let page=0, pages=0, timer, listRequest=0;
const pageSize=20, $=id=>document.getElementById(id);
function send(action,id){window.webkit.messageHandlers.history.postMessage({action,id})}
function localDateValue(date){
  const pad=n=>String(n).padStart(2,'0');
  return String(date.getFullYear()).padStart(4,'0')+'-'+pad(date.getMonth()+1)+'-'+pad(date.getDate());
}
function updateDayControls(){
  const input=$('historyDay');
  input.max=localDateValue(new Date());
  const allDates=!input.value;
  $('dateLabel').textContent=input.value||'全部日期';
  $('clearDates').hidden=allDates;
  $('nextDay').disabled=allDates || input.value>=input.max;
  $('clearDates').setAttribute('aria-pressed',String(allDates));
  $('clearDates').classList.toggle('selected',allDates);
}
function setPagination(current,total){
  page=current;
  pages=total;
  $('prev').disabled=page===0;
  $('next').disabled=page+1>=pages;
  $('jumpPage').max=Math.max(1,pages);
  $('jumpPage').style.width=(Math.max(2, String(pages).length)+1)+'ch';
  $('pageTotal').textContent='/ '+pages;
  $('jumpPage').value=pages?String(page+1):'';
  $('jumpPage').disabled=$('jumpButton').disabled=pages===0;
}
function load(targetPage){
  clearTimeout(timer);
  updateDayControls();
  const input=$('historyDay');
  if(input.value && !input.reportValidity())return;
  $('list').scrollTop=0;
  $('list').replaceChildren();
  rowsByID.clear();
  clearPreview();

  setPagination(0,0);
  $('pageTotal').textContent='';
  $('count').textContent='';
  statusMessage('正在读取历史…',0);
  const message={action:'list',request:++listRequest,query:$('query').value,kind:$('kind').value,offset:targetPage*pageSize};
  if(input.value)message.day=new Date(input.value+'T00:00:00').getTime()/1000;
  window.webkit.messageHandlers.history.postMessage(message);
}
function resetPage(){load(0)}
function shiftDay(delta){
  const input=$('historyDay');
  const selected=input.value?new Date(input.value+'T00:00:00'):new Date();
  selected.setDate(selected.getDate()+delta);
  const day=localDateValue(selected);
  if(day>localDateValue(new Date()))return;
  input.value=day;
  resetPage();
}
$('query').oninput=()=>{clearTimeout(timer);timer=setTimeout(resetPage,250)};
for(const id of ['kind','historyDay'])$(id).onchange=resetPage;
$('previousDay').onclick=()=>shiftDay(-1);
$('nextDay').onclick=()=>shiftDay(1);
$('clearDates').onclick=()=>{$('historyDay').blur();$('historyDay').value='';resetPage()};
window.addEventListener('focus',updateDayControls);
updateDayControls();
$('prev').onclick=()=>{if(page>0)load(page-1)};
$('next').onclick=()=>{if(page+1<pages)load(page+1)};
$('jumpForm').onsubmit=event=>{event.preventDefault();const number=$('jumpPage').valueAsNumber;if(Number.isInteger(number)&&number>=1&&number<=pages)load(number-1)};

const names={markdown:'Markdown',text:'文本',rich:'富文本',image:'图片',file:'文件',pdf:'PDF',custom:'自定义'};
window.permissionState = data => {
  const ax=data.accessibilityTrusted===true, post=data.postEventAllowed===true, ready=ax&&post;
  const details=`辅助功能：${ax?'已开启':'未开启'}；跨应用输入：${post?'已允许':'未允许'}`;
  const headerBadge=$('permissionState');
  headerBadge.dataset.state=ready?'authorized':'unauthorized';
  headerBadge.textContent=ready?'已授权':'去授权';
  headerBadge.disabled=ready;
  headerBadge.title=ready?details:'点击打开系统辅助功能授权（'+details+'）';
  const settingsBadge=$('permissionSettingsState');
  settingsBadge.dataset.state=ready?'authorized':'unauthorized';
  settingsBadge.textContent=ready?'已授权':'未授权';
  settingsBadge.title=details;
  $('permissionDetails').textContent=details+'。开启授权后，请退出「Mac 复制工具」并重新打开。';
  $('permissionHint').textContent=ready?'跨应用输入已授权':'点击前往系统设置。授权后请退出并重新打开工具';
  $('permissionSettings').textContent=ready?'权限设置':'去授权';
  $('auth').textContent=ready?'输入权限已就绪':'尚未完成输入授权，快捷粘贴暂不可用；历史查看与复制仍可使用。';
};
window.keySettings = data => {
  window.permissionState(data);
  $('guideModifier').textContent=data.scheme==='option'?'⌥':'⌘';
  $('guideModifier').title=data.scheme==='option'?'Option':'Command';
  $('monitorState').hidden=!data.paused;
  $('guideSchemeHint').textContent=data.scheme==='option'?'当前为 Option，可在高级设置切回 Command。':'默认 Command，可在高级设置切换 Option。';
  $('launchAtLogin').checked = data.launchEnabled;
  $('repeatImages').checked = data.repeatImages;
  $('launchStatus').textContent = data.launchStatus;
  const fixed = $('fixedSlots'); fixed.replaceChildren();
  for (const entry of data.fixedSlots || []) {
    const line = document.createElement('div'); line.style.margin = '8px 0';
    const title = document.createElement('span'); title.textContent = `${data.scheme === 'command' ? '⌘' : '⌥'}${'1234567890-='[entry.slot-1]} · ${entry.title} `;
    const clear = document.createElement('button'); clear.textContent = '解除固定'; clear.onclick = () => send('unfixSlot:' + entry.slot);
    line.append(title, clear); fixed.append(line);
  }
  if (!fixed.children.length) fixed.textContent = '尚未固定快捷键';
  for (const scheme of ['command','option']) {const button=$(scheme+'Mode');button.classList.toggle('selected',data.scheme===scheme);button.setAttribute('aria-pressed',String(data.scheme===scheme))}
  $('monitorSwitch').checked = !data.paused;
  $('historyLimit').dataset.accepted = data.historyLimit || 0; if(pendingHistoryLimit===null)$('historyLimit').value = data.historyLimit || 0;
  for (const [id,chosen] of [['richEditable',!data.richImageMode],['richImage',data.richImageMode]]) {$(id).classList.toggle('selected',chosen);$(id).setAttribute('aria-pressed',String(chosen))}
  $('floatingStatus').textContent = data.floatingStatus;
  const mods=$('captureMods'), letter=$('captureLetter');
  if(!mods.options.length && data.captureModifiers) {
    data.captureModifiers.forEach((name,i)=>mods.add(new Option(name,String(i))));
    for(const c of 'ABCDEFGHIJKLMNOPQRSTUVWXYZ') letter.add(new Option(c,c));
    const save=value=>{mods.dataset.applied=''; window.webkit.messageHandlers.history.postMessage({action:'captureKey',value})};
    $('saveCapture').onclick=()=>save(mods.value+':'+letter.value);
    $('resetCapture').onclick=()=>save('0:A');
  }
  if(data.captureKey && mods.dataset.applied!==data.captureKey){
    [mods.value,letter.value]=data.captureKey.split(':');
    mods.dataset.applied=data.captureKey;
  }
  $('captureStatus').textContent=data.captureStatus || '';
  $('keyStatus').textContent = data.status;
  if (document.activeElement !== $('exclusions')) $('exclusions').value = data.exclusions.join('\n');
  $('excludeLast').textContent = data.externalID ? '排除 ' + data.externalName + ' (' + data.externalID + ')' : '尚无外部应用';
  $('excludeLast').disabled = !data.externalID;
  $('directMode').classList.toggle('selected', !data.clipboardMode);
  $('clipboardMode').classList.toggle('selected', data.clipboardMode);
  for (const wait of [150, 300, 500]) $('wait' + wait).classList.toggle('selected', data.clipboardWait === wait);
  $('diagnostic').textContent = data.diagnostic;
};
window.listFailed=(message,request)=>{
  if(request===listRequest)statusMessage(message);
};
function fileList(files) {
  const list=element('div','file-list');
  for (const file of files) {
    const entry=element('div','file-entry');
    const icon=element('img','file-icon');
    icon.alt=file.typeLabel+' 文件类型图标';
    if (file.icon) icon.src=file.icon;
    else icon.hidden=true;
    entry.append(icon,element('div','file-name',file.name+' · '+file.typeLabel));
    list.append(entry);
  }
  return list;
}

// The menu metadata comes only from ClipTheme. Never use clipboard text as HTML.
const themes = [/*__THEMES__*/].flat();
const shortcutKeys = '1234567890-=';
function element(tag, cls, text) {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  if (text !== undefined) node.textContent = text;
  return node;
}
function icon(name) {
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
  svg.setAttribute('class', 'icon');
  svg.setAttribute('aria-hidden','true');
  const use = document.createElementNS(svg.namespaceURI,'use');
  use.setAttribute('href','#i-' + name);
  svg.append(use);
  return svg;
}
for (const key of shortcutKeys) $('keys').append(element('kbd','',key));

const menu = $('themeMenu'), toggle = $('themeButton');
const options = new Map();
const marks = {light:'board',dark:'board',gold:'paper'};
function closeThemes(restoreFocus=false) {
  menu.hidden = true;
  toggle.setAttribute('aria-expanded','false');
  if (restoreFocus) toggle.focus({preventScroll:true});
}
function showThemes() {
  menu.hidden = false;
  toggle.setAttribute('aria-expanded','true');
  options.get(document.documentElement.dataset.theme).focus({preventScroll:true});
}
function displayTheme(choice) {
  document.documentElement.dataset.theme = choice.id;
  $('themeName').textContent = choice.title;
  toggle.setAttribute('aria-label','切换皮肤，当前为' + choice.title);
  $('mark').firstElementChild.setAttribute('href','#i-' + marks[choice.id]);
  for (const [id, button] of options) button.setAttribute('aria-checked',String(id === choice.id));
  $('banner').hidden = !choice.image;
  if (choice.image) $('banner').src = choice.image;
}
window.themeArtwork = (id,src) => {
  const choice = themes.find(style => style.id === id);
  if (!choice || !src.startsWith('data:image/png;base64,')) return;
  choice.image = src;
  options.get(id).querySelector('img').src = src;
  if (document.documentElement.dataset.theme === id) displayTheme(choice);
};
for (const choice of themes) {
  const button = element('button');
  button.dataset.theme = choice.id;
  button.setAttribute('role','menuitemradio');
  button.tabIndex = -1;
  const thumbnail = element('img');
  thumbnail.alt = '';
  if (choice.image) thumbnail.src = choice.image;
  button.append(thumbnail,element('span','',choice.title),icon('check'));
  button.onclick = () => {
    if (document.documentElement.dataset.theme !== choice.id) {
      displayTheme(choice);
      window.webkit.messageHandlers.history.postMessage({action:'theme',value:choice.id});
    }
    closeThemes(true);
  };
  menu.append(button);
  options.set(choice.id,button);
}
displayTheme(themes.find(choice => choice.id === document.documentElement.dataset.theme) || themes.at(-1));
toggle.onclick = () => menu.hidden ? showThemes() : closeThemes();
toggle.onkeydown = event => {
  if (['ArrowDown','ArrowUp'].includes(event.key)) {event.preventDefault(); showThemes()}
};
document.addEventListener('keydown',event => {
  if (menu.hidden) return;
  if (event.key === 'Escape') {event.preventDefault(); closeThemes(true); return}
  if (event.key === 'Tab') {closeThemes(true);return}
  const buttons = Array.from(options.values()), index = buttons.indexOf(document.activeElement);
  const target = {ArrowDown:index+1, ArrowUp:index-1, Home:0, End:buttons.length-1}[event.key];
  if (typeof target === 'number') {
    event.preventDefault();
    buttons[(target + buttons.length) % buttons.length].focus();
  }
});
document.addEventListener('pointerdown', event => {
  if (!menu.hidden && !$('themePicker').contains(event.target)) closeThemes();
});
window.addEventListener('blur',() => closeThemes());
$('advancedButton').onclick = () => {closeThemes(); $('advanced').showModal()};
$('historyDay').onclick = function() {
  if (this.showPicker && navigator.userActivation?.isActive) {
    try { this.showPicker() } catch { /* WKWebView keeps its native date control. */ }
  }
};

let statusTimer;
function statusMessage(message, duration=3300) {
  clearTimeout(statusTimer);
  $('status').textContent = $('settingsStatus').textContent = '';
  const node = $($('advanced').open ? 'settingsStatus' : 'status');
  node.textContent = message;
  if (duration) statusTimer = setTimeout(() => node.textContent='', duration);
}

let selectedHistoryID=null, rowsByID=new Map(), deleteID=null;
function clearPreview() {
  selectedHistoryID = null;
  $('pictures').replaceChildren();
  $('previewScroll').classList.remove('solo');
  $('previewFiles').replaceChildren();
  $('caption').hidden=true;
  $('preview').textContent='选择一条记录查看内容。';
  $('previewScroll').scrollTop=0;
  $('expand').disabled=true;
  for (const button of $('actions').children) button.disabled=true;
  if ($('zoom').open) $('zoom').close();
  if ($('removeDialog').open) $('removeDialog').close();
}
clearPreview();
function dateLabel(row,full=false) {
  const date = new Date(row.copiedAt * 1000);
  const time = date.toLocaleTimeString('zh-CN',{hour:'2-digit',minute:'2-digit',hour12:false});
  if (full) return localDateValue(date)+'  '+time;
  return (localDateValue(date) === localDateValue(new Date()) ? '' : localDateValue(date).slice(5)+' ') + time;
}
function imageStatus(row) {
  if (row.imagePending) return '图片补全中…';
  return row.readyImageCount ? '已保存 '+row.readyImageCount+' 张图片' : row.imageFailure || '';
}
function titleFor(row) {
  return (row.preview||'').trim().split(/[\r\n]/,1)[0] || names[row.kind] || '未命名内容';
}
function updateSelection(row) {
  $('caption').hidden=false;
  $('previewName').textContent=titleFor(row);
  $('previewName').title=titleFor(row);
  const formats={'public.png':'PNG','public.jpeg':'JPEG','public.tiff':'TIFF','public.heic':'HEIC','com.compuserve.gif':'GIF'};
  const format=row.kind==='image' && row.types?.map(t=>formats[t]).find(Boolean);
  $('previewInfo').textContent=[format||names[row.kind],dateLabel(row,true),imageStatus(row)].filter(Boolean).join('  ·  ');
  $('previewInfo').title=$('previewInfo').textContent;
  $('fix').disabled=!row.fixedSlot && !row.currentSlot;
  $('fix').querySelector('span').textContent=row.fixedSlot?'解除固定':row.currentSlot?'固定当前快捷键':'前12条可固定';
  $('fix').title=row.fixedSlot?'解除固定':row.currentSlot?'固定到 '+row.shortcut:'先移到前 12 条再固定';
  for (const id of ['copy','pin','delete']) $(id).disabled=false;
}
window.focusHistory = (id,scroll=true) => {
  const target=rowsByID.get(id);
  if (!target) return;
  selectedHistoryID=id;
  for (const [key,{card}] of rowsByID) {
    card.classList.toggle('current',key===id);
    card.querySelector('.openRow').setAttribute('aria-pressed',String(key===id));
  }
  updateSelection(target.row);
  if(scroll) target.card.scrollIntoView({block:'nearest'});
};
window.beginPreview = (id,request) => {
  if(request!==listRequest || !rowsByID.has(id)) return;
  clearPreview();
  window.focusHistory(id);
  $('preview').textContent='正在加载预览…';
};
window.previewFailed = (message,id,request) => {
  if(request===listRequest && id===selectedHistoryID) $('preview').textContent=message;
};
function requestPreview(id) {
  window.beginPreview(id,listRequest);
  send('preview',id);
}
function zoom(image) {
  const content=image || $('previewScroll');
  const clone=content.cloneNode(true);
  for(const node of [clone,...clone.querySelectorAll('[id]')]) node.removeAttribute('id');
  $('zoomBody').replaceChildren(clone);
  $('zoom').showModal();
  $('zoomBody').scrollTop=0;
}
$('zoom').onclose=()=>$('zoomBody').replaceChildren();
$('expand').onclick=()=>zoom();
window.preview = (text,urls,files,id,request) => {
  if(request!==listRequest || id!==selectedHistoryID) return;
  const row=rowsByID.get(id)?.row;
  if (!row) return;
  $('previewFiles').replaceChildren(fileList(files));
  let body=files.length?'文件以引用形式保存，请保留原文件。':text;
  if(row.kind==='image') body=urls.length?'':'图片预览不可用，仍可尝试复制原内容。';
  if(row.kind==='pdf' && urls.length && body==='PDF 文档') body='';
  $('preview').textContent=body;
  $('pictures').replaceChildren();
  for(const url of urls) {
    const button=element('button','picture');
    const img=element('img','preview-image');
    img.src=url;
    img.alt='历史图片预览，点击放大';
    button.onclick=()=>zoom(img);
    button.append(img);
    $('pictures').append(button);
  }
  $('previewScroll').classList.toggle('solo',urls.length===1 && !body);
  $('previewScroll').scrollTop=0;
  $('expand').disabled=false;
};
$('copy').onclick=()=>send('copy',selectedHistoryID);
$('pin').onclick=()=>send('pin',selectedHistoryID);
$('fix').onclick=()=>{
  const row=rowsByID.get(selectedHistoryID)?.row;
  if(row?.fixedSlot) send('unfixSlot:'+row.fixedSlot);
  else if(row?.currentSlot) send('fixCurrent',row.id);
};
$('delete').onclick=()=>{deleteID=selectedHistoryID; $('removeDialog').showModal()};
$('confirmDelete').onclick=()=>{
  if(deleteID && deleteID===selectedHistoryID && rowsByID.has(deleteID)) send('delete',deleteID);
};
$('removeDialog').onclose=()=>{deleteID=null};

function makeRow(row) {
  const card=element('section','row'+(row.fixedSlot?' fixed':''));
  card.dataset.id=row.id;
  const open=element('button','openRow');
  open.onclick=()=>requestPreview(row.id);
  open.title='预览 · '+titleFor(row);
  const key=element('kbd','slot',row.shortcut?.slice(0,2) || '—');
  key.title=row.shortcut || '未分配快捷键';
  const media=element('span','media');
  const typeIcon={markdown:'markdown',rich:'rich',image:'image'}[row.kind]||'file';
  media.append(icon(row.fixedSlot?'pin':typeIcon));
  const thumb=element('img','thumb');
  thumb.alt='';
  thumb.hidden=true;
  if(row.kind==='file' && row.files?.[0]?.icon) {
    thumb.src=row.files[0].icon;
    thumb.hidden=false;
    thumb.classList.add('file-icon');
  }
  media.append(thumb);
  const content=element('span','rowText');
  const title=element('b','content',titleFor(row));
  const info=element('span','meta',[names[row.kind]||row.kind,dateLabel(row),row.fixedSlot?'已固定':'',imageStatus(row)].filter(Boolean).join('  ·  '));
  info.title=info.textContent;
  content.append(title,info);
  open.append(key,media,content);
  const copy=element('button','rowCopy');
  copy.setAttribute('aria-label','复制本条');
  copy.title='复制';
  copy.onclick=()=>send('copy',row.id);
  copy.append(icon('copy'));
  card.append(open,copy);
  return card;
}
window.setThumbnail=(id,url)=>{
  const item=rowsByID.get(id);
  if(!item) return;
  const thumb=item.card.querySelector('.thumb');
  thumb.hidden=!url;
  if(url) thumb.src=url;
};
window.render=data=>{
  if(data.request!==listRequest) return;
  if(data.focusID) {
    clearTimeout(timer);
    $('query').value=''; $('kind').value=''; $('historyDay').value=''; updateDayControls();
  }
  const old=rowsByID.get(selectedHistoryID)?.row;
  setPagination(data.offset/pageSize,Math.ceil(data.matches/pageSize));
  const list=$('list'), previousScroll=list.scrollTop;
  if([$('status'),$('settingsStatus')].some(x=>x.textContent==='正在读取历史…')) statusMessage('');
  $('count').textContent=data.matches+' 条';
  $('storageSummary').textContent='本机共 '+data.total+' 条历史，占用 '+(data.bytes/1048576).toFixed(1)+' MB';
  const cards=document.createDocumentFragment();
  rowsByID=new Map();
  for (const row of data.rows) {
    const card=makeRow(row);
    cards.append(card);
    rowsByID.set(row.id,{row,card});
  }
  if(!data.rows.length) {
    const empty=element('div','empty');
    empty.append(icon('search'),element('b','',data.total?'没有找到匹配的记录':'还没有复制历史'));
    if(data.total) {
      const reset=element('button','','清除筛选');
      reset.onclick=()=>{$('query').value='';$('kind').value='';$('historyDay').value='';resetPage()};
      empty.append(reset);
    } else empty.append(element('span','','用 ⌘C 复制或 ⌘X 剪切，新内容会出现在这里。'));
    cards.append(empty);
  }
  list.replaceChildren(cards);
  list.scrollTop=previousScroll;
  if(data.focusID) {window.focusHistory(data.focusID);return}
  const current=rowsByID.get(selectedHistoryID)?.row;
  if(!current) {
    clearPreview();
    if(data.rows.length) requestPreview(data.rows[0].id);
  } else if (old?.readyImageCount!==current.readyImageCount || old?.copiedAt!==current.copiedAt) {
    requestPreview(current.id);
  } else window.focusHistory(current.id,false);
};
