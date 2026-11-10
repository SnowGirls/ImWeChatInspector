#!/usr/bin/env bash
# 用法: bash scripts/build.sh [Debug|Release]
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${1:-Release}"
cd "$ROOT"
xcodebuild -project ImWeChatInspector.xcodeproj -scheme ImWeChatInspector \
    -configuration "$CONFIG" -derivedDataPath build build | tail -3
APP="$ROOT/build/Build/Products/$CONFIG/ImWeChatInspector.app"
codesign --verify --strict "$APP"
echo "built: $APP"
echo "运行: open \"$APP\""
