#!/bin/zsh
# 用独立 App 身份运行 aearctl：麦克风和语音识别的授权记在 com.four.aear.aearctl 名下，
# 而不是记到终端或启动它的 agent 上。用法：scripts/cli.sh probe
set -euo pipefail

ROOT="${0:A:h:h}"
BUILD="$ROOT/build"
APP="$BUILD/aearctl.app"
OUT="$BUILD/cli.out"
ERR="$BUILD/cli.err"

swift build --package-path "$ROOT" >/dev/null
mkdir -p "$APP/Contents/MacOS"
cp "$ROOT/.build/debug/aearctl" "$APP/Contents/MacOS/aearctl"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
    <key>CFBundleExecutable</key><string>aearctl</string>
    <key>CFBundleIdentifier</key><string>com.four.aear.aearctl</string>
    <key>CFBundleName</key><string>aearctl</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSUIElement</key><true/>
    <key>NSMicrophoneUsageDescription</key><string>aearctl 是 A-ear 的命令行自测工具，需要用麦克风验证录音。</string>
    <key>NSSpeechRecognitionUsageDescription</key><string>aearctl 用系统语音识别验证本机转写。</string>
</dict>
</plist>
PLIST

# 用开发证书签名，授权记录才不会在每次重新构建后失效。
IDENTITY="$(security find-identity -v -p codesigning | grep 'Apple Development' | head -1 | awk '{print $2}')"
if [[ -n "$IDENTITY" ]]; then
  codesign --force --sign "$IDENTITY" "$APP" 2>/dev/null
else
  codesign --force --sign - "$APP"
fi

: > "$OUT"
: > "$ERR"
open -W -n --stdout "$OUT" --stderr "$ERR" "$APP" --args "$@"
cat "$OUT"
cat "$ERR" >&2
