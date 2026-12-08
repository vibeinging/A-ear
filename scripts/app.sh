#!/bin/zsh
# 构建 A-ear，把产物放到 build/A-ear.app，并可选运行它（调用者的 AEAR_* 环境变量原样传进去）。
# 用法：scripts/app.sh [--build-only]       只构建不运行
set -euo pipefail

ROOT="${0:A:h:h}"
cd "$ROOT"

if [[ -f "$ROOT/scripts/.env.local" ]]; then
  source "$ROOT/scripts/.env.local"
fi

xcodegen generate >/dev/null

typeset -a build_args
build_args=(
  -project A-ear.xcodeproj
  -scheme A-ear
  -derivedDataPath build/DerivedData
  CODE_SIGN_STYLE=Manual
  CODE_SIGN_IDENTITY="-"
)
if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then
  build_args+=(DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM")
fi

xcodebuild "${build_args[@]}" build >/dev/null

APP="$ROOT/build/A-ear.app"
rm -rf "$APP"
cp -R "$ROOT/build/DerivedData/Build/Products/Debug/A-ear.app" "$APP"

IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep 'Apple Development' | head -1 | awk '{print $2}' || true)"
if [[ -n "$IDENTITY" ]]; then
  find "$APP/Contents" \( -name "*.dylib" -o -name "*.framework" -o -name "*.xpc" \) -print0 | while IFS= read -r -d '' item; do
    codesign --force --options runtime --sign "$IDENTITY" "$item" 2>/dev/null
  done
  codesign --force --options runtime --entitlements "$ROOT/A-ear/A-ear.entitlements" --sign "$IDENTITY" "$APP" 2>/dev/null
else
  echo "提示：未找到 Apple Development 证书，$APP 将使用 ad-hoc 签名（每次重新构建可能需重新授麦克风权限）。" >&2
fi

if [[ "${1:-}" == "--build-only" ]]; then exit 0; fi

# 经 LaunchServices 启动（而不是直接执行二进制）：麦克风和语音识别的授权才记在 A-ear 名下。
typeset -a launch
launch=(open -W -n)
local name
for name in ${(k)parameters[(I)AEAR_*]}; do
  launch+=(--env "$name=${(P)name}")
done
exec "${launch[@]}" "$APP"
