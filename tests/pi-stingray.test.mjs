import test from 'node:test';
import assert from 'node:assert/strict';
import stingray from '../plugin-pi/stingray.mjs';

const yes = {model:'jev-1.16.0',scores:{no_action:.99,broken_promise:.99,wrong_language:0}};
const text = '我現在就去修正錯誤，接著執行完整測試。';
function fixture(decide = () => yes) {
  const events = new Map();
  const on = (name, fn) => events.set(name, fn);
  const abort = new AbortController();
  let checks = 0;
  stingray({on, events:{on}}, {enabled:true, decide: body => { checks++; return decide(body); }});
  const ctx = {cwd:'/tmp/synthetic',signal:abort.signal,hasPendingMessages:()=>false,ui:{notify(){}}};
  const boundary = {outcome:'completed',continue:false,entries:[],context:{pendingMessages:[],canContinue:false,contextEntries:[{sourceEntry:{id:'reply'}}]}};
  const send = (name, e) => events.get(name)(e,ctx);
  const end = (reply=text) => send('turn_end',{...boundary,messageEntryId:'reply',message:{role:'assistant',stopReason:'stop',content:[{type:'text',text:reply}]}});
  send('before_agent_start',{messageType:'user'});
  return {send,end,ctx,abort,checks:()=>checks,settle:overrides=>send('agent_before_settle',{...boundary,...overrides})};
}

test('no opt-in means no event registration, even with Claude flags', () => {
  const old=process.env.STINGRAY;
  try { process.env.STINGRAY='1'; stingray({on:assert.fail,events:{on:assert.fail}}); }
  finally { if(old===undefined) delete process.env.STINGRAY; else process.env.STINGRAY=old; }
});
test('one continuation at most, never inject the reply or provider text', async () => {
  const f=fixture(); await f.end(); const result=f.settle();
  assert.equal(result.continue,true); assert.equal(result.entries.length,1);
  assert.equal(result.entries[0].content.includes(text),false);
  await f.end(); assert.equal(f.settle(),undefined); assert.equal(f.checks(),1);
});
test('abort, pending input, another handler, stale entry or unknown state invalidate a candidate',async()=>{
  for(const change of [f=>f.abort.abort(),f=>{f.ctx.hasPendingMessages=()=>true},f=>f.send('input',{}),f=>f.send('subagent:async-started',{id:'child'})]) {
    const f=fixture(); await f.end(); change(f); assert.equal(f.settle(),undefined);
  }
  for(const override of [{outcome:'aborted'},{outcome:'error'},{outcome:undefined},{continue:true},{entries:[{type:'custom'}]},{context:{}},{context:{pendingMessages:[],canContinue:false,contextEntries:[{sourceEntry:{id:'other'}}]}}]) {
    const f=fixture(); await f.end(); assert.equal(f.settle(override),undefined);
  }
});
test('approval and waiting messages never reach the judge',async()=>{
  for(const reply of ['等子代理回來。','計畫已完成，請先核准。','Waiting for a background task.','PAUSED_NEEDS_USER','繼續嗎？']) {
    const f=fixture(); await f.end(reply); assert.equal(f.settle(),undefined); assert.equal(f.checks(),0);
  }
});
