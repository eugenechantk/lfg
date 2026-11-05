// Probe Claude Code headless stream-json: mid-turn user messages and soft interrupt.
// usage: bun probe.ts <scenario>   scenario = absorb | interrupt
import {randomUUID} from 'node:crypto';
import {mkdirSync} from 'node:fs';
const scenario = process.argv[2] ?? 'absorb';
const dir = `${import.meta.dir}/work-${scenario}`; mkdirSync(dir, {recursive: true});
const sid = randomUUID();
const env: Record<string, string | undefined> = {...process.env, DO_NOT_TRACK: '1', CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: '1'};
delete env.CLAUDECODE;
const proc = Bun.spawn(['claude', '-p', '--dangerously-skip-permissions', '--input-format', 'stream-json', '--output-format', 'stream-json',
  '--verbose', '--setting-sources', '', '--model', 'haiku', '--session-id', sid],
  {cwd: dir, env, stdin: 'pipe', stdout: 'pipe', stderr: 'pipe'});
const t0 = Date.now();
const ts = () => ((Date.now() - t0) / 1000).toFixed(1).padStart(5);
const log = (...a: any[]) => console.log(ts(), ...a);
const send = (obj: any) => { (proc.stdin as any).write(JSON.stringify(obj) + '\n'); (proc.stdin as any).flush?.(); };
const user = (text: string) => { log('>> USER', JSON.stringify(text)); send({type: 'user', message: {role: 'user', content: text}, session_id: sid, parent_tool_use_id: null, uuid: randomUUID()}); };
const interrupt = () => { log('>> CONTROL interrupt'); send({type: 'control_request', request_id: randomUUID(), request: {subtype: 'interrupt'}}); };

let results = 0; const waiters: Array<(e: any) => void> = [];
const on = (pred: (e: any) => boolean) => new Promise<any>(r => waiters.push(e => pred(e) && r(e)));
function describe(e: any): string {
  if (e.type === 'assistant') return 'assistant ' + (e.message?.content ?? []).map((b: any) => b.type === 'text' ? `text:${JSON.stringify(b.text.slice(0, 160))}` : b.type === 'tool_use' ? `tool_use:${b.name}:${JSON.stringify(b.input).slice(0, 120)}` : b.type).join(' | ');
  if (e.type === 'user') { const c = e.message?.content; return 'user ' + (typeof c === 'string' ? `text:${JSON.stringify(c.slice(0, 120))}` : (c ?? []).map((b: any) => b.type === 'tool_result' ? `tool_result:${JSON.stringify(typeof b.content === 'string' ? b.content : b.content).slice(0, 120)}` : b.type === 'text' ? `text:${JSON.stringify(b.text.slice(0, 160))}` : b.type).join(' | ')) + (e.isReplay ? ' (replay)' : ''); }
  if (e.type === 'result') return `RESULT #${++results} ${e.subtype} is_error=${e.is_error} ${JSON.stringify(String(e.result ?? '').slice(0, 200))}`;
  if (e.type === 'system') return `system ${e.subtype} ${e.subtype === 'init' ? '' : JSON.stringify(e).slice(0, 220)}`;
  return `${e.type} ${JSON.stringify(e).slice(0, 220)}`;
}
(async () => { for await (const c of proc.stderr as any) process.stderr.write(c); })();
(async () => {
  let buf = ''; const dec = new TextDecoder();
  for await (const chunk of proc.stdout as any) {
    buf += dec.decode(chunk, {stream: true}); let i;
    while ((i = buf.indexOf('\n')) >= 0) { const line = buf.slice(0, i); buf = buf.slice(i + 1); if (!line.trim()) continue;
      const e = JSON.parse(line); if (e.type !== 'stream_event') log('<<', describe(e)); for (const w of waiters) w(e); }
  }
  log('stdout closed; exit', await proc.exited);
})();

const toolUse = (name?: string) => on(e => e.type === 'assistant' && (e.message?.content ?? []).some((b: any) => b.type === 'tool_use' && (!name || b.name === name)));
const result = () => on(e => e.type === 'result');

if (scenario === 'absorb') {
  user('Run this exact bash command in the foreground (not in the background): `sleep 12 && echo FIRST-DONE`. Then tell me its output.');
  await toolUse('Bash'); await Bun.sleep(3000);
  user('Also, while you are at it: what is 17 times 3? Include that in your answer.');
  await on(e => e.type === 'result' && results >= 1); await Bun.sleep(8000);
  user('Final check: list every question I asked you in this conversation, numbered.');
  await on(e => e.type === 'result' && results >= 2 || results >= 3); await Bun.sleep(1500);
} else if (scenario === 'agent') {
  user('Do two things. 1) Use the Agent tool with run_in_background set to true. Tell the subagent: run the bash command `sleep 30 && echo AGENT-DONE` and report its output. 2) After launching it, run this bash command in the FOREGROUND yourself: `sleep 40 && echo FG-DONE`.');
  await on(e => e.type === 'assistant' && JSON.stringify(e).includes('sleep 40')); await Bun.sleep(4000);
  interrupt();
  await on(e => e.type === 'result' || e.type === 'control_response'); await Bun.sleep(2000);
  user('Quick question while that runs: what is the capital of Japan? Then tell me what is still running.');
  await on(e => e.type === 'result' && results >= 2); await Bun.sleep(1000);
  await on(e => e.type === 'result' && results >= 3); await Bun.sleep(1500);
} else if (scenario === 'interrupt') {
  user('Do two things. 1) Start this bash command IN THE BACKGROUND (run_in_background true): `sleep 25 && echo BG-DONE > bg.txt`. 2) Then run this in the FOREGROUND: `sleep 40 && echo FG-DONE`. Report both when finished.');
  await toolUse('Bash'); await on(e => e.type === 'assistant' && JSON.stringify(e).includes('sleep 40')); await Bun.sleep(4000);
  interrupt();
  await on(e => e.type === 'result' || e.type === 'control_response'); await Bun.sleep(3000);
  log('-- process alive after interrupt?', proc.exitCode === null);
  user('Sorry for interrupting. What were you doing when I interrupted, and is anything you started still running? Do not start new commands.');
  await on(e => e.type === 'result' && results >= 2); await Bun.sleep(22000);
  user('Check now: does bg.txt exist and what does it contain? Also did any background task finish?');
  await on(e => e.type === 'result' && results >= 3); await Bun.sleep(1500);
}
log('-- done; transcript session', sid);
(proc.stdin as any).end(); proc.kill(); await proc.exited; process.exit(0);
