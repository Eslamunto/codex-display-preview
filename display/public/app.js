import {samples, prompts, paginate, nextFocus} from './model.js';

const remote = location.protocol==='https:';
let activeChannel, approval, saved, pairingMode, deviceKey;
const root = document.querySelector('#root');
const paths = {
  mac:'M3 4h18v13H3z M8 21h8 M12 17v4',
  plus:'M12 5v14 M5 12h14',
  folder:'M2 6a2 2 0 0 1 2-2h6l3 3h7a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2z M2 10h20',
  pack:'M9 5V3h6v2 M5 20V11a7 6 0 0 1 14 0v9q0 1-1 1H6q-1 0-1-1 M8 21v-7h8v7 M10 9h4',
  next:'m9 5 7 7-7 7', prev:'m15 5-7 7 7 7',
  chat:'M4 3h16q2 0 2 2v11q0 2-2 2H9l-6 4V5q0-2 1-2 M8 9h9 M8 13h5',
  send:'m4 5 17 7-17 7 3-7z M7 12h14',
  lock:'M5 10h14v11H5z M8 10V7a4 4 0 1 1 8 0v3 M12 14v3',
  check:'m4 13 5 5L20 6',
};
const icon = (name,cls='') => '<svg aria-hidden="true" class="'+cls+'" viewBox="0 0 24 24"><path d="'+paths[name]+'"/></svg>';
const escape = value => String(value).replace(/[&<>"']/g, c => ({
  '&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'
})[c]);
const button = (id,label,cls='',symbol='') =>
  '<button id="'+id+'" class="'+cls+'">'+(symbol ? icon(symbol) : '')+escape(label)+'</button>';
const row = (id,item) => '<button id="'+id+'"><span class="art '+(item.icon==='folder'?'violet':'')+'">'+
  icon(item.icon)+'</span><span class="label">'+escape(item.title)+'<small>'+escape(item.detail)+'</small></span>'+icon('next','tail')+'</button>';
const heading = (text,extra='') => '<header><h1>'+escape(text)+'</h1>'+extra+'</header>';
const cluster = (...items) => '<div class="cluster">'+items.join('')+'</div>';
const label = value => '<span class="caption">'+escape(value)+'</span>';

let token = '', draft = '', pending = null, latest = null, generation = 0, timer, expiry, heartbeat, busy = false;
let epoch = crypto.randomUUID();
const home = () => ({name:'home',depth:0,epoch});
let screen = home();
history.replaceState(screen,'');

