#!/bin/sh
# ============================================================
#  TroveNative.app 公开发行流水线：Developer ID 由内向外签名 + Hardened Runtime
#  + Apple 公证（notarytool）+ Staple + Gatekeeper 校验 + 精美标准化 DMG
#  （支持无头 CI 安全回退）+ 可选 .dSYM.tar.zst 归档 + SHA-256
#  + 签名 appcast.json v2 + 校验和 Homebrew Cask（trove.rb）
#
#  环境变量（正式发行必填，--dry-run 可省略）：
#    TROVE_CODESIGN_IDENTITY
#    TROVE_NOTARY_PROFILE（或 TROVE_APPLE_ID + TROVE_TEAM_ID + TROVE_APP_PASSWORD）
#    TROVE_RELEASE_BASE_URL（例如 https://github.com/<owner>/<repo>/releases，或分别提供 TROVE_DOWNLOAD_BASE_URL / TROVE_RELEASE_NOTES_URL）
#  可选环境变量：
#    TROVE_APPCAST_URL / TROVE_UPDATE_PUBKEY / TROVE_APPCAST_SIGN_KEY
#    TROVE_PROVISIONING_PROFILE / TROVE_TEAM_ID / TROVE_BUILD_NUMBER
#    TROVE_DMG_STYLE（auto | styled | headless，默认 auto）
# ============================================================
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
OUT="$ROOT/dist/release"
APP="$ROOT/dist/TroveNative.app"
APP_SET=0
BASE_ENTITLEMENTS="$HERE/entitlements.plist"
ENTITLEMENTS="$BASE_ENTITLEMENTS"
USE_ICLOUD_PROFILE=0
if [ -n "${TROVE_PROVISIONING_PROFILE:-}" ]; then
  [ -f "$TROVE_PROVISIONING_PROFILE" ] || { echo "Error: TROVE_PROVISIONING_PROFILE 文件不存在：$TROVE_PROVISIONING_PROFILE" >&2; exit 1; }
  ENTITLEMENTS="$HERE/entitlements.icloud.plist"
  USE_ICLOUD_PROFILE=1
fi
DRY_RUN=0
ADHOC=0
SKIP_BUILD=0
UPDATE_CASK=0
STAMP_CASK_ONLY=0
DMG_STYLE="${TROVE_DMG_STYLE:-auto}"
VERSION_OVERRIDE=""
DOWNLOAD_BASE_URL="${TROVE_DOWNLOAD_BASE_URL:-}"
RELEASE_NOTES_URL="${TROVE_RELEASE_NOTES_URL:-}"
RELEASE_BASE_URL="${TROVE_RELEASE_BASE_URL:-}"
APPCAST_URL="${TROVE_APPCAST_URL:-}"
ARCH_OVERRIDE="${TROVE_ARCH:-}"
ARM64_SHA256=""
X86_64_SHA256=""
ARCH=""

usage() {
  cat <<EOF
Usage: $0 [OPTIONS]
  --dry-run                 Validate full release pipeline without Developer ID / notary credentials
  --adhoc                   Build a real ad-hoc signed community DMG (skips Developer ID & Apple notarization)
  --skip-build              Reuse existing TroveNative.app instead of rebuilding
  --app PATH                Path to TroveNative.app (default: dist/TroveNative.app; or dist/x86_64/TroveNative.app when --arch x86_64)
  --arch ARCH               Target architecture override: arm64 | x86_64 (default: auto-detect via lipo -archs)
  --out DIR                 Output directory for DMG/SHA256/appcast/trove.rb (default: dist/release)
  --version VER             Override version string (default: Info.plist CFBundleShortVersionString)
  --dmg-style MODE          DMG layout mode: auto (default) | styled | headless
  --release-base-url URL    Base releases URL (e.g. https://github.com/<owner>/<repo>/releases)
  --download-base-url URL   Base download URL for appcast (overrides --release-base-url/download)
  --release-notes-url URL   Release notes URL for appcast (overrides --release-base-url)
  --appcast-url URL         Public appcast URL (also forwarded to build_native_mac_app.sh Info.plist)
  --arm64-sha256 SHA        Explicit arm64 DMG SHA-256 to stamp into Homebrew Cask (trove.rb)
  --x86_64-sha256 SHA       Explicit x86_64 DMG SHA-256 to stamp into Homebrew Cask (trove.rb)
  --stamp-cask-only         Only render stamped trove.rb into --out (requires --version and release URL)
  --update-cask             Also stamp tools/trove.rb in-place with version, URLs, and DMG SHA-256
  -h, --help                Show this help
EOF
}

need_val() { [ "$2" -gt 1 ] || { echo "Missing value for $1" >&2; exit 2; }; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --adhoc) ADHOC=1 ;;
    --skip-build) SKIP_BUILD=1 ;;
    --update-cask) UPDATE_CASK=1 ;;
    --stamp-cask-only) STAMP_CASK_ONLY=1 ;;
    --app) need_val "$1" "$#"; APP="$2"; APP_SET=1; shift ;;
    --arch) need_val "$1" "$#"; ARCH_OVERRIDE="$2"; shift ;;
    --arch=*) ARCH_OVERRIDE="${1#--arch=}" ;;
    --out) need_val "$1" "$#"; OUT="$2"; shift ;;
    --version) need_val "$1" "$#"; VERSION_OVERRIDE="$2"; shift ;;
    --dmg-style) need_val "$1" "$#"; DMG_STYLE="$2"; shift ;;
    --dmg-style=*) DMG_STYLE="${1#--dmg-style=}" ;;
    --release-base-url) need_val "$1" "$#"; RELEASE_BASE_URL="$2"; shift ;;
    --download-base-url) need_val "$1" "$#"; DOWNLOAD_BASE_URL="$2"; shift ;;
    --release-notes-url) need_val "$1" "$#"; RELEASE_NOTES_URL="$2"; shift ;;
    --appcast-url) need_val "$1" "$#"; APPCAST_URL="$2"; shift ;;
    --arm64-sha256) need_val "$1" "$#"; ARM64_SHA256="$2"; shift ;;
    --x86_64-sha256) need_val "$1" "$#"; X86_64_SHA256="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

case "$DMG_STYLE" in
  auto|styled|headless) ;;
  *) echo "Error: 非法 --dmg-style 参数：${DMG_STYLE}（仅支持 auto | styled | headless）" >&2; exit 2 ;;
esac

