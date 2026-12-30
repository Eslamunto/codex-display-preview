import {paginate} from './model.js';

// Keep private text, handles, tickets and drafts out of the navigation stack.
// Each browser entry contains only an opaque session tag and a depth.
export function inbox({root,api,disconnect,initialNotice,mode,project,button,heading,label,cluster,escape,focus}) {
  const id=crypto.randomUUID();
  const replies=mode==='reply';
  let page='list', depth=0, rows=[], start=0, selected, thread, turn=0, part=0, question=false;
  let review,draft='',pending,serial=0,poll,closed=false,notice='',result;
  const stamp=t=>new Date(t*1000).toLocaleString(undefined,{month:'short',day:'numeric',hour:'numeric',minute:'2-digit'});
  const cut=(value,n)=>value.length>n?value.slice(0,n-1)+'…':value;
  const paragraph=value=>'<p class="copy">'+escape(value)+'</p>';
  const title=()=>label(cut(selected.title,58)+' · '+stamp(selected.updatedAt));
  const target=()=>label(cut(project,26)+' · '+(replies?'Text replies':'Read only'));
  const refresh=()=>button('refresh','Refresh','','chat');
  const exit=()=>button('leave','Disconnect','small','lock');
  function render(html,active) {
    if (closed) return;
    root.dataset.screen='saved-'+page;
    root.innerHTML=html;
    root.scrollTop=0;
    focus(active);
  }
  function move(next,level=depth) {
    if (level>depth) history.pushState({id,level},'');
    else history.replaceState({id,level},'');
    depth=level;
    page=next;
    part=0;
    notice='';
    serial++;
  }
  function list(active) {
    const slice=rows.slice(start,start+3);
    const items=slice.map((r,i)=>'<button class="thread" id="pick'+i+'"><span class="label">'+
      escape(cut(r.title,50))+'<small>'+escape(stamp(r.updatedAt))+'</small></span></button>').join('');
    const nav=cluster(start?button('earlier','Prev'):'',refresh(),
      start+3<rows.length?button('later','Next'):'');
    render(heading('Threads',exit())+target()+
      (notice?paragraph(notice):'')+(items||paragraph('No recent conversations here.'))+nav,
      active??(slice.length?'pick0':'refresh'));
  }
  function loading(text) { render(heading('Threads',exit())+target()+paragraph(text),'leave'); }
  function failure(err) {
    if (closed) return;
    if (err.status===401) return disconnect('Link expired. Pair again.');
    move('list',0);
    selected=thread=review=undefined;
    draft='';
    notice=err.status===429?'Session limit. Link again.':'Unavailable or changed. Refresh and reopen.';
    list('refresh');
  }
  async function load() {
    move('loading',0);
    selected=thread=review=undefined;
    draft='';
    const request=serial;
    loading('Loading recent conversations…');
    try {
      const data=await api('list');
      if (request!==serial) return;
      rows=data.items;
      start=0;
      move('list');
      notice=initialNotice||'';
      initialNotice=undefined;
      list();
    } catch (e) { if (request===serial) failure(e); }
  }
  async function open(row) {
    selected=row;
    move('loading',1);
    const request=serial;
    loading('Opening conversation…');
    try {
      const data=await api('open',{handle:row.handle});
      if (request!==serial) return;
      thread=data;
      turn=0;
      question=false;
      move('thread');
      read();
    } catch (e) { if (request===serial) failure(e); }
  }
  function read() {
    const item=thread.turns[turn];
    const pages=paginate(item?.[question?'question':'answer']||'No completed answer.');
    const state=thread.writerActive?' · Open on Mac':thread.canReply?'':' · Read only';
    const count=label((thread.turns.length?turn+1:0)+' / '+thread.turns.length+state);
    const which=label((question?'You':'Codex')+' · '+(part+1)+' / '+pages.length);
    const previous=part?button('prev','Prev','','prev'):'';
    const next=part+1<pages.length?button('next','Next','primary','next'):'';
    const toggle=item?.question?button('toggle',question?'Answer':'Question'):'';
    const respond=thread.canReply && !turn?button('respond','Reply','primary','send'):'';
    const turns=cluster(turn?button('newer','Newer'):'',
      button('threads','Threads'),turn+1<thread.turns.length?button('older','Older'):'');
    render(heading('Thread',count)+title()+which+paragraph(pages[part])+
      (previous||next?cluster(previous,next):'')+(toggle||respond?cluster(toggle,respond):'')+turns,
      next?'next':toggle?'toggle':'threads');
    root.scrollTop=0;
  }
  function compose(hint='') {
    render(heading('Reply')+target()+title()+
      '<textarea id="question" aria-label="Reply" rows="3" maxlength="240" autocomplete="off" autocorrect="off" spellcheck="false" placeholder="Type your reply…">'+escape(draft)+'</textarea>'+
      (hint?paragraph(hint):'')+cluster(button('cancel','Cancel'),button('review','Review','primary','next')),
      'question');
  }
  async function prepare() {
    draft=document.querySelector('#question').value.replace(/[\r\n]+/g,' ').trim();
    if (!draft || draft.length>240 || /[\p{Cc}\p{Bidi_Control}]/u.test(draft)) return compose('Enter up to 240 characters.');
    move('loading',3);
    const request=serial;
    loading('Preparing review…');
    try {
      const response=await api('review',{handle:selected.handle,text:draft});
      if (request!==serial) return;
      if (response.text!==draft || response.title!==selected.title || response.updatedAt!==selected.updatedAt) return disconnect('Review mismatch.');
      review=response;
      move('review');
      preview();
    } catch (e) { if (request===serial) failure(e); }
  }
  function preview() {
    const pages=paginate(review.text);
    const last=part===pages.length-1;
    render(heading('Review',label((part+1)+' / '+pages.length))+target()+
      '<p class="detail">'+escape(review.title)+' · '+escape(stamp(review.updatedAt))+'</p>'+
      paragraph(pages[part])+(last?label('Saves a reply in this thread.'):'')+
      cluster(button('edit','Edit'),part?button('prev','Prev'):'',
        last?button('confirm','Send','primary','send'):button('next','Next','primary','next')),
      last?'edit':'next');
    root.scrollTop=0;
  }
  function discard() {
    if (review) void api('discard',{ticket:review.ticket}).catch(()=>{});
    review=undefined;
  }
  function finish() {
    const pages=paginate(result.answer);
    const last=part===pages.length-1;
    render(heading('Saved',label((part+1)+' / '+pages.length))+title()+paragraph(pages[part])+
      cluster(part?button('prev','Prev'):'',last?button('threads','Threads'):button('next','Next','primary','next')),
      last?'threads':'next');
    root.scrollTop=0;
  }
  function uncertain() {
    render(heading('Check delivery')+title()+paragraph('Check the Mac before trying again. Nothing will be resent.')+
      cluster(button('check','Check status'),exit()),'check');
  }
  async function track(action) {
    if (!pending || pending.busy) return;
    const original=pending;
    original.busy=true;
    clearTimeout(poll);
    try {
      const data=await api(action,{ticket:original.ticket});
      if (closed || pending!==original) return;
      if (data.ticket!==original.ticket) return uncertain();
      if (data.status==='running') {
        render(heading('Sending')+title()+paragraph('Waiting for Codex…')+button('check','Check status'),'check');
        poll=setTimeout(()=>track('receipt'),1800);
      } else if (data.status==='completed') {
        pending=undefined;
        result=data;
        move('result',0);
        finish();
      } else if (data.status==='not_sent') {
        pending=undefined;
        move('list',0);
        notice=data.writerActive?'Open on Mac. Nothing sent.':'Nothing sent. Refresh and reopen.';
        list('refresh');
      } else uncertain();
    } catch (e) {
      if (closed || pending!==original) return;
      if (e.status===401) return disconnect('Link ended. Check Mac history.');
      if (action==='confirm' && (e.status===409 || e.status===429)) {
        pending=undefined;
        move('list',0);
        notice=e.status===409?'Review expired. Reopen the thread.':'Reply limit. Link again.';
        list('refresh');
        return;
      }
      uncertain();
    } finally { original.busy=false; }
  }
  function confirm() {
    if (!review || pending || page!=='review') return;
    pending={ticket:review.ticket};
    draft='';
    review=thread=undefined;
    move('pending',0);
    render(heading('Sending')+title()+paragraph('Checking the latest turn…')+button('check','Check status'),'check');
    void track('confirm');
  }
  function back() {
    if (pending) return uncertain();
    if (page==='result') { result=undefined; return load(); }
    if (depth===0) return disconnect();
    if (depth===3) {
      discard();
      move('compose',2);
      return compose();
    }
    if (depth===2) {
      draft='';
      move('thread',1);
      return read();
    }
    const index=rows.indexOf(selected)-start;
    selected=thread=undefined;
    move('list',0);
    list('pick'+index);
  }
  function activate(key) {
    if (closed) return;
    if (key==='leave') return disconnect();
    if (key==='check') return track('receipt');
    if (key==='refresh') return load();
    if (key==='edit'||key==='cancel') return history.back();
    if (key==='threads') {
      if (page==='result') { result=undefined; return load(); }
      return history.back();
    }
    if (key==='respond') { move('compose',2); return compose(); }
    if (key==='review') return prepare();
    if (key==='confirm') return confirm();
    if (key==='earlier'||key==='later') { start+=key==='later'?3:-3; return list(); }
    if (/^pick[0-2]$/.test(key)) return open(rows[start+Number(key[4])]);
    if (key==='next'||key==='prev') {
      part+=key==='next'?1:-1;
      if (page==='review') return preview();
      if (page==='result') return finish();
      return read();
    }
    if (key==='toggle') { question=!question; part=0; return read(); }
    if (key==='older'||key==='newer') { turn+=key==='older'?1:-1; question=false; part=0; read(); }
  }
  let idle;
  function touch() {
    clearTimeout(idle);
    if (!closed) idle=setTimeout(()=>disconnect('Idle. Link again.'),120000);
  }
  function close() {
    closed=true;
    serial++;
    clearTimeout(idle);
    clearTimeout(poll);
    rows=[];
    review=selected=thread=result=pending=undefined;
    draft='';
  }
  touch();
  void load();
  return {activate,back,touch,close};
}
