import {mkdtemp} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {ChatSessions} from '../../../src/chat-sessions';
import {chatRoutes} from '../../../src/chat-api';
const sample=Array.from({length:20},(_,i)=>'### Section '+(i+1)+'\n[Review document](/fixture/header.md) and [Preview portal](http://127.0.0.1:18990/web). A paragraph for reviewing the shared header and floating input. **Bold text**, `inline code`, and a [reference link](https://example.com).').join('\n\n');
const root=await mkdtemp(join(tmpdir(),'lfg-chat-availability-'));
for(const [name,port] of [['Pro',18990],['Air',18991]] as const){
 let mode='online',hide=false,runDelayMs=2000,delayMs=15000,failSend=false,loseCreate=false,loseSend=false;
 const calls:any[]=[];
 const chats=new ChatSessions(join(root,name),{nativeConversations:true,run:async input=>{
  await input.native!.onReady();await Bun.sleep(runDelayMs);return sample;
 }});
 const record=await chats.create({name:'Selector review',model:'saved-custom',instructions:'Be concise',memory:'My favorite color is indigo.'});
 await chats.send(record.id,{requestID:'heading-seed',text:'Selector review'});await chats.settled(record.id);
 const route=chatRoutes(chats);
 Bun.serve({hostname:'127.0.0.1',port,idleTimeout:255,async fetch(req){
  const p=new URL(req.url).pathname;
  if(p==='/__fixture'){
   if(req.method==='POST'){const b=await req.json() as any;mode=b.mode??mode;hide=b.hide??hide;runDelayMs=b.runDelayMs??runDelayMs;delayMs=b.delayMs??delayMs;failSend=b.failSend??failSend;loseCreate=b.loseCreate??loseCreate;loseSend=b.loseSend??loseSend;}
   return Response.json({root,name,port,mode,hide,chatID:record.id,failSend,loseCreate,loseSend,calls,sessions:await chats.list()});
  }
  calls.push({path:p,method:req.method,at:Date.now(),body: p.startsWith('/api/sessions/') && (req.method==='PATCH' || req.method==='POST') ? await req.clone().json().catch(()=>null) : undefined});
  if(mode==='offline')return Response.json({error:'Fixture host offline'}, {status:503});
  if(mode==='slow'&&p==='/api/sessions/chats')await Bun.sleep(delayMs);
  if(p==='/api/sessions/chats'&&req.method==='GET'&&hide)return Response.json({sessions:[]});
  if(failSend&&p.endsWith('/send'))return Response.json({error:'Fixture rejected this message. Retry when ready.'},{status:400});
  if(p==='/api/file')return new Response('# Header review\n\nThe same shared heading stays visible with the document pane.',{headers:{'Content-Type':'text/plain'}});
  if(p==='/web')return new Response('<h1>Header review link</h1>',{headers:{'Content-Type':'text/html'}});
  const r=await route(req);
  if(r){
   if(loseCreate&&p==='/api/sessions/chats'&&req.method==='POST'){loseCreate=false;return Response.json({error:'Fixture lost create response'},{status:503});}
   if(loseSend&&p.endsWith('/send')){loseSend=false;return Response.json({error:'Fixture lost send response'},{status:503});}
   return r;
  }
  if(p==='/api/models')return Response.json({agents:{claude:{defaultModel:'sonnet',models:['sonnet','opus','claude-fixture-special']}}});
  const normalID='11111111-2222-4333-8444-555555555555';
  const normal={agent:'claude',control:'direct',source:'lfg',pid:0,cwd:null,project:null,title:'Selector review',sessionId:normalID,startedAt:Date.now()-60000,lastActivityAt:Date.now(),lastUserAt:Date.now()-5000,busy:false,managed:true,status:'ok',model:'sonnet',closed:false,tmuxName:'chrome-reference',tmuxTarget:null,transcriptPath:null};
  const referenceMessages=[{id:'reference-user',role:'user',kind:'text',text:'Selector review',ts:Date.now()-5000},{id:'reference-assistant',role:'assistant',kind:'text',text:Array.from({length:20},(_,i)=>'### Section '+(i+1)+'\n[Review document](/fixture/header.md) and [Preview portal](http://127.0.0.1:18990/web). A paragraph for reviewing the shared header and floating input. **Bold text**, `inline code`, and a [reference link](https://example.com).').join('\n\n'),ts:Date.now()-1000}];
  const owned={...normal,sessionId:'owned-worker-uuid',title:'Chat owned worker',parentSessionId:record.id,busy:true};
  const provider={...normal,sessionId:'provider-worker-uuid',title:'Chat provider worker',cwd:'/tmp/chat-sessions/'+record.id+'/provider'};
  if(p==='/api/sessions/search')return Response.json({sessions:[
   {sessionId:'chat-search-owned',title:'Search chat owned',agent:'claude',cwd:'/tmp/chats'},
   {sessionId:'22222222-3333-4444-8555-666666666666',title:'Search ordinary coding',agent:'claude',cwd:'/tmp/ordinary'}
  ],hasMore:false});
  if(p==='/api/sessions')return Response.json({sessions:[...(name==='Pro'?[normal,owned,provider]:[]),...await chats.sessions()],needsInputSessionIds:[]});
  if(p===`/api/sessions/${normalID}/messages`)return Response.json({session:normal,messages:referenceMessages,hasMore:false});
  if(p===`/api/sessions/${normalID}`)return Response.json({session:normal});
  if(p==='/api/info')return Response.json({hostId:'session-ui-'+name.toLowerCase(),hostName:name});
  if(p==='/api/ping')return Response.json({ok:true});
  if(p==='/api/events')return new Response(new ReadableStream({start(c){c.enqueue(new TextEncoder().encode('event: heartbeat\ndata: {"seq":0}\n\n'));}}),{headers:{'Content-Type':'text/event-stream'}});
  return Response.json({ok:true,sessions:[],tasks:[],queue:[],directories:[],requests:[],needsInputSessionIds:[]});
 }});
 console.log(JSON.stringify({name,port,chatID:record.id,root}));
}
