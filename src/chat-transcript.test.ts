import {test,expect} from 'bun:test';
import {ChatTranscript,publicJobTranscript} from './chat-transcript';

test('native transcript replaces streamed blocks, retains intermediate prose and pairs tools using Session messages',()=>{
 const t=new ChatTranscript('request',()=>1000);
 t.accept({type:'stream_event',event:{type:'message_start',message:{id:'m1'}}});
 t.accept({type:'stream_event',event:{type:'content_block_start',index:0,content_block:{type:'text',text:''}}});
 t.accept({type:'stream_event',event:{type:'content_block_delta',index:0,delta:{type:'text_delta',text:'Checking'}}});
 const id=t.messages[0]!.id;
 t.accept({type:'assistant',uuid:'different-stream-uuid',message:{id:'m1',content:[{type:'text',text:'Checking files.'},{type:'tool_use',id:'read',name:'Read',input:{file_path:'/tmp/a.ts'}}]}});
 expect(t.messages[0]!.id).toBe(id);expect(t.messages[0]!.text).toBe('Checking files.');
 t.accept({type:'user',message:{content:[{type:'tool_result',tool_use_id:'read',content:'file contents'}]}});
 t.accept({type:'assistant',message:{id:'m2',content:[{type:'text',text:'Found the cause.'}]}});
 t.accept({type:'result',subtype:'success',result:'Found the cause.'});
 expect(t.messages.map(m=>m.kind)).toEqual(['text','tool_use','tool_result','text']);
 expect(t.messages[1]!.tool).toEqual({name:'Read',target:'/tmp/a.ts'});
 expect(t.messages[2]!.toolUseId).toBe('read');expect(t.messages[2]!.text).toBe('file contents');
});

test('child activity is separate from parent prose and supports completion, failure and stop',()=>{
 const t=new ChatTranscript('request',()=>1000);
 t.accept({type:'assistant',message:{content:[{type:'tool_use',id:'agent-1',name:'Agent',input:{description:'Find callers',subagent_type:'explorer',prompt:'PRIVATE DELEGATION'}}]}});
 expect(t.agents[0]!.status).toBe('running');expect(t.messages[0]!.text).not.toContain('PRIVATE DELEGATION');
 t.accept({type:'stream_event',parent_tool_use_id:'agent-1',event:{type:'content_block_delta',index:0,delta:{type:'text_delta',text:'Child progress'}}});
 t.accept({type:'result',parent_tool_use_id:'agent-1',subtype:'success',result:'Found three callers'});
 expect(t.agents[0]!.status).toBe('completed');expect(t.childMessages('agent-1').at(-1)!.text).toBe('Found three callers');
 expect(t.messages.some(m=>m.text.includes('Child progress'))).toBe(false);
 t.accept({type:'assistant',message:{content:[{type:'tool_use',id:'agent-2',name:'Agent',input:{description:'Check tests'}}]}});
 t.accept({type:'system',subtype:'task_notification',tool_use_id:'agent-2',status:'failed',summary:'Tests failed'});
 expect(t.agents[1]!.status).toBe('failed');
 t.accept({type:'assistant',message:{content:[{type:'tool_use',id:'agent-3',name:'Agent',input:{description:'Read docs'}}]}});
 t.stop();expect(t.agents[2]!.status).toBe('stopped');expect(t.agents[0]!.status).toBe('completed');
});

test('private input envelopes and duplicate provider snapshots never become transcript rows',()=>{
 const t=new ChatTranscript('request',()=>1000);
 t.accept({type:'user',message:{content:JSON.stringify({privateMemory:'PRIVATE MEMORY',currentMessage:'Hello'})}});
 const event={type:'assistant',uuid:'same',message:{id:'api-id',content:[{type:'text',text:'Hello'}]}};
 t.accept(event);t.accept(event);t.accept({type:'result',subtype:'success',result:'Hello'});
 expect(t.messages.map(m=>m.text)).toEqual(['Hello']);
});

