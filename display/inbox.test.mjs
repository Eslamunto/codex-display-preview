import test from 'node:test';
import assert from 'node:assert/strict';
import {setImmediate as tick} from 'node:timers/promises';
import {inbox} from './public/saved.js';

function fixture(t,reply='What else?') {
  const states=[],calls=[];
  const visit=state=>states.push(state);
  const old={history:globalThis.history,document:globalThis.document};
  globalThis.history={pushState:visit,replaceState:visit,back:()=>view.back()};
  globalThis.document={querySelector:()=>({value:reply})};
  const root={dataset:{}};
  const item={handle:'opaque',title:'Practice',updatedAt:1234};
  const api=async(action,data)=>{
    calls.push({action,data});
    switch (action) {
      case 'list':return {items:[item]};
      case 'open':return {canReply:true,turns:[{answer:'Answer',question:'Question'}]};
      case 'review':return {...item,text:data.text,ticket:'test-ticket'};
      case 'confirm':throw Error('Timeout after submission');
      case 'receipt':return {ticket:'test-ticket',status:'completed',answer:'Received'};
    }
  };
  const view=inbox({root,api,mode:'reply',project:'Sample',disconnect:()=>view.close(),
    button:(_id,text)=>text,heading:text=>text,label:text=>text,cluster:(...buttons)=>buttons.join(' '),
    escape:text=>text,focus:key=>{root.focused=key;}});
  t.after(()=>{view.close();Object.assign(globalThis,old);});
  return {view,root,calls,states};
}
test('review after composer commit requires explicit send and only checks a lost receipt',async t=>{
  const {view,root,calls,states}=fixture(t,'What\nelse?');
  await tick();
  await view.activate('pick0');
  view.activate('respond');
  assert.equal(root.focused,'question');
  await view.activate('review');
  assert.equal(root.focused,'edit');
  assert.match(root.innerHTML,/What else\?/);
  assert.equal(calls.at(-1).action,'review');
  view.activate('confirm');
  await tick();
  assert.match(root.innerHTML,/Check delivery/);
  await view.activate('check');
  assert.match(root.innerHTML,/Received/);
  assert.deepEqual(calls.map(c=>c.action),['list','open','review','confirm','receipt']);
  assert.doesNotMatch(JSON.stringify(states),/Practice|opaque|What|test-ticket|Received/);
});
test('back from review discards a draft without sending and returns to its list',async t=>{
  const {view,root,calls}=fixture(t);
  await tick();
  await view.activate('pick0');
  view.activate('respond');
  await view.activate('review');
  view.back();
  assert.equal(root.focused,'question');
  view.back();
  view.back();
  assert.equal(root.focused,'pick0');
  assert.deepEqual(calls.map(c=>c.action),['list','open','review','discard']);
});