if [ "$DRY_RUN" -eq 1 ] && [ "$ADHOC" -eq 1 ]; then
  echo "Error: --dry-run 与 --adhoc 不可同时使用" >&2
  exit 2
fi

if [ -n "$ARCH_OVERRIDE" ]; then
  case "$ARCH_OVERRIDE" in
    arm64|x86_64) ;;
    *) echo "Error: 非法 --arch 参数：${ARCH_OVERRIDE}（仅支持 arm64 | x86_64）" >&2; exit 2 ;;
  esac
fi

detect_app_arch() {
  _bin="$1/Contents/MacOS/TroveNative"
  if [ -f "$_bin" ] && command -v lipo >/dev/null 2>&1; then
    _archs="$(lipo -archs "$_bin" 2>/dev/null || true)"
    case " $_archs " in
      *" arm64 "*" x86_64 "*|*" x86_64 "*" arm64 "*) echo "universal"; return 0 ;;
      *" x86_64 "*) echo "x86_64"; return 0 ;;
      *" arm64 "*) echo "arm64"; return 0 ;;
    esac
  fi
  uname -m
}

render_homebrew_cask() {
  _cask_out="$1"
  _ver="$2"
  _cur_arch="$3"
  _cur_sha="$4"
  _dl_base="$5"
  _notes_url="$6"
  _arm_sha="$7"
  _x86_sha="$8"
  _arm_appcast="$9"
  shift 9
  _x86_appcast="$1"
  _upd_inplace="$2"

  [ -f "$HERE/trove.rb" ] || return 0
  mkdir -p "$(dirname "$_cask_out")"
  python3 -X utf8 - "$HERE/trove.rb" "$_cask_out" "$_ver" "$_cur_arch" "$_cur_sha" \
    "$_dl_base" "$_notes_url" "$_arm_sha" "$_x86_sha" "$_arm_appcast" "$_x86_appcast" "$_upd_inplace" <<'PY'
import re, sys
from pathlib import Path

(
    src_p, out_p, ver, cur_arch, cur_sha,
    dl_base, notes_url, arm_sha_arg, x86_sha_arg,
    arm_appcast, x86_appcast, update_in_place,
) = sys.argv[1:13]

HEX64_RE = re.compile(r"^[0-9a-f]{64}$")

def _extract_existing_sha(text: str, block_name: str) -> str:
    m = re.search(rf"\b{block_name}\s+do\b(.*?)\n  end\b", text, flags=re.S)
    if not m:
        return ""
    sm = re.search(r'\bsha256\s+"([0-9a-fA-F]{64})"', m.group(1))
    return sm.group(1).lower() if sm else ""

existing_text = Path(src_p).read_text(encoding="utf-8") if Path(src_p).is_file() else ""
existing_arm = _extract_existing_sha(existing_text, "on_arm")
existing_x86 = _extract_existing_sha(existing_text, "on_intel")

def _pick_sha(explicit: str, arch_key: str, existing: str, placeholder: str) -> str:
    if explicit and explicit.strip():
        return explicit.strip().lower()
    if cur_arch == arch_key and cur_sha and cur_sha.strip():
        return cur_sha.strip().lower()
    if existing and HEX64_RE.match(existing):
        return existing
    return placeholder

arm_sha = _pick_sha(arm_sha_arg, "arm64", existing_arm, "REPLACE_WITH_ARM64_RELEASE_DMG_SHA256")
x86_sha = _pick_sha(x86_sha_arg, "x86_64", existing_x86, "REPLACE_WITH_X86_64_RELEASE_DMG_SHA256")

rel_base = notes_url.rstrip("/")
homepage = re.sub(r"/releases$", "", rel_base)
dl_base_norm = dl_base.rstrip("/")
stamped = f'''cask "trove" do
  # Stamped by tools/release_mac_dmg.sh
  version "{ver}"

  on_arm do
    sha256 "{arm_sha}"
    depends_on macos: ">= :sequoia"

    url "{dl_base_norm}/v#{{version}}/Trove-#{{version}}-arm64.dmg"

    livecheck do
      url "{arm_appcast}"
      strategy :json do |json|
        json.dig("latest", "version")
      end
    end
  end

  on_intel do
    sha256 "{x86_sha}"
    depends_on macos: ">= :ventura"

    url "{dl_base_norm}/v#{{version}}/Trove-#{{version}}-x86_64.dmg"

    livecheck do
      url "{x86_appcast}"
      strategy :json do |json|
        json.dig("latest", "version")
      end
    end
  end

  name "Trove"
  desc "Native macOS visual asset manager with Metal 120Hz canvas and local AI"
  homepage "{homepage}"

  auto_updates true

  app "Trove.app"
  binary "#{{appdir}}/Trove.app/Contents/MacOS/trove"

  uninstall quit: "com.trove.native"

  zap trash: [
    "~/Library/Application Support/Trove",
    "~/Library/Caches/com.trove.native",
    "~/Library/Preferences/com.trove.native.plist",
    "~/Library/Saved Application State/com.trove.native.savedState",
  ]

  caveats <<~EOS
    The bundled `trove` CLI has been linked into your PATH from:
      #{{appdir}}/Trove.app/Contents/MacOS/trove

    Note: `brew uninstall --zap trove` removes application state/caches only and
    never deletes your `.trovelib` libraries or In-Place media directories.
  EOS
end
'''
Path(out_p).write_text(stamped, encoding="utf-8")
if update_in_place == "1":
    Path(src_p).write_text(stamped, encoding="utf-8")
PY
  if command -v ruby >/dev/null 2>&1; then
    ruby -c "$_cask_out" >/dev/null
  fi
}

# Derive release URLs without ever falling back to the dead github.com/trove-app/trove placeholder
if [ -n "$RELEASE_BASE_URL" ]; then
  _norm_rel="${RELEASE_BASE_URL%/}"
  [ -n "$DOWNLOAD_BASE_URL" ] || case "$_norm_rel" in
    */download) DOWNLOAD_BASE_URL="$_norm_rel" ;;
    *) DOWNLOAD_BASE_URL="${_norm_rel}/download" ;;
  esac
  [ -n "$RELEASE_NOTES_URL" ] || RELEASE_NOTES_URL="${_norm_rel%/download}"
fi
if [ -n "$DOWNLOAD_BASE_URL" ] && [ -z "$RELEASE_NOTES_URL" ]; then
  RELEASE_NOTES_URL="${DOWNLOAD_BASE_URL%/}"
  RELEASE_NOTES_URL="${RELEASE_NOTES_URL%/download}"
