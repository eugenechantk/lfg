from pathlib import Path
from html import escape
import shutil
import subprocess
import sys
import re
import json

HERE = Path(__file__).resolve().parent
AUDITS = [Path(p).resolve() for p in sys.argv[1:]] or [HERE.parents[1] / 'evidence/20261026-162130-ios-visual-audit']
OUT = HERE / 'review'
OUT.mkdir(exist_ok=True)
shutil.copy2(HERE.parents[1] / 'brainstorm/durable-chat-reminders/architecture.html', OUT / 'architecture.html')
device_name = lambda name: {'phone': 'iPhone', 'ipad': 'iPad'}.get(name, name)
cards = []
for index, audit in enumerate(AUDITS):
    for device in ('phone', 'ipad'):
        captures = sorted((audit / device).glob('*.jpg')) + sorted((audit / device).glob('*.png'))
        for capture in captures:
            if '15-simulated-push-banner' in capture.name:
                continue  # Injection succeeded, but this capture did not prove a banner.
            number = re.match(r'\d+', capture.name)
            if index == 0 and device == 'phone' and number and int(number.group()) >= 23:
                continue  # Initial permission/routing diagnostics are not successful flow proof.
            name = f'{index}-{device}-{capture.name}'
            shutil.copy2(capture, OUT / name)
            label = capture.stem.replace('-', ' ').title()
            prefix = 'Final recheck · ' if index else ''
            cards.append(f'<figure class="{device}"><a href="{escape(name)}"><img loading="lazy" src="{escape(name)}" alt="{escape(device + ': ' + label)}"></a><figcaption>{prefix}{device_name(device)} · {escape(label)}</figcaption></figure>')
videos = []
for index, audit in enumerate(AUDITS):
    for capture in sorted(audit.glob('*/*.mov')) + sorted(audit.glob('*/*.mp4')):
        if index == 0 and capture.stem == 'phone-push-route':
            continue
        name = f'{index}-{capture.parent.name}-{capture.stem}.mp4'
        destination = OUT / name
        rotation = []
        if capture.parent.name == 'ipad':
            probe = json.loads(subprocess.check_output(['ffprobe', '-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height', '-of', 'json', str(capture)]))['streams'][0]
            if probe['width'] < probe['height']:
                # FlowDeck writes this landscape capture in a portrait stream.
                # Set display rotation on the review copy; preserve every frame.
                rotation = ['-display_rotation:v:0', '90']
        subprocess.run(['ffmpeg', '-hide_banner', '-loglevel', 'error', '-y', *rotation, '-i', str(capture), '-c', 'copy', '-movflags', '+faststart', str(destination)], check=True)
        label = 'Final verification' if index else {'phone-flow': 'Reminder and instruction jobs', 'phone-push-and-fix': 'Queued pause and delivery errors', 'ipad-flow-final': 'Job controls in landscape'}.get(capture.stem, 'Recorded flow')
        classes = 'recording ipad' if capture.parent.name == 'ipad' else 'recording'
        asset = f'{name}?v={destination.stat().st_mtime_ns}'
        videos.append(f'<figure class="{classes}"><video controls playsinline preload="metadata" src="{escape(asset)}"></video><figcaption>{escape(device_name(capture.parent.name) + ': ' + label)}</figcaption></figure>')

html = '''<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="robots" content="noindex,nofollow"><title>Durable chat jobs — native review</title>
<style>
:root{color-scheme:dark;font:16px/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;background:#111316;color:#edf0f4}*{box-sizing:border-box}body{margin:auto;max-width:1500px;padding:28px}header{max-width:840px;margin-bottom:30px}h1{font-size:clamp(28px,4vw,42px);line-height:1.15;letter-spacing:-.03em}h2{margin-top:36px;font-size:24px}p{color:#bcc3ce}a{color:#9ac5ff}.badge{display:inline-block;border:1px solid #445266;border-radius:99px;padding:4px 12px;font-size:13px;color:#b7d4ff}.summary{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:16px}.summary article{border:1px solid #313741;border-radius:16px;padding:20px;background:#191d23}.summary h3{margin:0}.summary p{margin-bottom:0}.gallery{display:flex;align-items:flex-start;flex-wrap:wrap;gap:22px}figure{margin:0;background:#191d23;border:1px solid #313741;border-radius:16px;overflow:hidden}.phone{width:240px}.ipad{width:min(610px,100%)}img{display:block;width:100%;height:auto}figcaption{padding:12px 14px;font-size:13px;color:#c0c8d4}video{display:block;max-width:100%;width:360px;max-height:650px;background:#000}.recording{max-width:100%}.recording.ipad video{width:100%;max-height:none}footer{margin-top:36px;padding-top:20px;border-top:1px solid #313741;font-size:14px;color:#a7b0be}@media(max-width:560px){body{padding:20px}.phone{width:calc(50% - 11px)}.gallery{gap:16px}.phone{width:calc(50% - 8px)}figcaption{padding:10px;font-size:12px}}
</style><header><span class="badge">Implemented in the durable chat worktree</span><h1>Durable chat jobs</h1><p>One saved job primitive handles timed reminders and recurring instructions. These captures show the running native app with a local test host.</p><a href="architecture.html">Read the architecture and delivery limits</a></header>
<section class="summary"><article><h3>Send reminder</h3><p>Save fixed text and a time. The host adds the reminder to its chat and queues a notification. No model call.</p></article><article><h3>Run instructions</h3><p>Run a saved check in the same chat with current instructions, memory and tools. Notify when the result requests it, then stop if instructed.</p></article><article><h3>Review boundary</h3><p>The host must be awake. Backend and real Claude acceptance checks pass. These UI tests use a deterministic runner and injected push transport. Physical iPhone delivery remains unverified. Production is unchanged.</p></article></section>
<h2>Verification</h2><p>201 backend tests, 15 independent probes, and 73 Swift tests pass. Typechecking and native builds pass. A real Claude run created both job actions and resumed the same conversation with updated memory. Two unchanged legacy scheduler tests fail with today's clock; all 20 tests in that suite pass with their fixture clock.</p><h2>Native screens and states</h2><p>Tap any capture to inspect it at full resolution. Initial flow captures precede the final row tap-area fix; final recheck captures show that fix.</p><div class="gallery">''' + '\n'.join(cards) + '''</div><h2>Recorded flows</h2><div class="gallery">''' + '\n'.join(videos) + '''</div><footer>These files stay on the MacBook Pro. This link has no login and stops serving after a reboot until sharing restarts.</footer></html>'''
(OUT / 'index.html').write_text(html)
print(OUT / 'index.html')