function show(next, replace=false) {
  if (!replace) history.replaceState({...screen, focus:document.activeElement?.id, epoch},'');
  const depth = next.name==='home' ? 0 : screen.depth + (replace ? 0 : 1);
  screen = {...next,depth,epoch};
  history[replace ? 'replaceState' : 'pushState'](screen,'');
  paint();
}
function focus(id) {
  const el = document.getElementById(id) || root.querySelector('button');
  el?.focus({preventScroll:true});
  el?.scrollIntoView({block:'nearest'});
}
function disconnect(message='') {
  if (token) void api('disconnect').catch(()=>{});
  clearSession(message);
}
function clearSession(message='') {
  saved?.close();
  saved=pairingMode=undefined;
  generation++;
  epoch=crypto.randomUUID();
  clearTimeout(expiry);
  clearInterval(heartbeat);
  clearTimeout(timer);
  busy = false;
  token = draft = '';
  activeChannel=approval=undefined;
  latest = pending = null;
  show({name:'home', message},true);
}
window.addEventListener('popstate', e => {
  if (saved) return saved.back();
  const old = screen.name;
  if (old==='pair') { approval=pairingMode=undefined; busy=false; }
  screen = e.state?.epoch === epoch ? e.state : home();
  if (old==='compose' && screen.name!=='review') draft='';
  if ((screen.name==='pair' && (token || screen.reconnect)) || (screen.name==='review' && !draft)
      || (screen.name==='compose' && pending)) screen=home();
  if (screen.name==='home') draft='';
  paint();
});
function paint(error='') {
  let html, selected = screen.focus;
  root.dataset.screen = screen.name;
  const notice = error || screen.message;
  const alert = notice ? '<p class="notice" role="alert">'+escape(notice)+'</p>' : '';
  switch (screen.name) {
    case 'home':
      html = '<header><div class="line"><span class="logo"></span><h1>Codex Display</h1></div>'+
        button('mac',token?'Demo':deviceKey?'Manage':'Link Mac','small'+(token?' online':''),'mac')+'</header>'+alert+
        (deviceKey && !token ? button('reconnect','Open threads','primary','lock') :
          pending ? button('task','View request','primary','chat') :
          button('ask',token && latest ? 'Ask a follow-up':'Ask Codex','primary','plus'))+
        (latest ? '<h2>Latest on Mac</h2>'+row('latest',latest) : '')+
        '<h2>Sample threads</h2>'+samples.map((s,i)=>row('s'+i,s)).join('');
      selected ||= deviceKey && !token?'reconnect':pending?'task':'ask';
      break;
    case 'answer': {
      const item = screen.source==='latest' ? latest : samples[screen.source];
      if (!item) return show({name:'home'},true);
      const count = item.pages.length, n = Math.min(screen.page,count-1);
      html = heading(item.title,'<span class="counter">'+(n+1)+' / '+count+'</span>')+
        label(screen.source==='latest'?'Codex · Demo':'Sample answer')+
        '<p class="copy">'+escape(item.pages[n])+'</p>'+
        cluster(n ? button('prev','Previous','','prev'):'',
          n+1<count ? button('next','Next','primary','next'):button('home','Done','primary','check'));
      selected ||= n+1<count?'next':'home';
      break;
    }
    case 'mac':
      html = heading('Mac connection')+label('Demo · Read only')+
        '<p>Codex can read the temporary Demo folder. Your saved Mac threads stay private.</p>'+
        '<p class="detail">Disconnect to end this conversation and clear the lens.</p>'+
        cluster(button('home','Done'),button('disconnect','Disconnect'));
      break;
    case 'pair':
      if (remote && screen.reconnect) {
        html=heading('Open threads',icon('lock'))+'<p>Checking your Mac…</p>'+button('cancel','Cancel');
        break;
      }
      if (remote) {
        const digits=approval?.digits;
        html=heading('Link Mac',icon('lock'))+label(pairingMode==='reply'?'Saved · Text replies':pairingMode==='browse'?'Saved · Read only':pairingMode==='demo'?'Encrypted · Demo':'Encrypted link')+
          (digits ? '<p>Type this number in the Mac relay window and press Return.</p>'+
            '<p class="digits">'+digits.slice(0,4)+' '+digits.slice(4)+'</p>'+
            '<p class="detail">Waiting for approval…</p>' :
            '<p>On the Mac use B to browse, T to reply or P for Demo. TT for 7 days only if listed. Press Return, then choose Show code.</p>')+
          alert+cluster(button('cancel','Cancel'),digits?'':button('link','Show code','primary'));
        if (!digits && deviceKey) html+=button('forget','Forget this Mac');
        selected=digits?'cancel':'link';
        break;
      }
      html = heading('Link Mac',icon('lock'))+
        '<p>In the standalone launcher on your Mac, type P and press Return.</p>'+
        '<input id="code" aria-label="Mac code" type="password" inputmode="numeric" maxlength="8" autocomplete="off" placeholder="8-digit code">'+
        alert+cluster(button('cancel','Cancel'),button('link','Link Mac','primary'));
      selected ||= 'code';
      break;
    case 'compose':
      html = heading(latest?'Follow-up':'Ask Codex')+label(token?'Demo · Read only':'Demo · Link Mac to send')+
        '<textarea id="question" rows="2" maxlength="120" aria-label="Question" placeholder="Type a question…" autocomplete="off">'+escape(draft)+'</textarea>'+
        alert+button('review','Review question','primary','next')+
        '<h2>Quick questions</h2>'+prompts.map((p,i)=>button('q'+i,p)).join('');
      selected ||= draft?'review':'q0';
      break;
    case 'review':
      if (!draft) return show({name:'home'},true);
      html = heading('Review question')+label('Demo · Read only')+
        '<p class="copy">'+escape(draft)+'</p>'+alert+
        '<p class="detail">Sending uses the Codex account on your Mac.</p>'+
        cluster(button('edit','Edit'),token?button('send','Send','primary','send'):button('pair','Link Mac','primary','mac'));
      selected ||= 'edit';
      break;
    case 'task':
      if (!pending) return show({name:'home'},true);
      html = heading('Demo')+label(pending.uncertain?'Delivery unverified':'Asking Codex')+
        '<p>'+escape(pending.uncertain?'Check the existing request. Your question will not be resent.':'Waiting for the Mac…')+'</p>'+
        alert+cluster(pending.uncertain?button('check','Check status','primary'):'',
          button('stop','Cancel request'),button('home','Home'));
      selected ||= pending.uncertain?'check':'home';
      break;
  }
  root.innerHTML = html;
  root.scrollTop = 0;
  focus(selected);
  if (screen.name==='review'||screen.name==='answer') root.scrollTop=0;
}