fi

if [ "$DRY_RUN" -eq 0 ] && [ "$STAMP_CASK_ONLY" -eq 0 ]; then
  if [ -z "$DOWNLOAD_BASE_URL" ]; then
    echo "Error: 正式发布必须设置 TROVE_RELEASE_BASE_URL（或 TROVE_DOWNLOAD_BASE_URL / --download-base-url），禁止回退占位仓库地址" >&2
    exit 1
  fi
  for _u in "$DOWNLOAD_BASE_URL" "$RELEASE_NOTES_URL" "$APPCAST_URL"; do
    case "$_u" in
      *github.com/trove-app/trove*)
        echo "Error: 检测到占位发布地址（github.com/trove-app/trove），请配置真实仓库 URL：$_u" >&2
        exit 1 ;;
      "") ;;
      https://*) ;;
      *)
        echo "Error: 正式发布 URL 必须使用 https://：$_u" >&2
        exit 1 ;;
    esac
  done
elif [ -z "$DOWNLOAD_BASE_URL" ]; then
  DOWNLOAD_BASE_URL="https://dry-run.invalid/trove/releases/download"
  RELEASE_NOTES_URL="https://dry-run.invalid/trove/releases"
  echo "[dry-run] 未配置 TROVE_RELEASE_BASE_URL / TROVE_DOWNLOAD_BASE_URL，使用本地演练地址（正式发布必填真实 HTTPS 地址）"
fi

ARM64_APPCAST_URL="${RELEASE_NOTES_URL%/}/latest/download/appcast.json"
X86_64_APPCAST_URL="${RELEASE_NOTES_URL%/}/latest/download/appcast-x86_64.json"

if [ "$STAMP_CASK_ONLY" -eq 1 ]; then
  if [ -z "$VERSION_OVERRIDE" ] && [ -f "$ROOT/trove-rs/Cargo.toml" ]; then
    VERSION_OVERRIDE="$(python3 -X utf8 - "$ROOT/trove-rs/Cargo.toml" <<'PY'
import re, sys
from pathlib import Path
txt = Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r'(?ms)^\[workspace\.package\]\s.*?^version\s*=\s*"([^"]+)"', txt)
print(m.group(1) if m else "")
PY
)"
  fi
  if [ -z "$VERSION_OVERRIDE" ] && [ -f "$APP/Contents/Info.plist" ]; then
    VERSION_OVERRIDE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || true)"
  fi
  [ -n "$VERSION_OVERRIDE" ] || { echo "Error: --stamp-cask-only 无法自动解析版本号，请显式指定 --version <VER>" >&2; exit 2; }
  CASK_OUT_PATH="$OUT/trove.rb"
  render_homebrew_cask "$CASK_OUT_PATH" "$VERSION_OVERRIDE" "" "" \
    "$DOWNLOAD_BASE_URL" "$RELEASE_NOTES_URL" "$ARM64_SHA256" "$X86_64_SHA256" \
    "$ARM64_APPCAST_URL" "$X86_64_APPCAST_URL" "$UPDATE_CASK"
  echo "==> 已生成多架构 Homebrew Cask：$CASK_OUT_PATH"
  exit 0
fi

if [ "$SKIP_BUILD" -eq 0 ]; then
  _build_arch="${ARCH_OVERRIDE:-$(uname -m)}"
  if [ "$_build_arch" = "x86_64" ] && [ "$APP_SET" -eq 0 ]; then
    APP="$ROOT/dist/x86_64/TroveNative.app"
  fi
  if [ "$DRY_RUN" -eq 0 ]; then
    if [ -n "$APPCAST_URL" ]; then
      export TROVE_APPCAST_URL="$APPCAST_URL"
    elif [ "$_build_arch" = "x86_64" ]; then
      export TROVE_APPCAST_URL="$X86_64_APPCAST_URL"
    else
      export TROVE_APPCAST_URL="$ARM64_APPCAST_URL"
    fi
  fi
  echo "==> [Release 1/7] 构建生产版 TroveNative.app（arch=${_build_arch}，含单包伴生 trove CLI）"
  if [ "$_build_arch" = "x86_64" ]; then
    if [ "$DRY_RUN" -eq 0 ] && [ "$ADHOC" -eq 0 ]; then
      "$HERE/build_native_mac_app.sh" --legacy-intel --skip-sign "$(dirname "$APP")"
    else
      "$HERE/build_native_mac_app.sh" --legacy-intel "$(dirname "$APP")"
    fi
  else
    if [ "$DRY_RUN" -eq 0 ] && [ "$ADHOC" -eq 0 ]; then
      "$HERE/build_native_mac_app.sh" --skip-sign "$(dirname "$APP")"
    else
      "$HERE/build_native_mac_app.sh" "$(dirname "$APP")"
    fi
  fi
else
  echo "==> [Release 1/7] 跳过构建，复用 $APP"
fi

[ -d "$APP" ] && [ -x "$APP/Contents/MacOS/TroveNative" ] || { echo "Error: 未找到有效的生产包：$APP" >&2; exit 1; }
if [ -e "$APP/Contents/Resources/.trove-dev-build" ] || [ -e "$APP/Contents/.trove-dev-build" ]; then
  echo "Error: 拒绝打包开发构建包体（检测到 .trove-dev-build 开发标记）！请使用生产构建（不带 --dev-app / --dev-ffi）重新构建 TroveNative.app" >&2
  exit 1
fi
[ -f "$BASE_ENTITLEMENTS" ] || { echo "Error: 缺少基础 entitlements 文件：$BASE_ENTITLEMENTS" >&2; exit 1; }
plutil -lint "$BASE_ENTITLEMENTS" >/dev/null
[ -f "$ENTITLEMENTS" ] || { echo "Error: 缺少 entitlements 文件：$ENTITLEMENTS" >&2; exit 1; }
plutil -lint "$ENTITLEMENTS" >/dev/null
PLIST="$APP/Contents/Info.plist"
[ -f "$PLIST" ] || { echo "Error: 缺少 Info.plist：$PLIST" >&2; exit 1; }
plutil -lint "$PLIST" >/dev/null

DETECTED_ARCH="$(detect_app_arch "$APP")"
ARCH="${ARCH_OVERRIDE:-$DETECTED_ARCH}"
if [ -n "$ARCH_OVERRIDE" ] && [ "$ARCH_OVERRIDE" != "$DETECTED_ARCH" ]; then
  echo "WARN: --arch=${ARCH_OVERRIDE} 与二进制实测架构 (${DETECTED_ARCH}) 不一致，按显式 --arch=${ARCH_OVERRIDE} 打包" >&2
