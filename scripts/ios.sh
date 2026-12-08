#!/bin/zsh
# 快速编译、签名、安装并核验 A-ear-iOS（含内嵌 A-ear-Watch）到真机 iPhone。
# 用法：
#   scripts/ios.sh              编译 + 安装 + 启动到已连接的 iPhone
#   scripts/ios.sh --build-only 只编译真机包
#   scripts/ios.sh --check      拉取手机上当前数据库和最新一段 .m4a，核对时长与转写状态
set -euo pipefail

ROOT="${0:A:h:h}"
cd "$ROOT"

BUNDLE_ID="${IOS_BUNDLE_ID:-com.four.aear.ios}"
FALLBACK_XCODE_ID="${IOS_XCODE_ID:-}"
FALLBACK_DEVICECTL_ID="${IOS_DEVICECTL_ID:-}"

detect_devicectl_id() {
  local detected
  detected="$(xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && /(available|connected)/ { for (i=1; i<=NF; i++) if ($i ~ /^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-/) { print $i; exit } }')"
  local resolved="${detected:-$FALLBACK_DEVICECTL_ID}"
  if [[ -z "$resolved" ]]; then
    echo "错误：未检测到已连接的 iPhone，请通过 USB 连接并信任电脑，或设置 IOS_DEVICECTL_ID。" >&2
    exit 1
  fi
  echo "$resolved"
}

detect_xcode_id() {
  local detected
  detected="$(xcodebuild -project A-ear.xcodeproj -scheme A-ear-iOS -showdestinations 2>/dev/null | awk -F'id:' '/platform:iOS,/ && !/placeholder/ { split($2, a, ","); gsub(/ /, "", a[1]); print a[1]; exit }')"
  local resolved="${detected:-$FALLBACK_XCODE_ID}"
  if [[ -z "$resolved" ]]; then
    echo "错误：Xcode 未找到真机 iOS 目标设备，请解锁 iPhone 后重试，或设置 IOS_XCODE_ID。" >&2
    exit 1
  fi
  echo "$resolved"
}

if [[ "${1:-}" == "--check" ]]; then
  DEVICE_ID="$(detect_devicectl_id)"
  SCRATCH="$(mktemp -d /tmp/aear-ios-check.XXXXXX)"
  trap 'rm -rf "$SCRATCH"' EXIT

  echo "Checking iPhone ($DEVICE_ID) container for $BUNDLE_ID..."
  xcrun devicectl device copy from --device "$DEVICE_ID" --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" --source "Library/Application Support/A-ear/aear.sqlite3" --destination "$SCRATCH/aear.sqlite3" >/dev/null
  xcrun devicectl device copy from --device "$DEVICE_ID" --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" --source "Library/Application Support/A-ear/aear.sqlite3-wal" --destination "$SCRATCH/aear.sqlite3-wal" >/dev/null 2>&1 || true
  xcrun devicectl device copy from --device "$DEVICE_ID" --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" --source "Library/Application Support/A-ear/aear.sqlite3-shm" --destination "$SCRATCH/aear.sqlite3-shm" >/dev/null 2>&1 || true

  echo "\n=== CHUNKS (latest 10) ==="
  sqlite3 -header -column "$SCRATCH/aear.sqlite3" "SELECT id, day, startMS, durationMS, byteCount, deviceName, audioState FROM chunks ORDER BY id DESC LIMIT 10;"
  echo "\n=== TRANSCRIPTS (latest 10) ==="
  sqlite3 -header -column "$SCRATCH/aear.sqlite3" "SELECT chunkID, state, engine, error, elapsedMS FROM transcripts ORDER BY chunkID DESC LIMIT 10;"
  echo "\n=== SEGMENTS PER CHUNK ==="
  sqlite3 -header -column "$SCRATCH/aear.sqlite3" "SELECT chunkID, COUNT(*) AS segs, MIN(startMS) AS firstMS, MAX(endMS) AS lastMS FROM segments GROUP BY chunkID ORDER BY chunkID DESC LIMIT 10;"

  LATEST_ROW="$(sqlite3 -separator '|' "$SCRATCH/aear.sqlite3" "SELECT day, filePath, durationMS FROM chunks ORDER BY id DESC LIMIT 1;")"
  if [[ -n "$LATEST_ROW" ]]; then
    DAY="${LATEST_ROW%%|*}"
    REST="${LATEST_ROW#*|}"
    FILE_PATH="${REST%%|*}"
    DB_DUR_MS="${REST#*|}"
    FNAME="${FILE_PATH:t}"
    if xcrun devicectl device copy from --device "$DEVICE_ID" --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" --source "Library/Application Support/A-ear/Recordings/$DAY/$FNAME" --destination "$SCRATCH/$FNAME" >/dev/null 2>&1; then
      echo "\n=== LATEST AUDIO ($DAY/$FNAME) ==="
      echo "DB durationMS: $DB_DUR_MS"
      afinfo "$SCRATCH/$FNAME" | grep -E "Data format|estimated duration|bit rate"
    fi
  fi
  exit 0
fi

xcodegen generate >/dev/null

XCODE_ID="$(detect_xcode_id)"
echo "Building A-ear-iOS for destination id=$XCODE_ID..."
typeset -a ios_build_args
ios_build_args=(
  -project A-ear.xcodeproj
  -scheme A-ear-iOS
  -configuration Debug
  -destination "platform=iOS,id=$XCODE_ID"
  -derivedDataPath "$ROOT/build/DerivedData-iOS"
  -allowProvisioningUpdates
)
if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then
  ios_build_args+=(DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM")
fi
xcodebuild "${ios_build_args[@]}" build

APP_PATH="$ROOT/build/DerivedData-iOS/Build/Products/Debug-iphoneos/A-ear-iOS.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "Build product missing at $APP_PATH" >&2
  exit 1
fi

if [[ "${1:-}" == "--build-only" ]]; then
  exit 0
fi

DEVICE_ID="$(detect_devicectl_id)"
echo "Installing $APP_PATH onto $DEVICE_ID..."
xcrun devicectl device install app --device "$DEVICE_ID" "$APP_PATH"

echo "Launching $BUNDLE_ID on $DEVICE_ID..."
xcrun devicectl device process launch --device "$DEVICE_ID" "$BUNDLE_ID" || true