test('task lifecycle accepts omitted tool ids, ignores stale runs and excludes shell tasks',()=>{
 const t=new ChatTranscript('request',()=>1000);
 t.accept({type:'system',subtype:'task_started',task_id:'child-task',task_type:'local_agent',run_id:'002',description:'Check callers'});
 t.accept({type:'system',subtype:'task_notification',task_id:'child-task',tool_use_id:'late-tool',run_id:'001',status:'completed',summary:'Stale'});
 expect(t.agents[0]!.status).toBe('running');
 t.accept({type:'system',subtype:'task_notification',task_id:'child-task',tool_use_id:'late-tool',run_id:'002',status:'completed',summary:'Found callers'});
 expect(t.agents).toHaveLength(1);expect(t.agents[0]!.status).toBe('completed');expect(t.agents[0]!.id).toBe('child-task');
 t.accept({type:'system',subtype:'task_started',task_id:'shell',tool_use_id:'bash',task_type:'local_bash',description:'Server'});
 t.accept({type:'system',subtype:'task_notification',task_id:'shell',tool_use_id:'bash',status:'completed',summary:'Done'});
 t.accept({type:'system',subtype:'task_started',task_id:'ambient',task_type:'local_agent',ambient:true});
 expect(t.agents).toHaveLength(1);
});

test('scheduled activity retains prose and tools while hiding partial and complete decision blocks',()=>{
 const rows:any[]=[{id:'call',role:'assistant',kind:'tool_use',text:'Read: /tmp/status',ts:1},
  {id:'report',role:'assistant',kind:'text',text:'Still waiting.\n\n<lfg_job_res',ts:2}];
 expect(publicJobTranscript(rows).map(m=>m.text)).toEqual(['Read: /tmp/status','Still waiting.']);
 rows[1].text='Approved.\n\n<lfg_job_result>{"notify":true,"stop":true}</lfg_job_result>';
 expect(publicJobTranscript(rows).map(m=>m.text)).toEqual(['Read: /tmp/status','Approved.']);
});

test('stream deltas are cheap: rendering waits for a read, and the result is complete',()=>{
 const t=new ChatTranscript('turn');
 t.accept({type:'stream_event',event:{type:'message_start',message:{id:'m1'}}});
 t.accept({type:'stream_event',event:{type:'content_block_start',index:0,content_block:{type:'text',text:''}}});
 const piece='0123456789abcdefghij';
 const started=performance.now();
 for(let n=0;n<30000;n++)t.accept({type:'stream_event',event:{type:'content_block_delta',index:0,delta:{type:'text_delta',text:piece}}});
 t.accept({type:'stream_event',event:{type:'content_block_start',index:1,content_block:{type:'tool_use',id:'write-1',name:'Write',input:{}}}});
 const input=JSON.stringify({file_path:'/tmp/a.txt',content:'x'.repeat(20000)});
 for(let i=0;i<input.length;i+=20)t.accept({type:'stream_event',event:{type:'content_block_delta',index:1,delta:{type:'input_json_delta',partial_json:input.slice(i,i+20)}}});
 // Before: every delta re-rendered the whole message and re-parsed the partial JSON
 // (quadratic: 8,000 deltas took 99 ms, 30,000 take over a second). Now ~1 ms.
 expect(performance.now()-started).toBeLessThan(150);
 const rows=t.messages;
 expect(rows.find(m=>m.kind==='text')!.text).toBe(piece.repeat(30000));
 expect(rows.find(m=>m.kind==='tool_use')!.toolUseId).toBe('write-1');
 // A new message renders the pending one first, so no delta is lost.
 t.accept({type:'stream_event',event:{type:'content_block_delta',index:0,delta:{type:'text_delta',text:'TAIL'}}});
 t.accept({type:'stream_event',event:{type:'message_start',message:{id:'m2'}}});
 expect(t.messages.find(m=>m.kind==='text')!.text.endsWith('TAIL')).toBe(true);
});