async function api(action, payload = {}, auth = token) {
  if (remote) return activeChannel.call(action,payload,auth);
  const response = await fetch('./api/'+action,{
    method:'POST',keepalive:action==='disconnect',cache:'no-store',credentials:'omit',redirect:'error',
    signal:AbortSignal.timeout(6500),
    headers:{'Content-Type':'application/json',...(auth?{Authorization:'Bearer '+auth}:{})},
    body:JSON.stringify(payload)
  });
  if (!response.ok) throw Object.assign(new Error(),{status:response.status});
  return response.json();
}
async function requestApproval(route,remembered) {
  const {link}=await import('./channel.js');
  const candidate=await link(location.origin,async(path,data,keepalive=false)=>{
    const response=await fetch('/'+path,{
      method:'POST',credentials:'omit',cache:'no-store',redirect:'error',keepalive,
      headers:{'Content-Type':'application/json'},body:JSON.stringify(data),
      signal:AbortSignal.timeout(45000)
    });
    if (!response.ok) throw Object.assign(Error(),{status:response.status});
    return response.json();
  },remembered);
  if (route!==screen) throw Error();
  approval=candidate;
  paint();
  while (route===screen && approval===candidate) {
    const result=await candidate.call('approval');
    if (result.waiting && route===screen && pairingMode!==result.mode) {
      pairingMode=result.mode;
      paint();
    }
    if (!result.waiting) {
      if (route!==screen) {
        void candidate.call('disconnect',{},result.token).catch(()=>{});
        throw Error();
      }
      if (result.remember) {
        try {
          const {rememberDevice}=await import('./channel.js');
          const key=await rememberDevice(await candidate.rememberKey());
          if (route!==screen || document.hidden) throw Error();
          await candidate.call('remember',{},result.token);
          deviceKey=key;
          result.notice='Remembered for 7 days';
        } catch {
          deviceKey=undefined;
          const {forgetDevice}=await import('./channel.js');
          await forgetDevice().catch(()=>{});
          result.notice='Use a code next time. To clear trust, press R on Mac.';
        }
      }
      if (route!==screen || document.hidden) {
        void candidate.call('disconnect',{},result.token).catch(()=>{});
        throw Error();
      }
      activeChannel=candidate;
      approval=undefined;
      return result;
    }
    await new Promise(resolve=>setTimeout(resolve,2000));
  }
  throw Error();
}
async function pair(remembered) {
  const code = document.querySelector('#code')?.value;
  if (!remote && !/^\d{8}$/.test(code)) return paint('Enter all eight digits.');
  const at = generation, route = screen;
  busy=true;
  try {
    const result = remote ? await requestApproval(route,remembered) : await api('pair',{code});
    if (generation!==at || route!==screen) {
      void api('disconnect',{},result.token).catch(()=>{});
      return;
    }
    if (result.mode==='browse'||result.mode==='reply') {
      let inbox;
      try { ({inbox}=await import('./saved.js')); }
      catch {
        void api('disconnect',{},result.token).catch(()=>{});
        if (at===generation) clearSession('Update unavailable. Reload and pair again.');
        return;
      }
      if (generation!==at || route!==screen || document.hidden) return;
      token=result.token;
      draft='';
      latest=pending=undefined;
      busy=false;
      saved=inbox({root,api,disconnect,initialNotice:result.notice,mode:result.mode,project:result.project,
        button,heading,label,cluster,escape,focus});
    } else token=result.token;
    expiry=setTimeout(()=>clearSession(deviceKey?'Session ended. Open threads again.':'Connection expired. Link the Mac again.'),result.ttlMs);
    // Clear an idle lens promptly when the launcher is closed or access is revoked.
    heartbeat=setInterval(async()=>{
      try { await api('session'); }
      catch {
        if (at===generation) clearSession(deviceKey?'Connection lost. Try Open threads.':'Connection lost. Link the Mac again.');
      }
    },10000);
    // Restore the originating screen without pushing a duplicate review.
    if (!saved) history.back();
  } catch (err) {
    if (at===generation && route===screen && remote) {
      approval=undefined;
      pairingMode=undefined;
      if (remembered) {
        // A network failure or stale challenge does not invalidate the
        // locally stored key. Never erase it on a provider error response.
        return clearSession(err.status===401?'Access denied. Check the Mac or use Manage.':
          err.status===409?'Mac busy. Try again shortly.':'Check Display Relay, then try Open threads again.');
      }
      paint([401,409].includes(err.status)?'Select a mode on the Mac to start again.':'Check the relay and try again.');
    } else if (at===generation && route===screen) paint(err.status===401?'Code invalid or expired.':'Mac unavailable. Check the launcher.');
  } finally { if (at===generation && route===screen) busy=false; }
}

