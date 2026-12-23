from pathlib import Path
from html import escape
import shutil, subprocess, json
HERE = Path(__file__).resolve().parent
OUT = Path('/Users/eugenechan/dev/personal/lfg/.worktrees/cua-message/.codex/feature/unified-scheduled-tasks/review')
OUT.mkdir(exist_ok=True)
shutil.copy2(HERE.parents[1] / 'brainstorm/durable-chat-reminders/architecture.html', OUT / 'architecture.html')
cards, videos = [], []
for device in ('phone', 'ipad'):
    folder = HERE / 'native-audit' / device
    for src in sorted(folder.glob('*.png')) + sorted(folder.glob('*.jpg')):
        if (device == 'ipad' and src.stem not in {'04-flat-populated-landscape','08-flat-landscape-software-keyboard','09-flat-populated-portrait','10-flat-empty-portrait','11-flat-empty-landscape','12-open-chat-route-final'}):
            continue  # Preserved audit evidence of the routing defect, before its fix.
        name = device + '-' + src.name
        shutil.copy2(src, OUT / name)
        label = device.title() + ' · ' + src.stem.replace('-', ' ')
        cards.append(f'<figure class="{device}"><a href="{escape(name)}"><img loading="lazy" src="{escape(name)}" alt="{escape(label)}"></a><figcaption>{escape(label)}</figcaption></figure>')
    for src in sorted(folder.glob('*-review.mp4')):
        if device == 'ipad' and src.stem != 'ipad-flat-canvas-final-review':
            continue  # Initial diagnostic recording includes the old route; final routing has a fresh recording.
        name = device + '-' + src.stem + '.mp4'
        dest = OUT / name
        rotation = []
        if device == 'ipad':
            stream = json.loads(subprocess.check_output(['ffprobe','-v','error','-select_streams','v:0','-show_entries','stream=width,height','-of','json',str(src)]))['streams'][0]
            if stream['width'] < stream['height']:
                rotation = ['-display_rotation:v:0', '90']
        subprocess.run(['ffmpeg','-hide_banner','-loglevel','error','-y',*rotation,'-i',str(src),'-c','copy','-movflags','+faststart',str(dest)], check=True)
        asset = name + '?v=' + str(dest.stat().st_mtime_ns)
        videos.append(f'<figure class="recording {device}"><video controls playsinline preload="metadata" src="{escape(asset)}"></video><figcaption>{device.title()} · {escape(src.stem.replace("-"," "))}</figcaption></figure>')
html = '''<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="robots" content="noindex,nofollow"><title>Durable chats — merged native review</title><style>
:root{color-scheme:dark;font:16px/1.55 -apple-system,BlinkMacSystemFont,sans-serif;background:#111316;color:#edf0f4}*{box-sizing:border-box}body{max-width:1500px;margin:auto;padding:28px}header{max-width:850px}h1{font-size:clamp(30px,4vw,44px);line-height:1.15;letter-spacing:-.03em}h2{margin-top:38px}p{color:#bec6d2}a{color:#9ac5ff}.summary{display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:16px}article{border:1px solid #343b45;border-radius:16px;background:#191d23;padding:20px}h3{margin:0}.gallery{display:flex;align-items:flex-start;flex-wrap:wrap;gap:20px}figure{margin:0;border:1px solid #343b45;border-radius:16px;overflow:hidden;background:#191d23}.phone{width:240px}.ipad{width:min(610px,100%)}img{display:block;width:100%}figcaption{padding:12px;font-size:13px}video{display:block;width:360px;max-width:100%;max-height:650px;background:#000}.recording{max-width:100%}.recording.ipad video{width:100%;max-height:none}footer{margin-top:36px;border-top:1px solid #343b45;padding-top:18px;color:#a7b0be}@media(max-width:560px){body{padding:20px}.gallery{gap:14px}.phone{width:calc(50% - 7px)}figcaption{font-size:12px}}
</style><header><h1>Durable chats and shared Tasks</h1><p>Chat reminders, recurring checks and coding tasks now share one scheduled-task system. These captures show the native iPhone and iPad app using a local test host.</p><p><a href="architecture.html">Architecture and delivery limits</a></p></header><section class="summary"><article><h3>One task</h3><p>Create a reminder inside a chat. Find the same task in the main Tasks tab. Edits, pause and cancellation apply in both views.</p></article><article><h3>Three actions</h3><p>Start a coding session, resume a durable chat with its current instructions and memory, or add a fixed reminder without calling a model.</p></article><article><h3>Delivery boundary</h3><p>The host must be awake. Native tests use fake provider and notification transports. Physical iPhone notification delivery remains unverified. Production is unchanged.</p></article></section><h2>Verification</h2><p>411 backend tests, 39 independent probes, 561 Swift package tests, 17 iOS app tests and 259 desktop checks pass. Typechecking and iOS/Mac builds pass. The latest iPad captures show an open conversation canvas in portrait and landscape, including empty chats and the keyboard. Independent native checks cover shared Tasks, conditional checks and Open chat on iPhone and iPad. Notification transports use a test fixture; physical APNs delivery remains unverified.</p><h2>Native screens</h2><p>Tap a capture to see it at full resolution.</p><div class="gallery">''' + '\n'.join(cards) + '''</div><h2>Recorded flows</h2><div class="gallery">''' + '\n'.join(videos) + '''</div><footer>The media stays on the MacBook Pro. This share link has no login and stops serving after a reboot until sharing restarts.</footer></html>'''
(OUT / 'index.html').write_text(html)
print(OUT / 'index.html')
