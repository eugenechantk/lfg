from pathlib import Path
import shutil,plistlib,subprocess
r=Path(__file__).resolve().parents[3];app=r/'.codex/design/durable-chat-match/LFG Chat Review.app'
shutil.copytree(r/'desktop/build/lfg.app',app,dirs_exist_ok=True)
p=app/'Contents/Info.plist';d=plistlib.loads(p.read_bytes());d['CFBundleIdentifier']='com.eugenechan.lfg-chat-design-review';d['CFBundleName']='LFG Chat Review';d['LSEnvironment']={'LFG_DESKTOP_CONFIG_DIR':str(r/'.codex/design/durable-chat-match/mac-config')};p.write_bytes(plistlib.dumps(d))
subprocess.run(['codesign','--force','--deep','--sign','-',str(app)],check=True)
subprocess.run(['/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister','-f',str(app)],check=True)
