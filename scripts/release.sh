#!/bin/zsh
# 构建可分发的签名 + 公证版 A-ear.app 与拖拽安装 DMG（消除 macOS Gatekeeper「无法验证开发者」提示）。
#
# 用法：
#   scripts/release.sh                          # 使用 Developer ID Application 签名并打 DMG + SHA256
#   scripts/release.sh --notarize               # 签名 + 提交 Apple 公证 + 装订票据 + 生成 SHA256
#   VERSION=0.2.0 scripts/release.sh --notarize --publish  # 额外自动创建 GitHub Release 并上传资产
#
# 可在 scripts/.env.local（已 gitignore）配置本机参数：
#   DEVELOPMENT_TEAM="<你的TeamID>"
#   NOTARY_PROFILE="A-ear-Notary"
#
# 首次开启 --notarize 前，只需把 Apple ID 专用密码存进本机钥匙串一次：
#   xcrun notarytool store-credentials "A-ear-Notary" \
#     --apple-id "<你的AppleID邮箱>" \
#     --team-id "<你的TeamID>" \
#     --password "<App专用密码>"
set -euo pipefail

ROOT="${0:A:h:h}"
cd "$ROOT"

if [[ -f "$ROOT/scripts/.env.local" ]]; then
  source "$ROOT/scripts/.env.local"
fi

NOTARIZE=0
PUBLISH=0
NOTARY_PROFILE="${NOTARY_PROFILE:-A-ear-Notary}"
VERSION="${VERSION:-}"

for arg in "$@"; do
  case "$arg" in
    --notarize) NOTARIZE=1 ;;
    --publish) PUBLISH=1 ;;
    *) echo "未知参数: $arg" >&2; exit 2 ;;
  esac
done

IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep 'Developer ID Application' | head -1 | awk '{print $2}' || true)"
if [[ -z "$IDENTITY" ]]; then
  echo "错误：本机钥匙串未找到 'Developer ID Application' 证书，无法构建免安全警告安装包。" >&2
  exit 1
fi
echo "==> 使用分发证书: $IDENTITY"

echo "==> 生成 Xcode 工程并编译 Release..."
xcodegen generate >/dev/null

typeset -a build_args
build_args=(
  -project A-ear.xcodeproj
  -scheme A-ear
  -configuration Release
  -derivedDataPath build/DerivedDataRelease
  CODE_SIGN_STYLE=Manual
  CODE_SIGN_IDENTITY="-"
)
if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then
  build_args+=(DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM")
fi
if [[ -n "$VERSION" ]]; then
  build_args+=(MARKETING_VERSION="$VERSION")
fi

xcodebuild "${build_args[@]}" build >/dev/null

BUILT_APP="$ROOT/build/DerivedDataRelease/Build/Products/Release/A-ear.app"
if [[ -z "$VERSION" ]]; then
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$BUILT_APP/Contents/Info.plist" 2>/dev/null || echo '0.1.0')"
fi

DIST_DIR="$ROOT/dist"
STAGE_DIR="$DIST_DIR/stage"
APP="$DIST_DIR/A-ear.app"
DMG_NAME="A-ear-${VERSION}.dmg"
DMG="$DIST_DIR/$DMG_NAME"
SHA_FILE="${DMG}.sha256"
ENTITLEMENTS="$ROOT/A-ear/A-ear.entitlements"

mkdir -p "$DIST_DIR"
rm -rf "$APP" "$STAGE_DIR" "$DMG" "$SHA_FILE"
cp -R "$BUILT_APP" "$APP"

echo "==> 深度签名嵌套库与主程序（Hardened Runtime + Timestamp）..."
find "$APP/Contents" \( -name "*.dylib" -o -name "*.framework" -o -name "*.xpc" \) -print0 | while IFS= read -r -d '' item; do
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$item"
done
codesign --force --options runtime --timestamp \
  --entitlements "$ENTITLEMENTS" \
  --sign "$IDENTITY" "$APP"

codesign --verify --deep --strict --verbose=2 "$APP"
echo "==> App 签名校验通过 (v${VERSION})"

echo "==> 打包拖拽安装 DMG: $DMG"
mkdir -p "$STAGE_DIR"
cp -R "$APP" "$STAGE_DIR/A-ear.app"
ln -s /Applications "$STAGE_DIR/Applications"

hdiutil create -volname "A-ear" -srcfolder "$STAGE_DIR" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE_DIR"

codesign --force --timestamp --sign "$IDENTITY" "$DMG"
echo "==> DMG 已生成并签名: $DMG"

if [[ "$NOTARIZE" -eq 1 ]]; then
  echo "==> 提交 Apple 公证（profile: $NOTARY_PROFILE）..."
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  echo "==> 装订公证票据到 DMG..."
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
  echo "==> 公证完成！任意 Mac 下载打开均不会再出现 Gatekeeper 安全警告。"
else
  echo ""
  echo "提示：已完成 Developer ID 签名与 Hardened Runtime 打包。"
  echo "若要发给其他 Mac 且彻底消除「Apple 无法检查其是否包含恶意软件」提示，请执行："
  echo "  1) 首次存一次凭证（仅需做一次）："
  echo "     xcrun notarytool store-credentials \"$NOTARY_PROFILE\" --apple-id \"<你的AppleID>\" --team-id \"<你的TeamID>\" --password \"<App专用密码>\""
  echo "  2) 再次运行公证打包："
  echo "     scripts/release.sh --notarize"
fi

# Generate SHA-256 AFTER notarization/stapling so the checksum matches the final distributed DMG.
(cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")
echo "==> SHA-256 校验文件已生成: $SHA_FILE"

if [[ "$PUBLISH" -eq 1 ]]; then
  TAG="v${VERSION}"
  echo "==> 发布 GitHub Release $TAG..."
  gh release create "$TAG" "$DMG" "$SHA_FILE" \
    --title "A-ear ${TAG}" \
    --generate-notes
  echo "==> GitHub Release $TAG 已发布！"
fi
