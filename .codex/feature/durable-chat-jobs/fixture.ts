import {mkdtemp,mkdir,writeFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {ChatSessions} from '../../../src/chat-sessions';
import {ChatJobs} from '../../../src/chat-jobs';
import {chatRoutes} from '../../../src/chat-api';
import {chatJobRoutes} from '../../../src/chat-job-api';
const root=await mkdtemp(join(tmpdir(),'lfg-jobs-ui-')),port=Number(process.argv[2]??18985);
let now=Date.now(),match=false,pushFail=false;const pushes:any[]=[];
const chats=new ChatSessions(join(root,'chats'),{nativeConversations:true,run:async i=>{await i.native!.onReady();const p=JSON.parse(i.prompt);await Bun.sleep(300);return p.scheduledJob?`Review status: ${match?'Approved.':'Still waiting for review.'}\n<lfg_job_result>${JSON.stringify({run_id:p.scheduledJob.runID,notify:match,message:match?'Apple approved your submission.':'',stop:match})}</lfg_job_result>`:'I can save reminders and instruction jobs for this chat.';}});
const chat=await chats.create({name:'Scout',instructions:'Be concise',memory:'This chat watches app submissions.'});
const jobs=new ChatJobs(join(root,'jobs.json'),chats,{now:()=>now,push:{devices:async()=>[{token:'fixture-device',env:'sandbox'}],hostId:()=> 'jobs-fixture',send:async(_d,p)=>{pushes.push(p);return pushFail?{ok:false,status:503}:{ok:true,status:200};}}});
const route=chatRoutes(chats),jobRoute=chatJobRoutes(jobs);
const server=Bun.serve({port,hostname:'127.0.0.1',idleTimeout:255,async fetch(req){const u=new URL(req.url),p=u.pathname,json=(v:any)=>Response.json(v);
 if(p==='/__fixture'){if(req.method==='POST'){const b=await req.json() as any;if(b.resetClock)now=Date.now();now+=b.advanceMs??0;if(b.match!==undefined)match=b.match;if(b.pushFail!==undefined)pushFail=b.pushFail;await jobs.tick();await chats.settled(chat.id);await jobs.tick();}return json({root,chatId:chat.id,now,match,pushes,jobs:await jobs.list(chat.id)});}
 const jr=await jobRoute(req);if(jr)return jr;const cr=await route(req);if(cr)return cr;
 if(p==='/api/sessions')return json({sessions:await chats.sessions()});
 if(p==='/api/events'){let timer:any;return new Response(new ReadableStream({start(c){const beat=()=>c.enqueue(new TextEncoder().encode('event: heartbeat\ndata: {"seq":0}\n\n'));beat();timer=setInterval(beat,5000);},cancel(){clearInterval(timer)}}),{headers:{'Content-Type':'text/event-stream'}});}
 if(p==='/api/events/head')return json({ok:true,seq:0,ts:now});
 if(p==='/api/info'||p==='/api/host')return json({hostId:'jobs-fixture',hostName:'Jobs Review',hostname:'Jobs Review',platform:'darwin',version:'review'});
 if(p==='/api/models')return json({agents:{claude:{defaultModel:'sonnet',models:['sonnet','opus']}}});
 if(p==='/api/session-states')return json({needsInputSessionIds:[]});
 return json({ok:true,sessions:[],tasks:[],queue:[],directories:[],requests:[]});
}});
console.log(JSON.stringify({port,root,chatId:chat.id}));