fi

if [ "$ARCH" = "x86_64" ]; then
  APPCAST_FILE="appcast-x86_64.json"
  DEFAULT_MIN_OS="13.0"
  [ -n "$APPCAST_URL" ] || APPCAST_URL="$X86_64_APPCAST_URL"
else
  APPCAST_FILE="appcast.json"
  DEFAULT_MIN_OS="15.0"
  [ -n "$APPCAST_URL" ] || APPCAST_URL="$ARM64_APPCAST_URL"
fi

VERSION="$VERSION_OVERRIDE"
[ -n "$VERSION" ] || VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST" 2>/dev/null || true)"
[ -n "$VERSION" ] || { echo "Error: 无法确定发布版本号" >&2; exit 1; }
BUILD_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST" 2>/dev/null || echo "$VERSION")"

MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST" 2>/dev/null || echo "$DEFAULT_MIN_OS")"
DMG_NAME="Trove-${VERSION}-${ARCH}.dmg"
DMG_PATH="$OUT/$DMG_NAME"
SHA_PATH="$DMG_PATH.sha256"
APPCAST_PATH="$OUT/$APPCAST_FILE"
CASK_OUT_PATH="$OUT/trove.rb"
DSYM_SRC="${APP}.dSYM"
DSYM_ARCHIVE_PATH="$OUT/Trove-${VERSION}-${ARCH}.dSYM.tar.zst"
STAGE_DIR="$OUT/.dmg_stage_$$"
RW_DMG_PATH="$OUT/.dmg_rw_$$.dmg"
MOUNT_DIR="$OUT/.dmg_mnt_$$"
APP_NOTARY_ZIP="$OUT/.app_notary_$$.zip"
ENT_TMP_DIR=""

mkdir -p "$OUT"
rm -rf "$STAGE_DIR" "$RW_DMG_PATH" "$MOUNT_DIR" "$APP_NOTARY_ZIP"

cleanup_release_tmp() {
  if [ -d "$MOUNT_DIR" ]; then
    hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || hdiutil detach "$MOUNT_DIR" -force -quiet 2>/dev/null || true
    rmdir "$MOUNT_DIR" 2>/dev/null || true
  fi
  rm -rf "$STAGE_DIR" "$RW_DMG_PATH" "$APP_NOTARY_ZIP" "${ENT_TMP_DIR:-}"
}
trap cleanup_release_tmp EXIT INT TERM

submit_notary() {
  _artifact="$1"
  if [ -n "${TROVE_NOTARY_PROFILE:-}" ]; then
    xcrun notarytool submit "$_artifact" --keychain-profile "$TROVE_NOTARY_PROFILE" --wait
  elif [ -n "${TROVE_APPLE_ID:-}" ] && [ -n "${TROVE_TEAM_ID:-}" ] && [ -n "${TROVE_APP_PASSWORD:-}" ]; then
    xcrun notarytool submit "$_artifact" --apple-id "$TROVE_APPLE_ID" --team-id "$TROVE_TEAM_ID" --password "$TROVE_APP_PASSWORD" --wait
  else
    echo "Error: 必须提供 TROVE_NOTARY_PROFILE，或同时提供 TROVE_APPLE_ID / TROVE_TEAM_ID / TROVE_APP_PASSWORD" >&2
    exit 1
  fi
}

generate_dmg_background_png() {
  _out_png="$1"
  command -v python3 >/dev/null 2>&1 || return 1
  python3 -X utf8 - "$_out_png" <<'PY'
import math, pathlib, struct, sys, zlib

out_path = pathlib.Path(sys.argv[1])
out_path.parent.mkdir(parents=True, exist_ok=True)
W, H = 660, 400

# Subtle frosted macOS light surface gradient + hairline top highlight + centered drag chevron
rows = bytearray()
cx, cy = W / 2.0, 195.0
for y in range(H):
    rows.append(0)  # PNG filter type 0 (None)
    t = y / max(1, H - 1)
    base_r = int(round(248 - 10 * t))
    base_g = int(round(249 - 9 * t))
    base_b = int(round(252 - 7 * t))
    for x in range(W):
        r, g, b = base_r, base_g, base_b
        # Soft radial vignette glow behind the two icon wells
        dx1 = (x - 175.0) / 115.0
        dy1 = (y - 195.0) / 115.0
        dx2 = (x - 485.0) / 115.0
        dy2 = (y - 195.0) / 115.0
        d_well = min(dx1 * dx1 + dy1 * dy1, dx2 * dx2 + dy2 * dy2)
        if d_well < 1.0:
            lift = (1.0 - d_well) ** 2 * 6.0
            r = min(255, int(r + lift))
            g = min(255, int(g + lift))
            b = min(255, int(b + lift))
        # Subtle right-pointing chevron arrow at (330, 195)
        ax, ay = x - cx, y - cy
        shaft = abs(ay) <= 2.2 and -24.0 <= ax <= 16.0
        head_top = abs((ay + (ax - 22.0))) <= 2.8 and 4.0 <= ax <= 22.0 and ay <= 0.5
        head_bot = abs((ay - (ax - 22.0))) <= 2.8 and 4.0 <= ax <= 22.0 and ay >= -0.5
        if shaft or head_top or head_bot:
            r, g, b = 152, 160, 174
        elif y == 0:
            r, g, b = 255, 255, 255
        rows.extend((r, g, b))

def chunk(tag: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

ihdr = struct.pack(">IIBBBBB", W, H, 8, 2, 0, 0, 0)
idat = zlib.compress(bytes(rows), 9)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")
out_path.write_bytes(png)
PY
}

can_style_dmg_with_finder() {
  if [ "$DMG_STYLE" = "headless" ]; then
    return 1
  fi
  command -v osascript >/dev/null 2>&1 || return 1
  if [ "$DMG_STYLE" = "auto" ]; then
    if [ "${CI:-}" = "true" ] || [ "${GITHUB_ACTIONS:-}" = "true" ]; then
      return 1
    fi
    pgrep -x WindowServer >/dev/null 2>&1 || return 1
    pgrep -x Finder >/dev/null 2>&1 || return 1
  fi
  return 0
}

apply_finder_dmg_layout() {
  _vol_name="$1"
  _has_bg="$2"
  _osascript_pid=""
  (
    if [ "$_has_bg" -eq 1 ]; then
      osascript <<APPLESCRIPT
tell application "Finder"
  tell disk "${_vol_name}"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 140, 860, 540}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 128
    set text size of viewOptions to 13
    try
      set background picture of viewOptions to file ".background:background.png"
    end try
    set position of item "Trove.app" of container window to {175, 195}
    set position of item "Applications" of container window to {485, 195}
    close
    open
    update without registering applications
    delay 1
    close
  end tell
end tell
APPLESCRIPT
    else
      osascript <<APPLESCRIPT
tell application "Finder"
  tell disk "${_vol_name}"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 140, 860, 540}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 128
    set text size of viewOptions to 13
    set position of item "Trove.app" of container window to {175, 195}
    set position of item "Applications" of container window to {485, 195}
    close
    open
    update without registering applications
    delay 1
    close
  end tell
end tell
APPLESCRIPT
    fi
  ) >/dev/null 2>&1 &
  _osascript_pid="$!"
  _waited=0
  while kill -0 "$_osascript_pid" 2>/dev/null; do
    if [ "$_waited" -ge 25 ]; then
      kill "$_osascript_pid" 2>/dev/null || true
      wait "$_osascript_pid" 2>/dev/null || true
      echo "==> [DMG][WARN] Finder AppleScript 布局超过 25s，已安全中止并回退标准压缩 DMG" >&2
      return 1
    fi
    sleep 1
    _waited=$((_waited + 1))
  done
  wait "$_osascript_pid"
}