async function track(action='status') {
  const request=pending;
  if (!request) return;
  if (request.submitting) {
    if (action==='cancel') request.cancelRequested=true;
    return;
  }
  request.submitting=action==='ask';
  clearTimeout(timer);
  const seq=++request.seq;
  try {
    const result = await api(action,{id:request.id,...(action==='ask'?{text:request.text}:{})});
    if (pending!==request || request.seq!==seq) return;
    if (result.status==='running') {
      const refresh=request.uncertain;
      request.uncertain=false;
      if (refresh && screen.name==='task') paint();
      timer=setTimeout(()=>track(),1250);
      return;
    }
    pending=null;
    if (result.status==='completed') {
      latest={title:'Demo answer',icon:'chat',detail:request.text.slice(0,26),pages:paginate(result.answer)};
      if (screen.name==='task') show({name:'answer',source:'latest',page:0},true);
      else if (screen.name==='home') paint();
    } else {
      latest=null;
      show({name:'home',message:result.status==='cancelled'?'Request cancelled.':'Codex could not answer.'},true);
    }
  } catch (err) {
    if (pending!==request || request.seq!==seq) return;
    if (err.status===401) return clearSession(deviceKey?'Session ended. Open threads again.':'Connection expired. Link the Mac again.');
    if (action==='ask' && [400,409,429].includes(err.status)) {
      pending=null;
      draft=request.text;
      if (screen.name==='task') show({name:'review'},true);
      return paint(err.status===429?'Session limit reached. Disconnect and link again.':'Request declined.');
    }
    request.uncertain=true;
    if (screen.name==='task') paint(err.status===404?'No matching request. Disconnect to reset.':'Mac unavailable.');
  } finally {
    request.submitting=false;
    if (pending===request && request.cancelRequested) {
      request.cancelRequested=false;
      void track('cancel');
    }
  }
}
function activate(id) {
  if (saved) { saved.touch(); return saved.activate(id); }
  if (busy && id!=='cancel') return;
  if (id==='home') return history.go(-screen.depth);
  if (id==='cancel'||id==='edit') return history.back();
  if (id==='reconnect' && deviceKey) {
    show({name:'pair',reconnect:true});
    return pair(deviceKey);
  }
  if (id==='forget') {
    deviceKey=undefined;
    void import('./channel.js').then(c=>c.forgetDevice()).then(()=>clearSession('Forgot Mac. Use R on the Mac to revoke.'))
      .catch(()=>clearSession('Use R on the Mac to revoke.'));
    return;
  }
  if (id==='mac') return show({name:token?'mac':'pair'});
  if (id==='pair') return show({name:'pair'});
  if (id==='link') return pair();
  if (id==='disconnect') {
    void api('disconnect').catch(()=>{});
    return clearSession();
  }
  if (id==='s0'||id==='s1'||id==='latest') return show({name:'answer',source:id==='latest'?id:Number(id[1]),page:0});
  if (id==='next'||id==='prev') return show({...screen,focus:undefined,page:screen.page+(id==='next'?1:-1)},true);
  if (id==='ask') return show({name:'compose'});
  if (id==='review'||id==='q0'||id==='q1') {
    draft=(id==='review'?document.querySelector('#question').value:prompts[Number(id[1])]).trim();
    if (!draft) return paint('Enter a question or choose one below.');
    show({name:'review'});
  }
  if (id==='send' && token && draft && !pending) {
    pending={id:crypto.randomUUID(),text:draft,seq:0};
    draft='';
    show({name:'task'},true);
    void track('ask');
  }
  if (id==='task') show({name:'task'});
  if (id==='check') void track();
  if (id==='stop') void track('cancel');
}
root.addEventListener('click',event=>{
  const target=event.target.closest('button');
  if (target) activate(target.id);
});
root.addEventListener('input',event=>{
  if (saved) return saved.touch();
  if (event.target.id==='question') draft=event.target.value;
});
window.addEventListener('keydown',e=>{
  saved?.touch();
  if (e.isComposing || e.altKey || e.metaKey || e.ctrlKey) return;
  if (e.key==='Escape') { e.preventDefault(); if (!e.repeat && (saved||screen.name!=='home')) history.back(); return; }
  const id=document.activeElement?.id;
  if (e.key==='Enter') {
    // Let Display activate its native text composer. Review and Send each
    // require a separate button selection, even after the composer closes.
    if (saved && id==='question') return;
    if (e.repeat) e.preventDefault();
    else if (id==='code'||id==='question') {e.preventDefault();focus(id==='code'?'link':'review');}
    return;
  }
  if (!e.key.startsWith('Arrow')) return;
  if (saved && ['ArrowUp','ArrowDown'].includes(e.key)) {
    const down=e.key==='ArrowDown';
    const rect=document.activeElement?.getBoundingClientRect();
    if (rect && ((down && rect.bottom>root.clientHeight) ||
        (!down && root.scrollTop>0 && !root.querySelector('button:focus')?.closest('header') &&
        ['saved-review','saved-thread','saved-result'].includes(root.dataset.screen)))) {
      root.scrollBy(0,root.clientHeight*(down ? .55 : -.55));
      e.preventDefault();
      return;
    }
  }
  if (screen.name==='review' || screen.name==='answer') {
    if (e.key==='ArrowUp' || e.key==='ArrowDown') {
      e.preventDefault();
      root.scrollBy(0,root.clientHeight * (e.key==='ArrowUp' ? -.6 : .6));
      return;
    }
  }
  if ((id==='code'||id==='question') && ['ArrowLeft','ArrowRight'].includes(e.key)) return;
  const rows=[...root.children].map(child=>[child,...child.querySelectorAll('button')]
    .filter(el=>el.matches('button,input,textarea')).map(el=>el.id)).filter(row=>row.length);
  e.preventDefault();
  focus(nextFocus(rows,id,e.key));
});
function hide() {
  if (!token && !draft && screen.name==='home') return;
  disconnect();
}
document.addEventListener('visibilitychange',()=>{ if(document.hidden) hide(); });
window.addEventListener('pagehide',hide);
paint();

if (remote) {
  async function restoreDevice() {
    if (deviceKey || token || saved || busy || document.hidden) return;
    const at=generation;
    try {
      const {loadDevice}=await import('./channel.js');
      const key=await loadDevice();
      if (!key || at!==generation || deviceKey || token || saved || busy) return;
      deviceKey=key;
      if (screen.name==='home') paint();
    } catch { /* Keep manual pairing available. */ }
  }
  window.addEventListener('pageshow',restoreDevice);
  document.addEventListener('visibilitychange',restoreDevice);
  void restoreDevice();
}
