import {mkdtemp} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {ChatSessions} from '../../../src/chat-sessions';
import {chatRoutes} from '../../../src/chat-api';
const root=await mkdtemp(join(tmpdir(),'lfg-chat-availability-'));
for(const [name,port] of [['Pro',18994],['Air',18995]] as const){
 let mode=name==='Air'?'offline':'online',hide=true,delayMs=15000,failSend=false,loseCreate=false,loseSend=false;
 const calls:any[]=[];
 const chats=new ChatSessions(join(root,name),{nativeConversations:true,run:async input=>{
  await input.native!.onReady();await Bun.sleep(200);return 'Reply from '+name+'. Your conversation is available.';
 }});
 const record=await chats.create({name:name==='Pro'?'Scout':'Atlas',instructions:'Be concise',memory:'My favorite color is indigo.'});
 const route=chatRoutes(chats);
 Bun.serve({hostname:'127.0.0.1',port,idleTimeout:255,async fetch(req){
  const p=new URL(req.url).pathname;
  if(p==='/__fixture'){
   if(req.method==='POST'){const b=await req.json() as any;mode=b.mode??mode;hide=b.hide??hide;delayMs=b.delayMs??delayMs;failSend=b.failSend??failSend;loseCreate=b.loseCreate??loseCreate;loseSend=b.loseSend??loseSend;}
   return Response.json({root,name,port,mode,hide,chatID:record.id,failSend,loseCreate,loseSend,calls,sessions:await chats.list()});
  }
  calls.push({path:p,method:req.method,at:Date.now()});
  if(mode==='offline')return Response.json({error:'Fixture host offline'}, {status:503});
  if(mode==='slow'&&p==='/api/sessions/chats')await Bun.sleep(delayMs);
  if(p==='/api/sessions/chats'&&req.method==='GET'&&hide)return Response.json({sessions:[]});
  if(failSend&&p.endsWith('/send'))return Response.json({error:'Fixture rejected this message. Retry when ready.'},{status:400});
  const r=await route(req);
  if(r){
   if(loseCreate&&p==='/api/sessions/chats'&&req.method==='POST'){loseCreate=false;return Response.json({error:'Fixture lost create response'},{status:503});}
   if(loseSend&&p.endsWith('/send')){loseSend=false;return Response.json({error:'Fixture lost send response'},{status:503});}
   return r;
  }
  if(p==='/api/models')return Response.json({agents:{claude:{defaultModel:'sonnet',models:['sonnet','opus']}}});
  if(p==='/api/sessions')return Response.json({sessions:await chats.sessions()});
  if(p==='/api/info')return Response.json({hostId:'session-ui-'+name.toLowerCase(),hostName:name});
  if(p==='/api/ping')return Response.json({ok:true});
  if(p==='/api/events')return new Response(new ReadableStream({start(c){c.enqueue(new TextEncoder().encode('event: heartbeat\ndata: {"seq":0}\n\n'));}}),{headers:{'Content-Type':'text/event-stream'}});
  return Response.json({ok:true,sessions:[],tasks:[],queue:[],directories:[],requests:[],needsInputSessionIds:[]});
 }});
 console.log(JSON.stringify({name,port,chatID:record.id,root}));
}