create_release_dmg() {
  _vol_name="Trove ${VERSION}"
  _has_bg=0
  if generate_dmg_background_png "$STAGE_DIR/.background/background.png"; then
    _has_bg=1
  fi
  if [ -f "$APP/Contents/Resources/AppIcon.icns" ]; then
    cp "$APP/Contents/Resources/AppIcon.icns" "$STAGE_DIR/.VolumeIcon.icns"
  fi
  if command -v chflags >/dev/null 2>&1; then
    [ -d "$STAGE_DIR/.background" ] && chflags hidden "$STAGE_DIR/.background" 2>/dev/null || true
    [ -f "$STAGE_DIR/.VolumeIcon.icns" ] && chflags hidden "$STAGE_DIR/.VolumeIcon.icns" 2>/dev/null || true
  fi

  _bg_rel=""
  if [ "$_has_bg" -eq 1 ]; then
    _bg_rel=".background/background.png"
  fi
  if [ -f "$HERE/generate_dmg_ds_store.py" ] && command -v python3 >/dev/null 2>&1; then
    python3 -X utf8 "$HERE/generate_dmg_ds_store.py" \
      --out "$STAGE_DIR/.DS_Store" \
      --volume-name "$_vol_name" \
      --app-name "Trove.app" \
      --background-rel "$_bg_rel"
  fi

  rm -f "$DMG_PATH" "$RW_DMG_PATH"
  if [ "$DMG_STYLE" = "headless" ]; then
    echo "==> [DMG] Headless 确定性模式（--dmg-style=headless）：使用纯 Python .DS_Store 直接生成压缩 UDZO DMG（660×400，零 Finder 依赖）"
    hdiutil create -volname "$_vol_name" -srcfolder "$STAGE_DIR" -fs HFS+ -ov -format UDZO -imagekey zlib-level=9 "$DMG_PATH"
  elif [ -f "$STAGE_DIR/.DS_Store" ]; then
    echo "==> [DMG] 确定性精美布局模式（--dmg-style=${DMG_STYLE}）：使用纯 Python .DS_Store 构建 660×400 DMG（零 Finder/GUI 依赖）"
    if [ -f "$STAGE_DIR/.VolumeIcon.icns" ] && command -v SetFile >/dev/null 2>&1; then
      hdiutil create -volname "$_vol_name" -srcfolder "$STAGE_DIR" -fs HFS+ -ov -format UDRW "$RW_DMG_PATH" >/dev/null
      mkdir -p "$MOUNT_DIR"
      hdiutil attach -readwrite -noverify -noautoopen -mountpoint "$MOUNT_DIR" "$RW_DMG_PATH" >/dev/null
      SetFile -a C "$MOUNT_DIR" 2>/dev/null || true
      [ -d "$MOUNT_DIR/.background" ] && SetFile -a V "$MOUNT_DIR/.background" 2>/dev/null || true
      chmod -Rf go-w "$MOUNT_DIR" 2>/dev/null || true
      sync
      hdiutil detach "$MOUNT_DIR" -quiet || hdiutil detach "$MOUNT_DIR" -force -quiet
      rmdir "$MOUNT_DIR" 2>/dev/null || true
      hdiutil convert "$RW_DMG_PATH" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG_PATH" >/dev/null
      rm -f "$RW_DMG_PATH"
    else
      hdiutil create -volname "$_vol_name" -srcfolder "$STAGE_DIR" -fs HFS+ -ov -format UDZO -imagekey zlib-level=9 "$DMG_PATH"
    fi
  elif can_style_dmg_with_finder; then
    echo "==> [DMG] 使用 Finder 可视化窗口布局构建 DMG（660×400，含 Applications 软链与背景图）"
    hdiutil create -volname "$_vol_name" -srcfolder "$STAGE_DIR" -fs HFS+ -ov -format UDRW "$RW_DMG_PATH" >/dev/null
    mkdir -p "$MOUNT_DIR"
    hdiutil attach -readwrite -noverify -noautoopen -mountpoint "$MOUNT_DIR" "$RW_DMG_PATH" >/dev/null
    if [ -f "$MOUNT_DIR/.VolumeIcon.icns" ] && command -v SetFile >/dev/null 2>&1; then
      SetFile -a C "$MOUNT_DIR" 2>/dev/null || true
    fi
    if ! apply_finder_dmg_layout "$_vol_name" "$_has_bg"; then
      echo "==> [DMG][WARN] Finder 窗口布局未能完成，将保留基础目录结构继续压缩 DMG" >&2
    fi
    chmod -Rf go-w "$MOUNT_DIR" 2>/dev/null || true
    sync
    hdiutil detach "$MOUNT_DIR" -quiet || hdiutil detach "$MOUNT_DIR" -force -quiet
    rmdir "$MOUNT_DIR" 2>/dev/null || true
    hdiutil convert "$RW_DMG_PATH" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG_PATH" >/dev/null
    rm -f "$RW_DMG_PATH"
  else
    echo "==> [DMG] 基础回退：直接生成压缩 UDZO DMG（含 Trove.app + Applications 软链）"
    hdiutil create -volname "$_vol_name" -srcfolder "$STAGE_DIR" -ov -format UDZO -imagekey zlib-level=9 "$DMG_PATH"
  fi
}

