import {test,expect} from 'bun:test';
import {mkdtemp,readFile,writeFile,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {NativeClaudeRunner} from './chat-native';
import {ChatSessions} from './chat-sessions';
import {isChatRuntimePid,isChatProviderSession} from './chat-claude';

async function fixture(idleMs=10000){
 const root=await mkdtemp(join(tmpdir(),'chat-worker-')),executable=join(root,'fake-claude');
 await writeFile(executable,`#!${process.execPath}
import {appendFileSync,existsSync,readFileSync,writeFileSync} from 'node:fs';
appendFileSync('launches.jsonl',JSON.stringify(process.argv.slice(2))+'\\n');
let buffer='';for await(const chunk of Bun.stdin.stream()){buffer+=new TextDecoder().decode(chunk);let end;while((end=buffer.indexOf('\\n'))>=0){let line=buffer.slice(0,end);buffer=buffer.slice(end+1);if(!line.trim())continue;
const raw=JSON.parse(line);
if(raw.message.content==='/compact'){
 const out=e=>console.log(JSON.stringify({...e,session_id:raw.session_id}));appendFileSync('compactions.txt','compact\\n');
 const finish=()=>{out({type:'system',subtype:'status',status:'compacting'});out({type:'system',subtype:'compact_boundary',compact_metadata:{trigger:'manual',pre_tokens:200000,post_tokens:12000}});out({type:'user',message:{role:'user',content:'COMPACT_SUMMARY'}});out({type:'result',subtype:'success',result:''});};
 if(existsSync('slow-compact'))setTimeout(finish,600);else finish();continue;
}
const message=raw,p=JSON.parse(message.message.content),sid=message.session_id;
const emit=e=>console.log(JSON.stringify({...e,session_id:sid}));
emit({type:'system',subtype:'init',tools:['Read','Write','Edit','Bash','Skill','mcp__probe__echo'],mcp_servers:[{name:'probe',status:'connected'}]});
if(p.currentMessage==='tool'){
 for(const name of ['Read','Bash','Skill','mcp__probe__echo']){
  emit({type:'stream_event',event:{type:'content_block_start',content_block:{type:'tool_use',id:name,name}}});
  emit({type:'assistant',message:{content:[{type:'tool_use',id:name,name,input:{secret:'TOOL_INPUT'}}]}});
  emit({type:'user',message:{content:[{type:'tool_result',tool_use_id:name,content:'TOOL_RESULT'}]}});
 }
 emit({type:'stream_event',parent_tool_use_id:'agent',event:{type:'content_block_delta',delta:{type:'text_delta',text:'SUBAGENT_TEXT'}}});
 emit({type:'result',parent_tool_use_id:'agent',subtype:'success',result:'SUBAGENT_RESULT'});
 appendFileSync('actions.txt','one action\\n');
 emit({type:'stream_event',event:{type:'content_block_delta',delta:{type:'text_delta',text:'Tools completed'}}});
 emit({type:'result',subtype:'success',result:'Tools completed'});continue;
}
if(p.currentMessage==='tool-wait'){
 const child=Bun.spawn([process.execPath,'-e',"setTimeout(()=>{},60000)"],{stdin:'ignore',stdout:'ignore',stderr:'ignore'});
 writeFileSync('tool-child.pid',String(child.pid));
 emit({type:'stream_event',event:{type:'content_block_delta',delta:{type:'text_delta',text:'Tool running'}}});continue;
}
if(p.currentMessage==='big-context'||p.currentMessage==='small-context'){
 const big=p.currentMessage==='big-context';
 emit({type:'assistant',message:{id:'ctx-'+Date.now(),content:[{type:'text',text:'Context reply'}],usage:{input_tokens:3,cache_read_input_tokens:big?190000:9000,cache_creation_input_tokens:big?10000:1000}}});
 emit({type:'result',subtype:'success',result:'Context reply'});continue;
}
if(p.currentMessage==='stream-500'){
 for(let i=0;i<500;i++)emit({type:'stream_event',event:{type:'content_block_delta',delta:{type:'text_delta',text:'word '}}});
 setTimeout(()=>{emit({type:'assistant',message:{id:'long-reply',content:[{type:'text',text:'word '.repeat(500)}]}});emit({type:'result',subtype:'success',result:'word '.repeat(500)});},400);continue;
}
if(p.currentMessage==='partial'){emit({type:'stream_event',event:{type:'content_block_delta',delta:{type:'text_delta',text:'Partial reply'}}});continue;}
if(p.currentMessage.startsWith('agent-wait')){
 emit({type:'assistant',message:{id:'launch-agent',content:[{type:'text',text:'Delegating the check.'},{type:'tool_use',id:'delegated-agent',name:'Agent',input:{description:'Check callers',subagent_type:'explorer'}}]}});
 emit({type:'user',message:{content:[{type:'tool_result',tool_use_id:'delegated-agent',content:'Async agent launched successfully. internal metadata'}]}});
 emit({type:'stream_event',parent_tool_use_id:'delegated-agent',event:{type:'content_block_delta',delta:{type:'text_delta',text:'Reading callers'}}});
 emit({type:'result',subtype:'success',result:'The check is delegated.'});
 if(p.currentMessage!=='agent-wait-forever')setTimeout(()=>{
  emit({type:'result',parent_tool_use_id:'delegated-agent',subtype:'success',result:'Found three callers'});
  if(p.currentMessage==='agent-wait-followup'){
   emit({type:'system',subtype:'task_notification',task_id:'task-one',tool_use_id:'delegated-agent',status:'completed',summary:'Found three callers'});
   emit({type:'assistant',message:{id:'background-report',content:[{type:'text',text:'The child review is complete.'}]}});
   emit({type:'result',subtype:'success',result:'The child review is complete.'});
  }
 },200);
 continue;
}
let state={};try{state=JSON.parse(readFileSync('native-state.json','utf8'));}catch{}
if(p.currentMessage.startsWith('Remember'))state.fact=p.currentMessage;
writeFileSync('native-state.json',JSON.stringify(state));
const text=JSON.stringify({fact:state.fact,memory:p.privateMemory,system:readFileSync('instructions.txt','utf8'),imported:p.importedHistory?.length??0});
emit({type:'stream_event',event:{type:'content_block_delta',delta:{type:'text_delta',text}}});emit({type:'result',subtype:'success',result:text});
}}
`,{mode:0o700});
 const runner=new NativeClaudeRunner(executable,idleMs),chats=new ChatSessions(join(root,'store'),runner);await chats.ready;
 return {root,executable,runner,chats,close:async()=>{await chats.close();await rm(root,{recursive:true,force:true});}};
}
async function send(chats:ChatSessions,id:string,text:string,requestID=text){await chats.send(id,{text,requestID});await chats.settled(id);return await chats.detail(id);}

test('warm native worker handles successive turns; edited instructions restart and resume the same conversation',async()=>{
 const f=await fixture();try{
  const s=await f.chats.create({name:'Scout',instructions:'Before',memory:'Pip'});
  await send(f.chats,s.id,'Remember willow');
  const directory=join(f.root,'store',s.id,'provider'),first=JSON.parse(await readFile(join(directory,'worker.json'),'utf8'));
  expect(isChatRuntimePid(first.pid)).toBe(true);expect(isChatProviderSession(first.sessionID)).toBe(true);
  let d=await send(f.chats,s.id,'Recall');expect(d.session.state).toBe('idle');expect(d.messages.at(-1)!.text).toContain('Remember willow');
  const second=JSON.parse(await readFile(join(directory,'worker.json'),'utf8'));expect(second.pid).toBe(first.pid);
  await f.chats.update(s.id,{revision:s.revision,instructions:'After',memory:'Miso'});d=await send(f.chats,s.id,'Updated recall');
  expect(d.session.providerSessionID).toBe(first.sessionID);expect(d.session.providerRevision).toBe(2);
  expect(d.messages.at(-1)!.text).toContain('Miso');expect(d.messages.at(-1)!.text).toContain('After');
  const launches=(await readFile(join(directory,'launches.jsonl'),'utf8')).trim().split('\n').map(line=>JSON.parse(line));
  expect(launches).toHaveLength(2);expect(launches[0]).toContain('--session-id');expect(launches[1]).toContain('--resume');
  expect(launches[0]).not.toContain('--no-session-persistence');expect(launches[1]).toContain('--system-prompt-snapshot');
  expect(launches[1].join(' ')).not.toContain('Miso');expect(launches[1].join(' ')).not.toContain('After');
 }finally{await f.close();}
});

test('idle shutdown preserves native identity and the next message resumes saved context',async()=>{
 const f=await fixture(20);try{
  const s=await f.chats.create({name:'Scout'});let d=await send(f.chats,s.id,'Remember birch');const id=d.session.providerSessionID;
  await Bun.sleep(100);d=await send(f.chats,s.id,'Recall');expect(d.session.providerSessionID).toBe(id!);expect(d.messages.at(-1)!.text).toContain('Remember birch');
 }finally{await f.close();}
});

test('background child activity persists beyond the parent reply and completes without completing another turn',async()=>{
 const f=await fixture();try{
  const s=await f.chats.create({name:'Scout'});const d=await send(f.chats,s.id,'agent-wait');
  expect(d.session.state).toBe('idle');expect(d.transcript[0]!.agents[0]!.status).toBe('running');
  expect((await f.chats.sessions())[0]!.busy).toBe(true);
  await expect(f.chats.send(s.id,{text:'Another',requestID:'next'})).rejects.toThrow('child agent');
  for(let n=0;n<100&&(await f.chats.detail(s.id)).transcript[0]!.agents[0]!.status==='running';n++)await Bun.sleep(10);
  const complete=await f.chats.detail(s.id);
  expect(complete.transcript[0]!.agents[0]!.status).toBe('completed');expect((await f.chats.sessions())[0]!.busy).toBe(false);
  expect((await f.chats.childMessages(s.id,'delegated-agent')).messages.at(-1)!.text).toBe('Found three callers');
  expect(complete.messages.at(-1)!.text).toBe('The check is delegated.');
  await f.chats.close();
  const reopened=new ChatSessions(join(f.root,'store'),new NativeClaudeRunner(f.executable));
  try{expect((await reopened.detail(s.id)).transcript[0]!.agents[0]!.status).toBe('completed');}
  finally{await reopened.close();}
 }finally{await f.close();}
});

test('stop also retires a background child after its parent turn ended',async()=>{
 const f=await fixture();try{
  const s=await f.chats.create({name:'Scout'});await send(f.chats,s.id,'agent-wait-forever');
  await f.chats.interrupt(s.id);
  expect((await f.chats.detail(s.id)).transcript[0]!.agents[0]!.status).toBe('stopped');
  expect((await f.chats.sessions())[0]!.busy).toBe(false);
 }finally{await f.close();}
});

test('background follow-up retains the warm worker and finishes busy only after the follow-up',async()=>{
 const f=await fixture();try{
  const s=await f.chats.create({name:'Scout'});await send(f.chats,s.id,'agent-wait-followup');
  await Bun.sleep(300);
  const d=await f.chats.detail(s.id);expect(d.transcript[0]!.messages.at(-1)!.text).toBe('The child review is complete.');
  expect(d.session.backgroundWorking).toBe(false);expect((await f.chats.sessions())[0]!.busy).toBe(false);
  await send(f.chats,s.id,'Next');
  expect((await readFile(join(f.root,'store',s.id,'provider','launches.jsonl'),'utf8')).trim().split('\n')).toHaveLength(1);
 }finally{await f.close();}
});

test('idle timeout leaves a running child alive until it finishes',async()=>{
 const f=await fixture(20);try{
  const s=await f.chats.create({name:'Scout'});await send(f.chats,s.id,'agent-wait');
  await Bun.sleep(60);
  const lease=JSON.parse(await readFile(join(f.root,'store',s.id,'provider','worker.json'),'utf8'));
  expect(()=>process.kill(lease.pid,0)).not.toThrow();
  expect((await f.chats.detail(s.id)).transcript[0]!.agents[0]!.status).toBe('running');
 }finally{await f.close();}
});

test('stop keeps partial text, rejects duplicate replay, and resumes on a new request',async()=>{
 const f=await fixture();try{
  const s=await f.chats.create({name:'Scout'});await f.chats.send(s.id,{requestID:'one',text:'partial'});
  for(let n=0;n<100&&(await f.chats.detail(s.id)).messages.length<2;n++)await Bun.sleep(10);
  await f.chats.interrupt(s.id);await f.chats.settled(s.id);
  const stopped=await f.chats.detail(s.id);expect(stopped.messages.at(-1)!.text).toBe('Partial reply');expect(stopped.turns[0]!.state).toBe('interrupted');
  expect((await f.chats.send(s.id,{requestID:'one',text:'partial'})).duplicate).toBe(true);
  const next=await send(f.chats,s.id,'Continue');expect(next.session.state).toBe('idle');expect(next.session.providerSessionID).toBe(stopped.session.providerSessionID!);
 }finally{await f.close();}
});

test('tool, MCP and skill cycles complete without leaking payloads or replaying actions after resume',async()=>{
 const f=await fixture();try{
  const s=await f.chats.create({name:'Scout'});const d=await send(f.chats,s.id,'tool');
  expect(d.session.state).toBe('idle');expect(d.messages.map(m=>m.text)).toEqual(['tool','Tools completed']);
  expect(d.transcript[0]!.messages.filter(m=>m.kind==='tool_use')).toHaveLength(4);
  expect(d.transcript[0]!.messages.filter(m=>m.kind==='tool_result')).toHaveLength(4);
  expect(d.transcript[0]!.messages.at(-1)!.text).toBe('Tools completed');
  expect(d.transcript[0]!.agents[0]!.status).toBe('completed');
  expect((await f.chats.childMessages(s.id,'agent')).messages.at(-1)!.text).toBe('SUBAGENT_RESULT');
  await f.chats.send(s.id,{text:'tool',requestID:'tool'});await f.chats.settled(s.id);
  const directory=join(f.root,'store',s.id,'provider');
  expect(await readFile(join(directory,'actions.txt'),'utf8')).toBe('one action\n');
  await f.chats.update(s.id,{revision:s.revision,instructions:'Updated instructions',memory:'Miso'});
  const resumed=await send(f.chats,s.id,'tool','second-tool');
  expect(resumed.session.state).toBe('idle');expect(resumed.session.providerSessionID).toBe(d.session.providerSessionID!);
  expect(await readFile(join(directory,'actions.txt'),'utf8')).toBe('one action\none action\n');
 }finally{await f.close();}
});

test('stop terminates the owned worker process group including an active tool child',async()=>{
 const f=await fixture();let childPID:number|undefined;
 try{
  const s=await f.chats.create({name:'Scout'});await f.chats.send(s.id,{text:'tool-wait',requestID:'tool-wait'});
  const pidPath=join(f.root,'store',s.id,'provider','tool-child.pid');
  for(let n=0;n<100;n++){try{childPID=Number(await readFile(pidPath,'utf8'));break;}catch{await Bun.sleep(10);}}
  expect(childPID).toBeGreaterThan(1);process.kill(childPID!,0);
  await f.chats.interrupt(s.id);await f.chats.settled(s.id);
  const d=await f.chats.detail(s.id);expect(d.turns[0]!.state).toBe('interrupted');
  const inspect=Bun.spawnSync(['/bin/ps','-p',String(childPID),'-o','state=']);
  const state=new TextDecoder().decode(inspect.stdout).trim();
  expect(state===''||state.startsWith('Z')).toBe(true);
  expect((await f.chats.send(s.id,{text:'tool-wait',requestID:'tool-wait'})).duplicate).toBe(true);
 }finally{if(childPID){try{process.kill(childPID,'SIGKILL');}catch{}}await f.close();}
});

test('recovery preserves the lease and blocks resume when the worker leader vanished before a tool child',async()=>{
 const root=await mkdtemp(join(tmpdir(),'chat-orphan-group-')),sid=crypto.randomUUID();
 const script=join(root,'leader.ts');let leader:ReturnType<typeof Bun.spawn>|undefined;
 const runner=new NativeClaudeRunner();
 try{
  await writeFile(script,`import {writeFileSync} from 'node:fs';\nconst child=Bun.spawn([process.execPath,'-e','setTimeout(()=>{},60000)'],{stdin:'ignore',stdout:'ignore',stderr:'ignore'});\nwriteFileSync(${JSON.stringify(join(root,'child.pid'))},String(child.pid));process.exit(0);`);
  leader=Bun.spawn([process.execPath,script],{detached:true,stdin:'ignore',stdout:'ignore',stderr:'ignore'});await leader.exited;
  const childPID=Number(await readFile(join(root,'child.pid'),'utf8'));process.kill(childPID,0);
  const lease=JSON.stringify({pid:leader.pid,processGroup:true,sessionID:sid,systemFile:join(root,'instructions.txt')});
  await writeFile(join(root,'worker.json'),lease);
  await expect(runner.recover(root,sid)).rejects.toThrow('prevent overlapping actions');
  expect(await readFile(join(root,'worker.json'),'utf8')).toBe(lease);process.kill(childPID,0);
  process.kill(-leader.pid,'SIGKILL');
  await runner.recover(root,sid);
  await expect(readFile(join(root,'worker.json'),'utf8')).rejects.toThrow('ENOENT');
 }finally{if(leader){try{process.kill(-leader.pid,'SIGKILL');}catch{}}await runner.close();await rm(root,{recursive:true,force:true});}
});

test('host crash retires only its verified orphan worker and never replays the interrupted turn',async()=>{
 const f=await fixture();let child:ReturnType<typeof Bun.spawn>|undefined;let recovered:ChatSessions|undefined;
 try{
  await f.chats.close();const script=join(f.root,'host.ts');
  await writeFile(script,`import {ChatSessions} from ${JSON.stringify(join(import.meta.dir,'chat-sessions.ts'))};
import {NativeClaudeRunner} from ${JSON.stringify(join(import.meta.dir,'chat-native.ts'))};
const chats=new ChatSessions(${JSON.stringify(join(f.root,'store'))},new NativeClaudeRunner(${JSON.stringify(f.executable)}));
const s=await chats.create({name:'Crash probe'});
await chats.send(s.id,{requestID:'saved',text:'Remember cedar'});await chats.settled(s.id);
await chats.send(s.id,{requestID:'interrupted',text:'partial'});
// The running turn is saved about once a second (not per token): wait until the partial
// reply is on disk, which is what a crash keeps.
const turnsDir=${JSON.stringify(join(f.root,'store'))}+'/'+s.id+'/turns';
const {readdir,readFile}=await import('node:fs/promises');
const onDisk=async()=>{for(const n of await readdir(turnsDir))if((await readFile(turnsDir+'/'+n,'utf8')).includes('Partial reply'))return true;return false;};
const waitStart=Date.now();while(!(await onDisk()))await Bun.sleep(10);
if(Date.now()-waitStart>2500)throw Error('partial reply took over 2.5 s to reach disk');
console.log(JSON.stringify({id:s.id}));setInterval(()=>{},1000);
`);
  child=Bun.spawn([process.execPath,script],{stdin:'ignore',stdout:'pipe',stderr:'pipe'});
  const reader=(child.stdout as ReadableStream<Uint8Array>).getReader();
  const first=await Promise.race([reader.read(),Bun.sleep(4000).then(()=>{throw Error('Crash fixture did not start');})]);
  const {id}=JSON.parse(new TextDecoder().decode(first.value));child.kill('SIGKILL');await child.exited;
  recovered=new ChatSessions(join(f.root,'store'),new NativeClaudeRunner(f.executable));await recovered.ready;
  const restored=await recovered.detail(id);expect(restored.session.state).toBe('idle');expect(restored.turns.at(-1)!.state).toBe('interrupted');
  expect(restored.messages.at(-1)!.text).toBe('Partial reply');
  expect((await recovered.send(id,{requestID:'interrupted',text:'partial'})).duplicate).toBe(true);
  const next=await send(recovered,id,'Recall after crash');expect(next.messages.at(-1)!.text).toContain('Remember cedar');
  expect(next.session.providerSessionID).toBe(restored.session.providerSessionID!);
 }finally{child?.kill('SIGKILL');await recovered?.close();await f.close();}
});

test('a streamed reply is saved at step boundaries, not once per token, and the open chat still shows it live',async()=>{
 const f=await fixture();try{
  const s=await f.chats.create({name:'Scout'});
  let writes=0;const chats=f.chats as any,save=chats.saveTurn.bind(chats);chats.saveTurn=(...a:any[])=>{writes++;return save(...a);};
  await f.chats.send(s.id,{requestID:'long',text:'stream-500'});
  // While the reply streams, detail() serves the running turn from memory.
  let live='';
  for(let n=0;n<300&&live.length<2500;n++){const d=await f.chats.detail(s.id);live=d.messages.filter(m=>m.role==='assistant').at(-1)?.text??'';if(live.length<2500)await Bun.sleep(5);}
  expect(live).toBe('word '.repeat(500));
  expect((await f.chats.detail(s.id)).session.state).toBe('working');
  await f.chats.settled(s.id);
  expect((await f.chats.detail(s.id)).messages.at(-1)!.text).toBe('word '.repeat(500));
  // Before: two turn-file writes per token (over 1,000 here). Now: start, boundaries, end.
  expect(writes).toBeLessThan(12);
 }finally{await f.close();}
});

const providerFile=(f:{root:string},id:string,name:string)=>readFile(join(f.root,'store',id,'provider',name),'utf8').catch(()=>'');
const lines=(text:string)=>text.trim()?text.trim().split('\n').length:0;
async function until(check:()=>Promise<boolean>,ms=3000){const end=Date.now()+ms;while(!(await check())){if(Date.now()>end)throw Error('condition not reached');await Bun.sleep(10);}}

test('a long chat is compacted when its worker goes idle, then the worker stops; compaction never shows in the chat',async()=>{
 const f=await fixture(150);try{
  const s=await f.chats.create({name:'Scout'});await send(f.chats,s.id,'big-context');
  await until(async()=>lines(await providerFile(f,s.id,'compactions.txt'))===1);
  await until(async()=>!(await providerFile(f,s.id,'worker.json')));
  const d=await f.chats.detail(s.id);
  expect(d.messages.map(m=>m.text).join('\n')).not.toContain('COMPACT_SUMMARY');
  expect(d.messages.at(-1)!.text).toBe('Context reply');expect(d.session.state).toBe('idle');
  // The next message resumes in a new worker as before.
  expect((await send(f.chats,s.id,'small-context')).messages.at(-1)!.text).toBe('Context reply');
  expect(lines(await providerFile(f,s.id,'launches.jsonl'))).toBe(2);
 }finally{await f.close();}
});
test('a short chat is not compacted when its worker goes idle',async()=>{
 const f=await fixture(150);try{
  const s=await f.chats.create({name:'Scout'});await send(f.chats,s.id,'small-context');
  await until(async()=>!(await providerFile(f,s.id,'worker.json')));await Bun.sleep(100);
  expect(lines(await providerFile(f,s.id,'compactions.txt'))).toBe(0);
 }finally{await f.close();}
});
test('a message sent during idle compaction waits for it and reuses the compacted worker',async()=>{
 const f=await fixture(150);try{
  const s=await f.chats.create({name:'Scout'});await send(f.chats,s.id,'big-context');
  await writeFile(join(f.root,'store',s.id,'provider','slow-compact'),'');
  await until(async()=>lines(await providerFile(f,s.id,'compactions.txt'))===1);
  const d=await send(f.chats,s.id,'small-context','during-compaction');
  expect(d.messages.at(-1)!.text).toBe('Context reply');
  expect(d.messages.map(m=>m.text).join('\n')).not.toContain('COMPACT_SUMMARY');
  expect(lines(await providerFile(f,s.id,'launches.jsonl'))).toBe(1);
 }finally{await f.close();}
});
