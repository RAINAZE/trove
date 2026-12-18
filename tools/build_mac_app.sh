#!/bin/sh
# ============================================================
#  把 Electron dist 复制成 dist/Trove.app（不引入 electron-builder）
#
#  用法：  tools/build_mac_app.sh [输出目录]        # 默认 <repo>/dist
#
#  产物结构：
#    Trove.app/Contents/MacOS/Trove            <- Electron 改名而来
#    Trove.app/Contents/Resources/app/         <- main.js / preload.js / package.json
#    Trove.app/Contents/Resources/m1-viewer/   <- 前端 + 本地服务
#    Trove.app/Contents/Resources/*.py         <- eagle_*.py 数据层
#    Trove.app/Contents/Resources/icon.icns    <- 由 mac/icon.png 生成
#
#  构建尾部使用 ad-hoc 重签名（codesign --force --deep --sign -），满足 Apple Silicon arm64 校验。
# ============================================================
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SHELL_DIR="$ROOT/src/electron-shell"
OUT="$ROOT/dist"
if [ "$#" -ge 1 ]; then OUT="$1"; fi
APP="$OUT/Trove.app"
SRC_APP="$SHELL_DIR/node_modules/electron/dist/Electron.app"

if [ ! -d "$SRC_APP" ]; then
  echo "没有找到 $SRC_APP" >&2
  echo "先在 $SHELL_DIR 里跑 pnpm install（会装当前平台版本的 Electron）" >&2
  exit 2
fi

echo "==> 清理 $APP"
rm -rf "$APP"
mkdir -p "$OUT"
cp -R "$SRC_APP" "$APP"

echo "==> 可执行文件改名 Electron -> Trove"
mv "$APP/Contents/MacOS/Electron" "$APP/Contents/MacOS/Trove"

echo "==> 打包应用代码与 Python 侧"
RES="$APP/Contents/Resources"
rm -f "$RES/default_app.asar" "$RES/electron.icns"
if command -v rsync >/dev/null 2>&1; then
  rsync -a \
    --exclude 'node_modules/' \
    --exclude 'logs/' \
    --exclude '__pycache__/' \
    --exclude '*.pyc' \
    --exclude '*.cmd' \
    --exclude 'pnpm-lock.yaml' \
    --exclude 'pnpm-workspace.yaml' \
    --exclude 'library.txt' \
    --exclude 'library.txt.example' \
    "$ROOT/src/" "$RES/"
else
  cp -R "$ROOT/src/." "$RES/"
fi
rm -rf "$RES/electron-shell/node_modules" "$RES/electron-shell/logs" \
       "$RES/electron-shell/mac/icon.png" "$RES/electron-shell/mac/icon-dark.png"
rm -f "$RES/electron-shell/"*.cmd "$RES/electron-shell/pnpm-lock.yaml" \
      "$RES/electron-shell/pnpm-workspace.yaml" "$RES/electron-shell/library.txt" \
      "$RES/electron-shell/library.txt.example"
mv "$RES/electron-shell" "$RES/app"
find "$RES" -name __pycache__ -type d -exec rm -rf {} +
chmod +x "$RES/app/mac/"*.sh 2>/dev/null || true

ICON_PNG="$SHELL_DIR/mac/icon.png"
HAS_ICON=0
if [ -f "$ICON_PNG" ]; then
  echo "==> 生成 icon.icns"
  ICONSET="$OUT/icon.iconset"
  rm -rf "$ICONSET"
  mkdir -p "$ICONSET"
  make_icon() {
    sips -z "$2" "$2" "$ICON_PNG" --out "$ICONSET/$1" >/dev/null
  }
  make_icon icon_16x16.png 16
  make_icon icon_16x16@2x.png 32
  make_icon icon_32x32.png 32
  make_icon icon_32x32@2x.png 64
  make_icon icon_128x128.png 128
  make_icon icon_128x128@2x.png 256
  make_icon icon_256x256.png 256
  make_icon icon_256x256@2x.png 512
  make_icon icon_512x512.png 512
  make_icon icon_512x512@2x.png 1024
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/icon.icns"
  rm -rf "$ICONSET"
  HAS_ICON=1
else
  echo "（跳过图标：没有 $ICON_PNG，可先跑 tools/make_app_icon.py）" >&2
fi

echo "==> 打补丁 Info.plist"
PLIST="$APP/Contents/Info.plist"
PB=/usr/libexec/PlistBuddy
plist() {
  "$PB" -c "Set :$1 $3" "$PLIST" >/dev/null 2>&1 || "$PB" -c "Add :$1 $2 $3" "$PLIST"
}
plist CFBundleName string Trove
plist CFBundleDisplayName string Trove
plist CFBundleExecutable string Trove
plist CFBundleIdentifier string com.trove.app
if [ "$HAS_ICON" -eq 1 ]; then
  plist CFBundleIconFile string icon.icns
else
  "$PB" -c "Delete :CFBundleIconFile" "$PLIST" >/dev/null 2>&1 || true
fi
plist CFBundleShortVersionString string 1.0.0
plist CFBundleVersion string 1.0.0
plist LSMinimumSystemVersion string 13.0
plist NSHighResolutionCapable bool true
plist LSApplicationCategoryType string public.app-category.graphics-design
"$PB" -c "Delete :ElectronAsarIntegrity" "$PLIST" >/dev/null 2>&1 || true
"$PB" -c "Delete :CFBundleDocumentTypes" "$PLIST" >/dev/null 2>&1 || true
"$PB" -c "Add :CFBundleDocumentTypes array" "$PLIST"
"$PB" -c "Add :CFBundleDocumentTypes:0 dict" "$PLIST"
"$PB" -c "Add :CFBundleDocumentTypes:0:CFBundleTypeName string 'Eagle Library'" "$PLIST"
"$PB" -c "Add :CFBundleDocumentTypes:0:CFBundleTypeRole string Editor" "$PLIST"
"$PB" -c "Add :CFBundleDocumentTypes:0:LSTypeIsPackage bool true" "$PLIST"
"$PB" -c "Add :CFBundleDocumentTypes:0:CFBundleTypeExtensions array" "$PLIST"
"$PB" -c "Add :CFBundleDocumentTypes:0:CFBundleTypeExtensions:0 string library" "$PLIST"
plutil -lint "$PLIST"

if command -v codesign >/dev/null 2>&1; then
  echo "==> Ad-hoc 重签名（Apple Silicon / Gatekeeper 校验）"
  xattr -cr "$APP" 2>/dev/null || true
  codesign --force --deep --sign - "$APP"
  codesign --verify --deep --strict "$APP"
fi

touch "$APP"
echo
echo "==> 完成：$APP"
echo "打开方式："
echo "  open \"$APP\""
echo "  open \"$APP\" --args \"/Users/you/Pictures/xxx.library\""