SIGN_ENTITLEMENTS="$ENTITLEMENTS"
if [ "$USE_ICLOUD_PROFILE" -eq 1 ]; then
  ENT_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/trove-release-entitlements.XXXXXX")"
  SIGN_ENTITLEMENTS="$ENT_TMP_DIR/entitlements.icloud.plist"
  "$HERE/build_native_mac_app.sh" --render-icloud-entitlements "$TROVE_PROVISIONING_PROFILE" "$SIGN_ENTITLEMENTS"
fi

echo "==> [Release 2/7] 代码签名与 Hardened Runtime 校验（version=${VERSION}, build=${BUILD_VER}, arch=${ARCH}）"
if [ "$DRY_RUN" -eq 1 ]; then
  echo "[dry-run] 校验现有包体签名：codesign --verify --deep --strict \"$APP\""
  codesign --verify --deep --strict "$APP"
  if [ -f "$APP/Contents/Frameworks/libtrove_ffi.dylib" ]; then
    echo "[dry-run] 校验共享动态库签名：codesign --verify --strict \"$APP/Contents/Frameworks/libtrove_ffi.dylib\""
    codesign --verify --strict "$APP/Contents/Frameworks/libtrove_ffi.dylib"
    echo "[dry-run] 将由内向外先签共享动态库：codesign --force --timestamp --sign \"\${TROVE_CODESIGN_IDENTITY}\" \"$APP/Contents/Frameworks/libtrove_ffi.dylib\""
  fi
  if [ -x "$APP/Contents/MacOS/trove" ]; then
    echo "[dry-run] 校验内置伴生 CLI 签名：codesign --verify --strict \"$APP/Contents/MacOS/trove\""
    codesign --verify --strict "$APP/Contents/MacOS/trove"
    echo "[dry-run] 将由内向外先签伴生 CLI：codesign --force --options runtime --timestamp --entitlements \"$BASE_ENTITLEMENTS\" --sign \"\${TROVE_CODESIGN_IDENTITY}\" \"$APP/Contents/MacOS/trove\""
  fi
  if [ "$USE_ICLOUD_PROFILE" -eq 1 ]; then
    echo "[dry-run] 已检测到 TROVE_PROVISIONING_PROFILE=${TROVE_PROVISIONING_PROFILE}，已预演渲染无宏 entitlements：${SIGN_ENTITLEMENTS}"
  fi
  echo "[dry-run] 将执行：codesign --force --options runtime --timestamp --entitlements \"$SIGN_ENTITLEMENTS\" --sign \"\${TROVE_CODESIGN_IDENTITY}\" \"$APP\""
elif [ "$ADHOC" -eq 1 ]; then
  echo "[adhoc] 社区自签名（由内向外 Ad-hoc 签名并严格校验）：$APP"
  xattr -cr "$APP" 2>/dev/null || true
  if [ -f "$APP/Contents/Frameworks/libtrove_ffi.dylib" ]; then
    codesign --force --sign - "$APP/Contents/Frameworks/libtrove_ffi.dylib"
  fi
  if [ -x "$APP/Contents/MacOS/trove" ]; then
    codesign --force --sign - "$APP/Contents/MacOS/trove"
  fi
  codesign --force --sign - "$APP"
  codesign --verify --deep --strict "$APP"
  if [ -f "$APP/Contents/Frameworks/libtrove_ffi.dylib" ]; then
    codesign --verify --strict "$APP/Contents/Frameworks/libtrove_ffi.dylib"
  fi
  if [ -x "$APP/Contents/MacOS/trove" ]; then
    codesign --verify --strict "$APP/Contents/MacOS/trove"
  fi
else
  [ -n "${TROVE_CODESIGN_IDENTITY:-}" ] || { echo "Error: 正式发布必须设置环境变量 TROVE_CODESIGN_IDENTITY（或使用 --adhoc / --dry-run）" >&2; exit 1; }
  if [ "$USE_ICLOUD_PROFILE" -eq 1 ]; then
    "$HERE/build_native_mac_app.sh" --apply-icloud-profile "$APP" "$TROVE_PROVISIONING_PROFILE"
  fi
  xattr -cr "$APP" 2>/dev/null || true
  if [ -f "$APP/Contents/Frameworks/libtrove_ffi.dylib" ]; then
    codesign --force --timestamp --sign "$TROVE_CODESIGN_IDENTITY" "$APP/Contents/Frameworks/libtrove_ffi.dylib"
  fi
  if [ -x "$APP/Contents/MacOS/trove" ]; then
    codesign --force --options runtime --timestamp --entitlements "$BASE_ENTITLEMENTS" --sign "$TROVE_CODESIGN_IDENTITY" "$APP/Contents/MacOS/trove"
  fi
  codesign --force --options runtime --timestamp --entitlements "$SIGN_ENTITLEMENTS" --sign "$TROVE_CODESIGN_IDENTITY" "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"
  if [ -f "$APP/Contents/Frameworks/libtrove_ffi.dylib" ]; then
    codesign --verify --strict --verbose=2 "$APP/Contents/Frameworks/libtrove_ffi.dylib"
  fi
  if [ -x "$APP/Contents/MacOS/trove" ]; then
    codesign --verify --strict --verbose=2 "$APP/Contents/MacOS/trove"
  fi
fi

echo "==> [Release 3/7] 先行公证并装订 .app（保障离线 Mac 首次打开通过 Gatekeeper）"
if [ "$DRY_RUN" -eq 1 ]; then
  echo "[dry-run] 将执行：ditto -c -k --keepParent \"$APP\" \"$APP_NOTARY_ZIP\""
  echo "[dry-run] 将执行：xcrun notarytool submit \"$APP_NOTARY_ZIP\" --keychain-profile \"\${TROVE_NOTARY_PROFILE}\" --wait"
  echo "[dry-run] 将执行：xcrun stapler staple \"$APP\" && xcrun stapler validate \"$APP\""
  echo "[dry-run] 将执行：spctl --assess --type execute --context context:primary-signature -v \"$APP\""
elif [ "$ADHOC" -eq 1 ]; then
  echo "[adhoc] 跳过 .app Apple 公证（notarytool）、staple 与 Gatekeeper 校验（社区自签名构建）"
