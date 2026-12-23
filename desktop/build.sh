#!/bin/zsh
# Build lfg.app from the single-file SwiftUI source. No Xcode project.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/lfg.app"
ICON_SRC="../ios/LFG/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
MENU_ICON_SRC="../ios/LFG/Assets.xcassets/LaunchIcon.imageset/LaunchIcon.png"
MODULE_CACHE="build/ModuleCache"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$MODULE_CACHE"

# HiddenDirs.swift is compiled in from the iOS client's LFGCore rather than
# copied: the directory mute list is one primitive with one set of matching
# rules (segment boundaries, case-insensitivity, glob patterns), and two
# clients quietly disagreeing about which sessions a pattern hides is a bug
# nobody would think to look for. Its unit tests live with LFGCore
# (`cd ios/LFGCore && swift test`) and cover this build too. Foundation-only,
# so it needs no other part of the package.
swiftc "${LFG_DESKTOP_OPTIMIZATION:--O}" -parse-as-library \
  -module-cache-path "$MODULE_CACHE" \
  -target arm64-apple-macosx26.0 \
  -o "$APP/Contents/MacOS/lfg" \
  LFGSessions.swift \
  DesktopSessionSync.swift \
  DesktopSessionSyncTests.swift \
  DesktopNotifications.swift \
  DesktopITerm.swift \
  DesktopNotificationTests.swift \
  MacMarkdownTests.swift \
  SessionsListS2.swift \
  ScheduledTasksPane.swift \
  ../shared/ScheduledTasksView.swift \
  ../shared/ModelEffortMenu.swift \
  ../shared/Tasks/*.swift \
  ../shared/Usage/*.swift \
  ../ios/LFGCore/Sources/LFGCore/AccountUsage.swift \
  ../shared/Message/*.swift \
  ../ios/LFGCore/Sources/LFGCore/MessageSpaces.swift \
  ../ios/LFGCore/Sources/LFGCore/ChatSessions.swift \
  ../ios/LFGCore/Sources/LFGCore/SessionTranscriptModels.swift \
  ../ios/LFGCore/Sources/LFGCore/ChildAgentSessions.swift \
  ../ios/LFGCore/Sources/LFGCore/ChatJobs.swift \
  ../ios/LFGCore/Sources/LFGCore/SpaceVideoPacket.swift \
  ../ios/LFGCore/Sources/LFGCore/ScheduledTasks.swift \
  ../ios/LFGCore/Sources/LFGCore/TaskPresentation.swift \
  ../ios/LFGCore/Sources/LFGCore/TaskDetailPresentation.swift \
  ../ios/LFGCore/Sources/LFGCore/ScheduleDraft.swift \
  ../ios/LFGCore/Sources/LFGCore/ModelCatalog.swift \
  ../ios/LFGCore/Sources/LFGCore/ModelChipLabel.swift \
  ../ios/LFGCore/Sources/LFGCore/SessionEffort.swift \
  ../ios/LFGCore/Sources/LFGCore/SessionSearchOrder.swift \
  ../ios/LFGCore/Sources/LFGCore/HiddenDirs.swift \
  ../ios/LFGCore/Sources/LFGCore/AlertStatus.swift \
  ../ios/LFGCore/Sources/LFGCore/SessionListRow.swift \
  ../ios/LFGCore/Sources/LFGCore/DesktopSessionList.swift \
  ../ios/LFGCore/Sources/LFGCore/SSEFrameParser.swift \
  ../ios/LFGCore/Sources/LFGCore/TaskDirectoryGrouping.swift

# The transcript is fully offline, including parsing, sanitization, and syntax
# highlighting. Keep the libraries and licenses together in the signed bundle.
mkdir -p "$APP/Contents/Resources/MarkdownViewer"
cp MarkdownVendor/* "$APP/Contents/Resources/MarkdownViewer/"

# App icon: reuse the iOS client's 1024px icon, converted to .icns.
if [[ -f "$ICON_SRC" ]]; then
  ICONSET="build/lfg.iconset"
  ICON_TMP="build/AppIcon-sRGB.png"
  rm -rf "$ICONSET"; mkdir -p "$ICONSET"
  rm -f "$ICON_TMP"
  sips -m "/System/Library/ColorSync/Profiles/sRGB Profile.icc" "$ICON_SRC" --out "$ICON_TMP" >/dev/null
  for size in 16 32 128 256 512; do
    sips -z $size $size "$ICON_TMP" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    sips -z $((size*2)) $((size*2)) "$ICON_TMP" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
  done
  if ! iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns" 2>/dev/null; then
    python3 - "$ICON_TMP" "$APP/Contents/Resources/AppIcon.icns" 2>/dev/null <<'PY' || true
import sys
from pathlib import Path
from PIL import Image, IcnsImagePlugin

source = Path(sys.argv[1])
output = Path(sys.argv[2])
Image.open(source).convert("RGBA").save(
    output,
    format="ICNS",
    sizes=[(16, 16), (32, 32), (128, 128), (256, 256), (512, 512), (1024, 1024)],
)
PY
  fi
  rm -rf "$ICONSET" "$ICON_TMP"
fi

# Menu-bar template image: crop the transparent canonical mark tightly enough
# to read at 18pt, then provide native 1x/2x resources. SwiftUI renders its
# alpha as a template so macOS supplies the correct light/dark menu-bar tint.
if [[ -f "$MENU_ICON_SRC" ]]; then
  MENU_ICON_CROP="build/MenuBarIcon-crop.png"
  rm -f "$MENU_ICON_CROP"
  sips -c 700 700 "$MENU_ICON_SRC" --out "$MENU_ICON_CROP" >/dev/null
  sips -z 18 18 "$MENU_ICON_CROP" --out "$APP/Contents/Resources/MenuBarIcon.png" >/dev/null
  sips -z 36 36 "$MENU_ICON_CROP" --out "$APP/Contents/Resources/MenuBarIcon@2x.png" >/dev/null
  rm -f "$MENU_ICON_CROP"
fi

# The agent logos on task chips: the phone app's SVGs, which AppKit draws natively.
cp ../ios/LFG/Assets.xcassets/agent-claude.imageset/agent-claude.svg \
   ../ios/LFG/Assets.xcassets/agent-codex.imageset/agent-codex.svg "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>lfg</string>
  <key>CFBundleDisplayName</key><string>lfg</string>
  <key>CFBundleIdentifier</key><string>com.eugenechan.lfg-desktop</string>
  <key>CFBundleExecutable</key><string>lfg</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.4.0</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <!-- Local and manually configured LAN hosts may still use plain HTTP. -->
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsArbitraryLoads</key><true/></dict>
  <!-- AppleScript control of iTerm2 -->
  <key>NSAppleEventsUsageDescription</key>
  <string>Opens sessions in iTerm2.</string>
</dict>
</plist>
PLIST

# Prefer a stable signing identity so the TCC automation grant survives
# rebuilds (an ad-hoc signature changes every build and re-prompts).
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
  | awk -F'"' '/Developer ID Application/{print $2; exit}')
# --timestamp=none: the identity signature is only for a stable TCC identity,
# and a timestamp-server hiccup otherwise fails the sign ("A timestamp was
# expected but was not found") and quietly leaves the app ad-hoc signed.
codesign --force --timestamp=none --sign "${IDENTITY:--}" "$APP"
echo "Built: $PWD/$APP"
