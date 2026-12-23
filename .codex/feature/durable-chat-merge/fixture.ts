import {mkdtemp} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {ChatSessions} from '../../../src/chat-sessions';
import {TaskStore} from '../../../src/scheduled-tasks';
import {taskRuntime,scheduledTaskRoutes,type TaskApiCall} from '../../../src/scheduled-task-api';
import {ChatJobs} from '../../../src/chat-jobs';
import {chatRoutes} from '../../../src/chat-api';
import {chatJobRoutes} from '../../../src/chat-job-api';
const root=await mkdtemp(join(tmpdir(),'lfg-unified-ui-')),port=Number(process.argv[2]??18989);
let now=Date.now(),match=false,pushFail=false;const pushes:any[]=[],launches:any[]=[],terminal=new Map<string,any>();
const chats=new ChatSessions(join(root,'chats'),{nativeConversations:true,run:async i=>{await i.native!.onReady();const p=JSON.parse(i.prompt);await Bun.sleep(300);return p.scheduledJob?`Review status: ${match?'Approved.':'Still waiting for review.'}\n<lfg_job_result>${JSON.stringify({run_id:p.scheduledJob.runID,notify:match,message:match?'Apple approved your submission.':'',stop:match})}</lfg_job_result>`:'This chat shares scheduled Tasks with the Tasks tab.';}});
const chat=await chats.create({name:'Scout',instructions:'Be concise',memory:'This chat watches submissions.'}),store=new TaskStore(join(root,'scheduled-tasks.json'));
const sessions=async()=>[...await chats.sessions(),...Array.from(terminal.values()).map(x=>x.session)];
const call:TaskApiCall=async(path,body):Promise<any>=>{
 if(path==='/api/sessions/new'){const b=body as any,id='coding-'+crypto.randomUUID(),runID=b.prompt.match(/Run ID: ([^\n]+)/)?.[1];launches.push(b);terminal.set(id,{session:{sessionId:id,title:'Existing coding task',agent:'claude',cwd:root,busy:false,status:'ok',lastActivityAt:now},messages:[{id:'result',role:'assistant',kind:'text',text:`Coding task completed.\n<lfg_task_result>${JSON.stringify({run_id:runID,status:'completed',summary:'Fixture coding work verified.'})}</lfg_task_result>`}]});return {sessionId:id};}
 if(path==='/api/sessions')return {sessions:await sessions()};
 const m=path.match(/^\/api\/sessions\/([^/]+)\/messages/);if(m&&terminal.has(m[1]!))return {messages:terminal.get(m[1]!).messages};
 throw Error('Fixture endpoint unavailable: '+path);
};
const scheduler=taskRuntime(store,call,()=>now);
const jobs=new ChatJobs(store,chats,{scheduler,now:()=>now,push:{devices:async()=>[{token:'fixture-device',env:'sandbox'}],hostId:()=> 'unified-fixture',send:async(_d,p)=>{pushes.push(p);return pushFail?{ok:false,status:503}:{ok:true,status:200};}}});
await jobs.ready;
await store.save({name:'Existing coding task',prompt:'Review the repository',cwd:root,agent:'claude',schedule:{kind:'interval',timezone:'Asia/Hong_Kong',everyMinutes:60}},now);
const taskRoute=scheduledTaskRoutes(store,scheduler,call,{root,port,defaultCwd:root}),jobRoute=chatJobRoutes(jobs,taskRoute),chatRoute=chatRoutes(chats);
Bun.serve({port,hostname:'127.0.0.1',idleTimeout:255,async fetch(req){const u=new URL(req.url),p=u.pathname,json=(v:any)=>Response.json(v);
 if(p==='/__fixture'){if(req.method==='POST'){const b=await req.json() as any;if(b.resetClock)now=Date.now();now+=b.advanceMs??0;if(b.match!==undefined)match=b.match;if(b.pushFail!==undefined)pushFail=b.pushFail;for(let i=0;i<3;i++){await scheduler.tick();await chats.settled(chat.id);}}return json({root,chatId:chat.id,now,match,pushes,launches,...await store.read()});}
 const jr=await jobRoute(req);if(jr)return jr;const tr=await taskRoute(req);if(tr)return tr;const cr=await chatRoute(req);if(cr)return cr;
 if(p==='/api/sessions')return json({sessions:await sessions()});
 if(p==='/api/events'){let timer:any;return new Response(new ReadableStream({start(c){const beat=()=>c.enqueue(new TextEncoder().encode('event: heartbeat\ndata: {"seq":0}\n\n'));beat();timer=setInterval(beat,5000);},cancel(){clearInterval(timer)}}),{headers:{'Content-Type':'text/event-stream'}});}
 if(p==='/api/events/head')return json({ok:true,seq:0,ts:now});
 if(p==='/api/info'||p==='/api/host')return json({hostId:'unified-fixture',hostName:'Unified Review',hostname:'Unified Review',platform:'darwin',version:'review'});
 if(p==='/api/models')return json({agents:{claude:{defaultModel:'sonnet',models:['sonnet','opus']}}});
 if(p==='/api/session-states')return json({needsInputSessionIds:[]});
 return json({ok:true,sessions:[],tasks:[],queue:[],directories:[],requests:[]});
}});
console.log(JSON.stringify({port,root,chatId:chat.id}));