else
  rm -f "$APP_NOTARY_ZIP"
  ditto -c -k --keepParent "$APP" "$APP_NOTARY_ZIP"
  submit_notary "$APP_NOTARY_ZIP"
  rm -f "$APP_NOTARY_ZIP"
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  spctl --assess --type execute --context context:primary-signature -v "$APP"
fi

echo "==> [Release 4/7] 准备标准化 DMG 暂存目录（含已装订 Trove.app 与 Applications 软链）并生成 DMG"
mkdir -p "$STAGE_DIR"
if [ "$DRY_RUN" -eq 1 ]; then
  ln -s "$APP" "$STAGE_DIR/Trove.app"
else
  ditto "$APP" "$STAGE_DIR/Trove.app"
fi
ln -s /Applications "$STAGE_DIR/Applications"
[ -L "$STAGE_DIR/Applications" ] || { echo "Error: Applications 软链创建失败" >&2; exit 1; }

if [ "$DRY_RUN" -eq 1 ]; then
  if generate_dmg_background_png "$STAGE_DIR/.background/background.png"; then
    echo "[dry-run] 已验证 DMG 背景图渲染：.background/background.png ($(stat -f%z "$STAGE_DIR/.background/background.png") bytes)"
  fi
  if [ -f "$HERE/generate_dmg_ds_store.py" ] && command -v python3 >/dev/null 2>&1; then
    python3 -X utf8 "$HERE/generate_dmg_ds_store.py" \
      --out "$STAGE_DIR/.DS_Store" \
      --volume-name "Trove ${VERSION}" \
      --app-name "Trove.app" \
      --background-rel ".background/background.png"
    echo "[dry-run] 已验证确定性 .DS_Store 生成：$(stat -f%z "$STAGE_DIR/.DS_Store") bytes"
  fi
  echo "[dry-run] 已验证暂存结构：Trove.app + Applications -> /Applications（--dmg-style=${DMG_STYLE}）"
  echo "[dry-run] 将执行：create_release_dmg -> \"$DMG_PATH\""
  ARTIFACT_FOR_HASH="$APP/Contents/MacOS/TroveNative"
elif [ "$ADHOC" -eq 1 ]; then
  create_release_dmg
  hdiutil verify "$DMG_PATH"
  ARTIFACT_FOR_HASH="$DMG_PATH"
else
  create_release_dmg
  codesign --force --timestamp --sign "$TROVE_CODESIGN_IDENTITY" "$DMG_PATH"
  codesign --verify --verbose=2 "$DMG_PATH"
  ARTIFACT_FOR_HASH="$DMG_PATH"
fi

echo "==> [Release 5/7] 公证并装订 DMG 与 Gatekeeper 校验"
if [ "$DRY_RUN" -eq 1 ]; then
  echo "[dry-run] 将执行：xcrun notarytool submit \"$DMG_PATH\" --keychain-profile \"\${TROVE_NOTARY_PROFILE}\" --wait"
  echo "[dry-run] 将执行：xcrun stapler staple \"$DMG_PATH\" && xcrun stapler validate \"$DMG_PATH\""
  echo "[dry-run] 将执行：spctl --assess --type open --context context:primary-signature -v \"$DMG_PATH\""
elif [ "$ADHOC" -eq 1 ]; then
  echo "[adhoc] 跳过 DMG Apple 公证（notarytool）、staple 与 Gatekeeper 校验（社区自签名 DMG）"
else
  submit_notary "$DMG_PATH"
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
  # Fail-closed Gatekeeper verification on Developer ID signed + notarized DMG
  spctl --assess --type open --context context:primary-signature -v "$DMG_PATH"
fi

echo "==> [Release 6/7] 计算最终（staple 后）产物字节数、SHA-256 与可选 dSYM 归档"
ARTIFACT_BYTES="$(stat -f%z "$ARTIFACT_FOR_HASH")"
ARTIFACT_SHA256="$(shasum -a 256 "$ARTIFACT_FOR_HASH" | awk '{print $1}' | tr 'A-F' 'a-f')"
if [ -d "$DSYM_SRC" ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] 已发现符号表：${DSYM_SRC}（正式发布将归档为 ${DSYM_ARCHIVE_PATH}）"
  elif [ -f "$DSYM_ARCHIVE_PATH" ] && [ -f "${DSYM_ARCHIVE_PATH}.sha256" ]; then
    echo "==> [dSYM] 复用已归档符号表：${DSYM_ARCHIVE_PATH} ($(du -sh "$DSYM_ARCHIVE_PATH" | awk '{print $1}'))"
  elif command -v zstd >/dev/null 2>&1; then
    tar -C "$(dirname "$DSYM_SRC")" -cf - "$(basename "$DSYM_SRC")" | zstd -T0 -19 -f -o "$DSYM_ARCHIVE_PATH"
    _dsym_sha="$(shasum -a 256 "$DSYM_ARCHIVE_PATH" | awk '{print $1}' | tr 'A-F' 'a-f')"
    printf '%s  %s\n' "$_dsym_sha" "$(basename "$DSYM_ARCHIVE_PATH")" > "${DSYM_ARCHIVE_PATH}.sha256"
    echo "==> [dSYM] 已归档符号表：$DSYM_ARCHIVE_PATH ($(du -sh "$DSYM_ARCHIVE_PATH" | awk '{print $1}'))"
  else
    echo "==> [dSYM][WARN] 未检测到 zstd，跳过 .dSYM.tar.zst 归档（可由 CI 或 brew install zstd 生成）" >&2
  fi
fi

echo "==> [Release 7/7] 写入 SHA-256、签名规范化 appcast v2 载荷与 Homebrew Cask"
printf '%s  %s\n' "$ARTIFACT_SHA256" "$DMG_NAME" > "$SHA_PATH"

PUB_DATE="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
DOWNLOAD_URL="${DOWNLOAD_BASE_URL%/}/v${VERSION}/${DMG_NAME}"

