import json,subprocess,sys
from pathlib import Path
root=Path(__file__).resolve().parents[3]
flow=root/'.codex/feature/native-durable-chat-ui-canvas/capture/toolbin/flowdeck'
device,port,previous,label=sys.argv[1:]
prior=[json.loads(s) for s in (root/previous).read_text().splitlines() if s.startswith('{')]
app=next(d['data']['id'] for d in reversed(prior) if d.get('type')=='app_registered')
subprocess.run([str(flow),'stop',app,'--json'],check=True)
args=[str(flow),'run','-p','.', '-w','ios/LFG.xcodeproj','-s','LFG','-d','/Users/eugenechan/Library/Developer/FlowDeck/DerivedData/cua-message-f025ebe07790','-S',device,'--no-build','--headless','--launch-env',f'LFG_SESSION_UI_FIXTURE=1 LFG_CHAT_UI_FIXTURE_URL=http://127.0.0.1:{port} LFG_SKIP_PUSH=1','--json']
with (root/'.codex/design/durable-chat-match/evidence'/f'{label}.jsonl').open('w') as output:
    subprocess.run(args,cwd=root,stdout=output,check=True)