SIGNATURE=""
SIGN_ALG=""
if [ -n "${TROVE_APPCAST_SIGN_KEY:-}" ]; then
  [ -f "$TROVE_APPCAST_SIGN_KEY" ] || { echo "Error: TROVE_APPCAST_SIGN_KEY 文件不存在：$TROVE_APPCAST_SIGN_KEY" >&2; exit 1; }
  command -v openssl >/dev/null 2>&1 || { echo "Error: 签名 appcast.json 需要 openssl" >&2; exit 1; }
  # Canonical v2 payload (UTF-8, LF, NO trailing newline):
  #   trove-appcast-v2\n<version>\n<download_url>\n<sha256_lower>\n<min_macos>
  SIGNATURE="$(printf 'trove-appcast-v2\n%s\n%s\n%s\n%s' "$VERSION" "$DOWNLOAD_URL" "$ARTIFACT_SHA256" "$MIN_OS" \
    | openssl dgst -sha256 -sign "$TROVE_APPCAST_SIGN_KEY" | openssl base64 -A)"
  SIGN_ALG="v2-sha256-pem-base64"

  # Cryptographic loopback self-check: verify the produced signature against the public key(s)
  # embedded in Info.plist (`TroveUpdatePublicKeys` / `TroveUpdatePublicKey`) so a mismatched keypair fails closed.
  python3 -X utf8 - "$PLIST" "$VERSION" "$DOWNLOAD_URL" "$ARTIFACT_SHA256" "$MIN_OS" "$SIGNATURE" "$DRY_RUN" "$ADHOC" <<'PY'
import base64, pathlib, plistlib, subprocess, sys, tempfile

plist_path, ver, url, sha, min_os, sig_b64, dry_run, adhoc = sys.argv[1:9]
doc = plistlib.loads(pathlib.Path(plist_path).read_bytes())

keys: list[str] = []
raw_arr = doc.get("TroveUpdatePublicKeys")
if isinstance(raw_arr, list):
    for item in raw_arr:
        if isinstance(item, str) and item.strip() and item.strip() not in keys:
            keys.append(item.strip())
raw_single = doc.get("TroveUpdatePublicKey")
if isinstance(raw_single, str) and raw_single.strip() and raw_single.strip() not in keys:
    keys.append(raw_single.strip())

if not keys:
    if dry_run == "0" and adhoc == "0":
        sys.exit("Error: 正式发布启用了 TROVE_APPCAST_SIGN_KEY，但 Info.plist 未嵌入任何 TroveUpdatePublicKey(s)，拒绝签发无法验签的 appcast")
    print("==> [Appcast][WARN] Info.plist 未嵌入公钥，跳过反向回环验签（仅允许 dry-run/adhoc）", file=sys.stderr)
    sys.exit(0)

payload = f"trove-appcast-v2\n{ver}\n{url}\n{sha}\n{min_os}".encode("utf-8")
sig_bytes = base64.b64decode(sig_b64)

with tempfile.TemporaryDirectory(prefix="trove-appcast-verify-") as td:
    td_path = pathlib.Path(td)
    payload_file = td_path / "payload.txt"
    sig_file = td_path / "sig.bin"
    payload_file.write_bytes(payload)
    sig_file.write_bytes(sig_bytes)

    matched_idx = None
    last_err = ""
    for idx, pem in enumerate(keys, start=1):
        pem_text = pem if pem.endswith("\n") else (pem + "\n")
        pub_file = td_path / f"pub_{idx}.pem"
        pub_file.write_text(pem_text, encoding="utf-8")
        p = subprocess.run(
            ["openssl", "dgst", "-sha256", "-verify", str(pub_file), "-signature", str(sig_file), str(payload_file)],
            capture_output=True,
            text=True,
        )
        if p.returncode == 0:
            matched_idx = idx
            break
        last_err = (p.stderr or p.stdout or "").strip()

    if matched_idx is None:
        sys.exit(
            f"Error: Appcast v2 公私钥反向回环验签失败！已尝试 Info.plist 全部 {len(keys)} 枚预置公钥均未通过（{last_err}）"
        )
    print(f"==> [Appcast] 公私钥反向回环验签通过（匹配 Info.plist 预置公钥 #{matched_idx} / 共 {len(keys)} 枚）")
PY
fi

python3 -X utf8 - "$APPCAST_PATH" "$VERSION" "$BUILD_VER" "$ARCH" "$MIN_OS" "$DOWNLOAD_URL" \
  "$RELEASE_NOTES_URL" "$ARTIFACT_BYTES" "$ARTIFACT_SHA256" "$PUB_DATE" \
  "$SIGNATURE" "$SIGN_ALG" "$DRY_RUN" "$ADHOC" <<'PY'
import json, sys
from pathlib import Path
out, ver, build_ver, arch, min_os, url, notes, blen, sha, pub, sig, alg, dry, adhoc = sys.argv[1:15]
latest = {
    "version": ver,
    "build": build_ver,
    "pubDate": pub,
    "minimumSystemVersion": min_os,
    "arch": arch,
    "url": url,
    "releaseNotesUrl": notes,
    "length": int(blen),
    "sha256": sha,
    "signature": sig or None,
    "signatureAlgorithm": alg or None,
    "dryRun": dry == "1",
}
if adhoc == "1":
    latest["adhoc"] = True
payload = {
    "schemaVersion": 2,
    "app": "Trove",
    "bundleId": "com.trove.native",
    "latest": latest,
}
Path(out).write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
PY

if [ -f "$HERE/trove.rb" ]; then
  _arm_livecheck="$ARM64_APPCAST_URL"
  _x86_livecheck="$X86_64_APPCAST_URL"
  if [ "$ARCH" = "x86_64" ]; then
    _x86_livecheck="$APPCAST_URL"
  else
    _arm_livecheck="$APPCAST_URL"
  fi
  render_homebrew_cask "$CASK_OUT_PATH" "$VERSION" "$ARCH" "$ARTIFACT_SHA256" \
    "$DOWNLOAD_BASE_URL" "$RELEASE_NOTES_URL" "$ARM64_SHA256" "$X86_64_SHA256" \
    "$_arm_livecheck" "$_x86_livecheck" "$UPDATE_CASK"
fi

echo "==> 发布产物就绪："
echo "    SHA-256: $SHA_PATH ($ARTIFACT_SHA256)"
echo "    Appcast: $APPCAST_PATH"
[ -f "$CASK_OUT_PATH" ] && echo "    Cask:    $CASK_OUT_PATH"
[ -f "$DSYM_ARCHIVE_PATH" ] && echo "    dSYM:    $DSYM_ARCHIVE_PATH"
if [ "$DRY_RUN" -eq 0 ]; then
  echo "    DMG:     $DMG_PATH"
  if [ "$ADHOC" -eq 1 ]; then
    echo "    [adhoc 社区自签名 DMG 构建完成并通过 hdiutil verify；跳过 Apple 公证]"
  fi
else
  echo "    [dry-run 完成：未实际写入 DMG / 未上传公证，全部本地前置校验通过]"
fi
