#!/bin/sh
# ============================================================
#  构建纯原生 macOS App：dist/TroveNative.app（及可选验证产物 TroveVerify）
#  Rust (libtrove_ffi.a) + Swift (AppKit/SwiftUI/Metal/ImageIO)
# ============================================================
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
BUNDLE_HELPERS="$ROOT/tools/build_lib/bundle_helpers.py"
L10N_BUILD_DIR="$ROOT/native/TroveMac/.build/lproj"
INFO_PLIST_TEMPLATE="$ROOT/native/TroveMac/Resources/Info.plist.template"
OUT="$ROOT/dist"
BUILD_APP=1
BUILD_VERIFY=0
FAST_VERIFY=0
DEV_APP=0
DEV_FFI=0
INCREMENTAL_OPT=0
NO_INCREMENTAL="${TROVE_NO_INCREMENTAL:-0}"
BUILD_JOBS_OVERRIDE="${TROVE_BUILD_JOBS:-}"
RELEASE_WMO_THREADS="${TROVE_RELEASE_WMO_THREADS:-1}"
SKIP_RUST=0
SKIP_SIGN=0
REPACK_ICONS=0
OUT_SET=0
ICON_VARIANT="f1"
ARCH_OVERRIDE="${TROVE_ARCH:-}"
MIN_OS_OVERRIDE="${TROVE_MIN_OS:-}"
LEGACY_INTEL=0
SHARED_FFI_DYLIB="${TROVE_SHARED_FFI_DYLIB:-auto}"
USE_SHARED_FFI_DYLIB=0
USE_THIN_CLI=0
APPLY_ICLOUD_APP=""
APPLY_ICLOUD_PROFILE=""
RENDER_ICLOUD_PROFILE=""
RENDER_ICLOUD_OUT=""

# 正式构建记录应用体积，超过 25.0 MiB 时提示。
WARN_SIZE_KB=25600

usage() {
  echo "Usage: $0 [--dev-app] [--dev-ffi] [--with-verify | --verify-only | --repack-icons] [--fast-verify] [--no-incremental] [--jobs N] [--skip-rust] [--skip-sign] [--shared-ffi-dylib | --static-ffi] [--arch arm64|x86_64] [--min-os VER] [--legacy-intel] [--icon-variant f1|f3] [OUT_DIR]"
  echo "       $0 --apply-icloud-profile <APP> <PROFILE>"
  echo "       $0 --render-icloud-entitlements <PROFILE> <OUT_PLIST>"
}

apply_icloud_profile_to_app() {
  _tapp="$1"
  _prof="$2"
  _tplist="$_tapp/Contents/Info.plist"
  [ -f "$_prof" ] || { echo "Error: TROVE_PROVISIONING_PROFILE 文件不存在：$_prof" >&2; exit 1; }
  [ -f "$_tplist" ] || { echo "Error: 缺少 Info.plist：$_tplist" >&2; exit 1; }
  if command -v security >/dev/null 2>&1; then
    security cms -D -i "$_prof" >/dev/null
  fi
  cp "$_prof" "$_tapp/Contents/embedded.provisionprofile"
  for _cmd in \
    "Add :NSUbiquitousContainers dict" \
    "Add :NSUbiquitousContainers:iCloud.com.trove.native dict" \
    "Add :NSUbiquitousContainers:iCloud.com.trove.native:NSUbiquitousContainerIsDocumentScopePublic bool true" \
    "Add :NSUbiquitousContainers:iCloud.com.trove.native:NSUbiquitousContainerName string Trove" \
    "Add :NSUbiquitousContainers:iCloud.com.trove.native:NSUbiquitousContainerSupportedFolderLevels string Any"
  do
    /usr/libexec/PlistBuddy -c "$_cmd" "$_tplist" 2>/dev/null || true
  done
  plutil -lint "$_tplist" >/dev/null
}

render_icloud_entitlements() {
  _prof="$1"
  _out_plist="$2"
  _tpl="$ROOT/tools/entitlements.icloud.plist"
  [ -f "$_tpl" ] || { echo "Error: 缺少 iCloud entitlements 模板：$_tpl" >&2; exit 1; }
  plutil -lint "$_tpl" >/dev/null
  [ -n "$_out_plist" ] || { echo "Error: 缺少渲染输出路径" >&2; exit 1; }
  command -v python3 >/dev/null 2>&1 || { echo "Error: 渲染 iCloud entitlements 需要 python3" >&2; exit 1; }
  python3 -X utf8 "$BUNDLE_HELPERS" render-icloud-entitlements \
    --template "$_tpl" \
    --profile "$_prof" \
    --out "$_out_plist" \
    --team-id "${TROVE_TEAM_ID:-}"
  plutil -lint "$_out_plist" >/dev/null
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dev-app) DEV_APP=1; BUILD_APP=1 ;;
    --dev-ffi) DEV_FFI=1 ;;
    --no-incremental) NO_INCREMENTAL=1 ;;
    --incremental-opt) INCREMENTAL_OPT=1 ;;
    --jobs)
      shift; [ "$#" -gt 0 ] || { echo "Missing value for --jobs (expected positive integer)" >&2; exit 2; }
      BUILD_JOBS_OVERRIDE="$1" ;;
    --jobs=*) BUILD_JOBS_OVERRIDE="${1#--jobs=}" ;;
    --with-verify) BUILD_APP=1; BUILD_VERIFY=1 ;;
    --verify-only) BUILD_APP=0; BUILD_VERIFY=1 ;;
    --fast-verify) FAST_VERIFY=1 ;;
    --skip-rust) SKIP_RUST=1 ;;
    --skip-sign) SKIP_SIGN=1 ;;
    --shared-ffi-dylib) SHARED_FFI_DYLIB="1" ;;
    --static-ffi) SHARED_FFI_DYLIB="0" ;;
    --repack-icons) BUILD_APP=1; REPACK_ICONS=1 ;;
    --arch)
      shift; [ "$#" -gt 0 ] || { echo "Missing value for --arch (expected: arm64 or x86_64)" >&2; exit 2; }
      ARCH_OVERRIDE="$1" ;;
    --arch=*) ARCH_OVERRIDE="${1#--arch=}" ;;
    --min-os)
      shift; [ "$#" -gt 0 ] || { echo "Missing value for --min-os (e.g. 15.0 or 13.0)" >&2; exit 2; }
      MIN_OS_OVERRIDE="$1" ;;
    --min-os=*) MIN_OS_OVERRIDE="${1#--min-os=}" ;;
    --legacy-intel)
      LEGACY_INTEL=1
      ARCH_OVERRIDE="x86_64"
      [ -n "$MIN_OS_OVERRIDE" ] || MIN_OS_OVERRIDE="13.0" ;;
    --apply-icloud-profile)
      [ "$#" -ge 3 ] || { usage >&2; exit 2; }
      APPLY_ICLOUD_APP="$2"; APPLY_ICLOUD_PROFILE="$3"; shift 2 ;;
    --render-icloud-entitlements)
      [ "$#" -ge 3 ] || { usage >&2; exit 2; }
      RENDER_ICLOUD_PROFILE="$2"; RENDER_ICLOUD_OUT="$3"; shift 2 ;;
    --icon-variant)
      shift; [ "$#" -gt 0 ] || { echo "Missing value for --icon-variant (expected: f1 or f3)" >&2; exit 2; }
      ICON_VARIANT="$1" ;;
    --icon-variant=*) ICON_VARIANT="${1#--icon-variant=}" ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      [ "$OUT_SET" -eq 0 ] || { echo "Unexpected extra argument: $1" >&2; exit 2; }
      OUT="$1"; OUT_SET=1 ;;
  esac
  shift
done

if [ -n "$APPLY_ICLOUD_APP" ]; then
  apply_icloud_profile_to_app "$APPLY_ICLOUD_APP" "$APPLY_ICLOUD_PROFILE"
  exit 0
fi

if [ -n "$RENDER_ICLOUD_OUT" ]; then
  render_icloud_entitlements "$RENDER_ICLOUD_PROFILE" "$RENDER_ICLOUD_OUT"
  exit 0
fi

if [ "$DEV_APP" -eq 1 ] && [ "$LEGACY_INTEL" -eq 1 ]; then
  echo "Error: --dev-app 禁止与 --legacy-intel 同时使用" >&2
  exit 2
fi
if [ "$DEV_FFI" -eq 1 ] && [ "$LEGACY_INTEL" -eq 1 ]; then
  echo "Error: --dev-ffi 禁止与 --legacy-intel 同时使用" >&2
  exit 2
fi
if [ "$DEV_APP" -eq 1 ] && [ "$REPACK_ICONS" -eq 1 ]; then
  echo "Error: --dev-app 不能与 --repack-icons 同时使用" >&2
  exit 2
fi
if [ "$DEV_FFI" -eq 1 ] && [ "$BUILD_APP" -eq 1 ] && [ "$DEV_APP" -eq 0 ]; then
  echo "Error: --dev-ffi 仅允许与 --dev-app 或 --verify-only 搭配使用，严禁混入生产 TroveNative.app" >&2
  exit 2
fi

if [ -n "$BUILD_JOBS_OVERRIDE" ]; then
  BUILD_JOBS="$BUILD_JOBS_OVERRIDE"
else
  _hw_ncpu="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
  _hw_mem="$(sysctl -n hw.memsize 2>/dev/null || echo 0)"
  BUILD_JOBS="$_hw_ncpu"
  if [ "$_hw_mem" -gt 0 ] && [ "$_hw_mem" -le 17179869184 ] && [ "$BUILD_JOBS" -gt 6 ]; then
    BUILD_JOBS=6
  fi
fi
case "$BUILD_JOBS" in
  *[!0-9]*|""|0) echo "Invalid --jobs / TROVE_BUILD_JOBS: $BUILD_JOBS (expected positive integer)" >&2; exit 2 ;;
esac
case "$RELEASE_WMO_THREADS" in
  *[!0-9]*|""|0) echo "Invalid TROVE_RELEASE_WMO_THREADS: $RELEASE_WMO_THREADS (expected positive integer)" >&2; exit 2 ;;
esac

case "$ICON_VARIANT" in
  f1|f3) ;;
  *) echo "Invalid --icon-variant: $ICON_VARIANT (expected: f1 or f3)" >&2; exit 2 ;;
esac

HOST_ARCH="$(uname -m)"
ARCH="${ARCH_OVERRIDE:-$HOST_ARCH}"
case "$ARCH" in
  arm64|x86_64) ;;
  *) echo "Invalid --arch: $ARCH (expected: arm64 or x86_64)" >&2; exit 2 ;;
esac

if [ -n "$MIN_OS_OVERRIDE" ]; then
  MIN_OS="$MIN_OS_OVERRIDE"
elif [ "$ARCH" = "x86_64" ]; then
  MIN_OS="13.0"
else
  MIN_OS="15.0"
fi
case "$MIN_OS" in
  *[!0-9.]*|""|.*|*.)
    echo "Invalid --min-os: $MIN_OS (expected numeric macOS version, e.g. 15.0 or 13.0)" >&2; exit 2 ;;
esac
MIN_OS_MAJOR="${MIN_OS%%.*}"

if [ "$LEGACY_INTEL" -eq 1 ] && [ "$OUT_SET" -eq 0 ]; then
  OUT="$ROOT/dist/x86_64"
fi

RUST_PROFILE="release"
if [ "$DEV_FFI" -eq 1 ]; then
  RUST_PROFILE="dev-ffi"
fi
CARGO_TARGET_ROOT="${CARGO_TARGET_DIR:-$ROOT/trove-rs/target}"

# Per-arch build directories so arm64 (default host 15.0) and x86_64 never clobber each other
if [ "$ARCH" = "$HOST_ARCH" ] && [ "$ARCH" = "arm64" ] && [ "$MIN_OS" = "15.0" ]; then
  RUST_TRIPLE=""
  RUST_TARGET_DIR="$CARGO_TARGET_ROOT/$RUST_PROFILE"
  BUILD_REL="$ROOT/native/TroveMac/.build/release"
elif [ "$ARCH" = "x86_64" ]; then
  RUST_TRIPLE="x86_64-apple-darwin"
  RUST_TARGET_DIR="$CARGO_TARGET_ROOT/x86_64-apple-darwin/$RUST_PROFILE"
  BUILD_REL="$ROOT/native/TroveMac/.build/release-x86_64"
else
  RUST_TRIPLE="aarch64-apple-darwin"
  RUST_TARGET_DIR="$CARGO_TARGET_ROOT/aarch64-apple-darwin/$RUST_PROFILE"
  BUILD_REL="$ROOT/native/TroveMac/.build/release-arm64"
fi

if [ "$DEV_APP" -eq 1 ]; then
  APP="$OUT/TroveNative-Dev.app"
  BIN_PATH="$BUILD_REL/TroveNative-Dev"
else
  APP="$OUT/TroveNative.app"
  BIN_PATH="$BUILD_REL/TroveNative"
fi
VERIFY_BIN="$BUILD_REL/TroveVerify"
VERIFY_CLI_BIN="$BUILD_REL/trove"
INC_ROOT="$ROOT/native/TroveMac/.build/inc"
ASSET_CACHE_DIR="$ROOT/native/TroveMac/.build/cache"
CLI_REL_BIN="$RUST_TARGET_DIR/trove"
FFI_LIB_PATH="$RUST_TARGET_DIR/libtrove_ffi.a"
FFI_DYLIB_PATH="$RUST_TARGET_DIR/libtrove_ffi.dylib"
FFI_STATIC_LINK_DIR="$BUILD_REL/.ffi_static_link"
FFI_DYLIB_LINK_DIR="$BUILD_REL/.ffi_dylib_link"
SRC_PROD="$ROOT/native/TroveMac/Sources/TroveNative"
SRC_VERIFY="$ROOT/native/TroveMac/Verify"
export PATH="$HOME/.cargo/bin:$PATH"

prepare_ffi_link_dirs() {
  if [ -f "$FFI_LIB_PATH" ]; then
    mkdir -p "$FFI_STATIC_LINK_DIR"
    ln -sfn "$FFI_LIB_PATH" "$FFI_STATIC_LINK_DIR/libtrove_ffi.a"
  else
    rm -rf "$FFI_STATIC_LINK_DIR"
  fi
  if [ "$USE_SHARED_FFI_DYLIB" -eq 1 ] && [ -f "$FFI_DYLIB_PATH" ]; then
    _dst_dylib="$FFI_DYLIB_LINK_DIR/libtrove_ffi.dylib"
    _stamp_file="$FFI_DYLIB_LINK_DIR/.source.sha256"
    _src_sha="$(shasum -a 256 "$FFI_DYLIB_PATH" | awk '{print $1}')"
    _cur_sha=""
    if [ -f "$_stamp_file" ]; then
      _cur_sha="$(cat "$_stamp_file" 2>/dev/null || true)"
    fi
    _need_refresh=0
    if [ ! -f "$_dst_dylib" ] || [ "$_cur_sha" != "$_src_sha" ]; then
      _need_refresh=1
    elif ! codesign --verify "$_dst_dylib" >/dev/null 2>&1; then
      _need_refresh=1
    fi
    if [ "$_need_refresh" -eq 1 ]; then
      mkdir -p "$FFI_DYLIB_LINK_DIR"
      _tmp_dylib="$FFI_DYLIB_LINK_DIR/.libtrove_ffi.dylib.tmp.$$"
      cp "$FFI_DYLIB_PATH" "$_tmp_dylib"
      chmod u+w "$_tmp_dylib"
      install_name_tool -id "@rpath/libtrove_ffi.dylib" "$_tmp_dylib"
      codesign --force --sign - "$_tmp_dylib" >/dev/null 2>&1
      chmod 755 "$_tmp_dylib"
      mv -f "$_tmp_dylib" "$_dst_dylib"
      printf '%s\n' "$_src_sha" > "$_stamp_file"
    fi
  else
    rm -rf "$FFI_DYLIB_LINK_DIR"
  fi
}

dylib_has_cli_entry() {
  [ -f "$1" ] || return 1
  command -v nm >/dev/null 2>&1 || return 1
  nm -gU "$1" 2>/dev/null | grep -Eq '(^|[[:space:]])_?trove_cli_run$'
}

sync_if_changed() {
  if [ ! -f "$2" ] || ! cmp -s "$1" "$2"; then
    mkdir -p "$(dirname "$2")"
    cp "$1" "$2"
  fi
}

read_cargo_workspace_version() {
  [ -f "$1" ] || return 0
  awk '
    /^\[workspace\.package\][[:space:]]*$/ { in_ws=1; next }
    /^\[/ { in_ws=0 }
    in_ws && /^[[:space:]]*version[[:space:]]*=[[:space:]]*"[^"]+"/ {
      sub(/^[^"]*"/, ""); sub(/".*$/, ""); print; exit
    }
  ' "$1"
}

SDK_PATH="$(xcrun --show-sdk-path)"
SDK_VER="$(xcrun --show-sdk-version 2>/dev/null || echo '15.0')"
SDK_MAJOR="${SDK_VER%%.*}"
case "$SDK_MAJOR" in
  *[!0-9]*|"") SDK_MAJOR=15 ;;
esac

check_rust_symbol_floor() {
  if [ "$MIN_OS_MAJOR" -ge 15 ]; then
    return 0
  fi
  command -v nm >/dev/null 2>&1 || return 0
  _forbidden_re='ISOGainMap|EncodeRequest|EncodeToISOHDR|EncodeToISOGainmap|DecodeRequest|DecodeToHDR|sqlite3_is_interrupted|sqlite3_set_clientdata|sqlite3_get_clientdata|sqlite3_set_errmsg'
  for _bin in "$@"; do
    [ -f "$_bin" ] || continue
    _hits="$(nm -u "$_bin" 2>/dev/null | grep -E "$_forbidden_re" || true)"
    if [ -n "$_hits" ]; then
      echo "Error: $_bin 包含高于 macOS ${MIN_OS} 基线的强链接符号：" >&2
      printf '%s\n' "$_hits" | head -n 20 >&2
      return 1
    fi
  done
  echo "==> [Rust] macOS ${MIN_OS} 符号地板校验通过（0 个 macOS 14/15 ImageIO 或 SQLite 3.41+ 强符号）"
}

SWIFT_SYS_LIBS="sqlite3 iconv compression"
SWIFT_FRAMEWORKS="AppKit SwiftUI Metal MetalKit ImageIO QuickLookUI QuickLookThumbnailing AVFoundation AVKit QuartzCore CoreGraphics CoreImage CoreVideo CoreText UniformTypeIdentifiers Security CoreFoundation Vision Accelerate CoreServices CoreML PDFKit SceneKit ModelIO WebKit Speech SoundAnalysis LocalAuthentication ServiceManagement Photos CoreSpotlight Carbon NetFS"

compile_swift_incremental() {
  _inc_out="$1"
  _inc_mode="$2"
  _inc_mod="$3"
  _inc_opt="$4"
  _inc_rpath="$5"
  _inc_extra_define="$6"
  shift 6

  _link_mode="static"
  _ffi_link_dir="$FFI_STATIC_LINK_DIR"
  _ffi_lib_file="$FFI_STATIC_LINK_DIR/libtrove_ffi.a"
  _ffi_src_file="$FFI_LIB_PATH"
  if [ "$USE_SHARED_FFI_DYLIB" -eq 1 ] && [ -f "$FFI_DYLIB_LINK_DIR/libtrove_ffi.dylib" ]; then
    _link_mode="dylib"
    _ffi_link_dir="$FFI_DYLIB_LINK_DIR"
    _ffi_lib_file="$FFI_DYLIB_LINK_DIR/libtrove_ffi.dylib"
    _ffi_src_file="$FFI_DYLIB_PATH"
  elif [ ! -d "$_ffi_link_dir" ]; then
    _ffi_link_dir="$RUST_TARGET_DIR"
    _ffi_lib_file="$FFI_LIB_PATH"
  fi

  _src_dirs=""
  for _d in "$@"; do
    [ -d "$_d" ] || { echo "Error: Swift source directory not found: $_d" >&2; return 1; }
    _src_dirs="${_src_dirs:+${_src_dirs}
}${_d}"
  done

  set -- \
    --mode "$_inc_mode" \
    --arch "$ARCH" \
    --min-os "$MIN_OS" \
    --sdk-path "$SDK_PATH" \
    --sdk-ver "$SDK_VER" \
    --module-name "$_inc_mod" \
    --out "$_inc_out" \
    --inc-root "$INC_ROOT" \
    --source-root "$ROOT/native/TroveMac" \
    --c-include-dir "$ROOT/native/TroveMac/Sources/CTroveFFI/include" \
    --link-mode "$_link_mode" \
    --ffi-link-dir "$_ffi_link_dir" \
    --ffi-lib-path "$_ffi_lib_file" \
    --ffi-source-lib "$_ffi_src_file" \
    --opt-level="$_inc_opt" \
    --jobs "$BUILD_JOBS"

  if [ "$_link_mode" = "dylib" ] && [ -n "$_inc_rpath" ]; then
    set -- "$@" --rpath "$_inc_rpath"
  fi
  if [ "$NO_INCREMENTAL" -eq 1 ]; then
    set -- "$@" --no-incremental
  fi
  if [ "$SDK_MAJOR" -ge 27 ]; then
    set -- "$@" --define TROVE_SDK_27
  fi
  if [ "$SDK_MAJOR" -ge 26 ]; then
    set -- "$@" --define TROVE_SDK_26
  fi
  if [ -n "$_inc_extra_define" ]; then
    set -- "$@" --define "$_inc_extra_define"
  fi
  for _lib in $SWIFT_SYS_LIBS; do
    set -- "$@" --lib "$_lib"
  done
  for _fw in $SWIFT_FRAMEWORKS; do
    set -- "$@" --framework "$_fw"
  done

  set -f
  _old_ifs="${IFS:-}"
  IFS='
'
  for _d in $_src_dirs; do
    set -- "$@" --source-dir "$_d"
  done
  IFS="$_old_ifs"
  set +f

  python3 -X utf8 "$ROOT/tools/build_lib/swift_incremental.py" "$@"
}

compile_swift_target() {
  _out_bin="$1"
  _extra_flag="$2"
  shift 2

  if [ -z "$_extra_flag" ] && [ "$DEV_APP" -eq 1 ]; then
    compile_swift_incremental "$_out_bin" "dev-app" "TroveNative" "-Onone" "@executable_path/../Frameworks" "" "$@"
    return $?
  fi
  if [ -n "$_extra_flag" ] && [ "$FAST_VERIFY" -eq 1 ]; then
    compile_swift_incremental "$_out_bin" "dev-verify" "TroveVerify" "-Onone" "@loader_path/.ffi_dylib_link" "${_extra_flag#-D}" "$@"
    return $?
  fi
  if [ -n "$_extra_flag" ] && [ "$INCREMENTAL_OPT" -eq 1 ]; then
    compile_swift_incremental "$_out_bin" "opt-verify" "TroveVerify" "-O" "@loader_path/.ffi_dylib_link" "${_extra_flag#-D}" "$@"
    return $?
  fi

  _src_list=""
  for _dir in "$@"; do
    [ -d "$_dir" ] || { echo "Error: Swift source directory not found: $_dir" >&2; return 1; }
    _found="$(find "$_dir" -type f -name '*.swift' | sort)"
    if [ -n "$_found" ]; then
      _src_list="${_src_list:+${_src_list}
}${_found}"
    fi
  done
  [ -n "$_src_list" ] || { echo "Error: no .swift sources found in: $*" >&2; return 1; }

  mkdir -p "$(dirname "$_out_bin")"
  set -f
  _old_ifs="${IFS:-}"
  IFS='
'
  # shellcheck disable=SC2086
  set -- $_src_list
  IFS="$_old_ifs"
  set +f

  if [ "$SDK_MAJOR" -ge 27 ]; then
    set -- -DTROVE_SDK_27 "$@"
  fi
  if [ "$SDK_MAJOR" -ge 26 ]; then
    set -- -DTROVE_SDK_26 "$@"
  fi

  _ffi_link_dir="$FFI_STATIC_LINK_DIR"
  if [ ! -d "$_ffi_link_dir" ]; then
    _ffi_link_dir="$RUST_TARGET_DIR"
  fi
  if [ -n "$_extra_flag" ]; then
    if [ "$USE_SHARED_FFI_DYLIB" -eq 1 ] && [ -f "$FFI_DYLIB_LINK_DIR/libtrove_ffi.dylib" ]; then
      _ffi_link_dir="$FFI_DYLIB_LINK_DIR"
      set -- -O -whole-module-optimization -num-threads "$BUILD_JOBS" "$_extra_flag" \
        -Xlinker -rpath -Xlinker @loader_path/.ffi_dylib_link -ltrove_ffi "$@"
    else
      set -- -O -whole-module-optimization -num-threads "$BUILD_JOBS" "$_extra_flag" -ltrove_ffi "$@"
    fi
  else
    _fe_help="$(swiftc -frontend -help-hidden 2>&1 || true)"
    if printf '%s\n' "$_fe_help" | grep -Fq -- "-sil-inline-caller-benefit-reduction-factor"; then
      set -- -Xfrontend -sil-inline-caller-benefit-reduction-factor -Xfrontend 4 "$@"
    fi
    if printf '%s\n' "$_fe_help" | grep -Fq -- "-internalize-at-link"; then
      set -- -Xfrontend -internalize-at-link "$@"
    fi
    if printf '%s\n' "$_fe_help" | grep -Fq -- "-conditional-runtime-records"; then
      set -- -Xfrontend -conditional-runtime-records "$@"
    fi
    if printf '%s\n' "$_fe_help" | grep -Fq -- "-mergeable-traps"; then
      set -- -Xfrontend -mergeable-traps "$@"
    fi
    if [ "$ARCH" = "arm64" ]; then
      set -- -Xllvm -aarch64-enable-global-merge "$@"
    fi
    if [ "$RELEASE_WMO_THREADS" -gt 1 ]; then
      set -- -num-threads "$RELEASE_WMO_THREADS" "$@"
    fi
    if [ "$USE_SHARED_FFI_DYLIB" -eq 1 ] && [ -f "$FFI_DYLIB_LINK_DIR/libtrove_ffi.dylib" ]; then
      _ffi_link_dir="$FFI_DYLIB_LINK_DIR"
      set -- \
        -Osize -whole-module-optimization -gline-tables-only \
        -Xllvm -enable-machine-outliner=always -Xllvm -machine-outliner-reruns=2 \
        -Xllvm -enable-linkonceodr-outlining -Xllvm -enable-merge-functions \
        -Xllvm -mergefunc-use-aliases \
        -Xlinker -dead_strip -Xlinker -dead_strip_dylibs \
        -Xlinker -rpath -Xlinker @executable_path/../Frameworks -ltrove_ffi \
        "$@"
    else
      set -- \
        -Osize -whole-module-optimization -gline-tables-only \
        -Xllvm -enable-machine-outliner=always -Xllvm -machine-outliner-reruns=2 \
        -Xllvm -enable-linkonceodr-outlining -Xllvm -enable-merge-functions \
        -Xllvm -mergefunc-use-aliases \
        -Xlinker -dead_strip -Xlinker -dead_strip_dylibs -Xlinker -hidden-ltrove_ffi \
        "$@"
    fi
  fi

  _sys_link_flags=""
  for _lib in $SWIFT_SYS_LIBS; do
    _sys_link_flags="$_sys_link_flags -l$_lib"
  done
  for _fw in $SWIFT_FRAMEWORKS; do
    _sys_link_flags="$_sys_link_flags -framework $_fw"
  done

  # shellcheck disable=SC2086
  swiftc \
    -sdk "$SDK_PATH" -target "${ARCH}-apple-macos${MIN_OS}" \
    -I "$ROOT/native/TroveMac/Sources/CTroveFFI/include" -L "$_ffi_link_dir" \
    $_sys_link_flags \
    "$@" -o "$_out_bin"
}

build_optional_metallib() {
  _out_lib="$1/TroveWall.metallib"
  if ! xcrun --find metal >/dev/null 2>&1 || ! xcrun --find metallib >/dev/null 2>&1; then
    echo "==> [Metal] 未检测到 xcrun metal/metallib（纯 CLT 环境），跳过 .metallib 预编译，运行时将自动回退 makeLibrary(source:)"
    return 0
  fi

  _tmp_dir="$OUT/.metallib_tmp"
  rm -rf "$_tmp_dir" && mkdir -p "$_tmp_dir"
  _air_list=""
  _shader_swift="$SRC_PROD/Render/MetalWallShaders.swift"
  if [ -f "$_shader_swift" ] && command -v python3 >/dev/null 2>&1; then
    if python3 -X utf8 "$BUNDLE_HELPERS" extract-wall-shader --swift "$_shader_swift" --out "$_tmp_dir/TroveWall.metal"; then
      if xcrun metal -c -O2 -mmacosx-version-min="${MIN_OS}" "$_tmp_dir/TroveWall.metal" -o "$_tmp_dir/TroveWall.air" 2>/dev/null; then
        _air_list="$_tmp_dir/TroveWall.air"
      else
        echo "==> [Metal][WARN] 预编译 TroveWall.metal 失败，已优雅跳过（运行时回退 makeLibrary(source:)）" >&2
      fi
    fi
  fi

  _extra_metals="$(find "$SRC_PROD/Render" -maxdepth 2 -type f -name '*.metal' 2>/dev/null | sort || true)"
  _idx=0
  for _mf in $_extra_metals; do
    _idx=$((_idx + 1))
    _air="$_tmp_dir/extra_${_idx}.air"
    if xcrun metal -c -O2 -mmacosx-version-min="${MIN_OS}" "$_mf" -o "$_air" 2>/dev/null; then
      _air_list="$_air_list $_air"
    else
      echo "==> [Metal][WARN] 预编译 $_mf 失败，已跳过" >&2
    fi
  done

  if [ -n "$_air_list" ]; then
    # shellcheck disable=SC2086
    if xcrun metallib $_air_list -o "$_out_lib" 2>/dev/null; then
      echo "==> [Metal] 已预编译 $(basename "$_out_lib") ($(du -sh "$_out_lib" | awk '{print $1}'))"
    else
      rm -f "$_out_lib"
      echo "==> [Metal][WARN] metallib 链接失败，运行时将回退 makeLibrary(source:)" >&2
    fi
  else
    echo "==> [Metal] 无可预编译的着色器单元，跳过 .metallib 生成"
  fi
  rm -rf "$_tmp_dir"
}

generate_localizations() {
  if [ -d "$ROOT/native/TroveMac/Resources/Strings" ]; then
    command -v python3 >/dev/null 2>&1 || { echo "Error: 编译模块化本地化资源需要 python3" >&2; return 1; }
    python3 -X utf8 "$ROOT/tools/build_l10n.py" --out "$L10N_BUILD_DIR"
  fi
}

package_optional_localizations() {
  _dest_res="$1"
  generate_localizations
  _lproj_count=0
  _seen_lproj=" "
  for _res_root in "$L10N_BUILD_DIR" "$ROOT/native/TroveMac/Resources" "$SRC_PROD/Resources"; do
    [ -d "$_res_root" ] || continue
    for _lproj in "$_res_root"/*.lproj; do
      [ -d "$_lproj" ] || continue
      _lproj_name="$(basename "$_lproj")"
      case "$_seen_lproj" in
        *" $_lproj_name "*) continue ;;
      esac
      _seen_lproj="${_seen_lproj}${_lproj_name} "
      _dst_lproj="$_dest_res/$_lproj_name"
      mkdir -p "$_dst_lproj"
      for _f in "$_lproj"/*; do
        [ -f "$_f" ] || continue
        _dst_file="$_dst_lproj/$(basename "$_f")"
        case "$_f" in
          *.strings)
            if command -v plutil >/dev/null 2>&1 && plutil -lint "$_f" >/dev/null 2>&1; then
              plutil -convert binary1 -o "$_dst_file" "$_f" >/dev/null 2>&1 || cp "$_f" "$_dst_file"
            else
              cp "$_f" "$_dst_file"
            fi ;;
          *) cp "$_f" "$_dst_file" ;;
        esac
      done
      _lproj_count=$((_lproj_count + 1))
    done
  done
  if [ "$_lproj_count" -gt 0 ]; then
    echo "==> [L10n] 已打包 ${_lproj_count} 个本地化资源目录 (.lproj)"
  else
    echo "==> [L10n] 未发现 .lproj 资源目录，跳过本地化打包"
  fi
}

package_bundled_extension() {
  _dest_res="$1"
  _ext_src="$ROOT/extension"
  [ -f "$_ext_src/manifest.json" ] || { echo "==> [Extension][WARN] 未发现 $_ext_src/manifest.json，跳过浏览器扩展打包" >&2; return 0; }
  mkdir -p "$_dest_res"
  _dest_zip="$(cd "$_dest_res" && pwd)/TroveExtension.zip"
  _ext_sha=""
  if command -v python3 >/dev/null 2>&1; then
    _ext_sha="$(python3 -X utf8 "$BUNDLE_HELPERS" hash-extension-dir "$_ext_src" 2>/dev/null || true)"
  fi
  if [ -n "$_ext_sha" ]; then
    _cached_zip="$ASSET_CACHE_DIR/TroveExtension-${_ext_sha}.zip"
    if [ -f "$_cached_zip" ]; then
      cp "$_cached_zip" "$_dest_zip"
      echo "==> [Extension] 复用缓存 TroveExtension.zip ($(du -sk "$_dest_zip" | awk '{print $1}') KiB)"
      return 0
    fi
  fi
  _ext_stage="$OUT/.trove_ext_stage_$$"
  rm -rf "$_ext_stage" "$_dest_zip"
  mkdir -p "$_ext_stage/extension"
  cp -R "$_ext_src/." "$_ext_stage/extension/"
  rm -f "$_ext_stage/extension/README.md"
  find "$_ext_stage/extension" -name '.DS_Store' -delete 2>/dev/null || true
  find "$_ext_stage/extension" -type d -name '__MACOSX' -exec rm -rf {} + 2>/dev/null || true
  xattr -cr "$_ext_stage/extension" 2>/dev/null || true
  if [ -x /usr/bin/zip ]; then
    (cd "$_ext_stage" && /usr/bin/zip -rq -9 "$_dest_zip" extension -x '*/README.md' '*/.DS_Store' '*/__MACOSX/*' '__MACOSX/*')
  else
    /usr/bin/ditto -c -k --norsrc --keepParent "$_ext_stage/extension" "$_dest_zip"
  fi
  rm -rf "$_ext_stage"
  [ -f "$_dest_zip" ] || { echo "Error: 生成 $_dest_zip 失败" >&2; return 1; }
  if [ -n "$_ext_sha" ]; then
    mkdir -p "$ASSET_CACHE_DIR"
    _tmp_cached="$ASSET_CACHE_DIR/.TroveExtension-${_ext_sha}.zip.tmp.$$"
    cp "$_dest_zip" "$_tmp_cached" && mv -f "$_tmp_cached" "$ASSET_CACHE_DIR/TroveExtension-${_ext_sha}.zip"
  fi
  echo "==> [Extension] 已打包 TroveExtension.zip ($(du -sk "$_dest_zip" | awk '{print $1}') KiB)"
}

package_scripting_definition() {
  _dest_res="$1"
  _sdef_src="$ROOT/native/TroveMac/Resources/Trove.sdef"
  [ -f "$_sdef_src" ] || { echo "Error: 缺少 AppleScript 术语字典：$_sdef_src" >&2; return 1; }
  if command -v xmllint >/dev/null 2>&1; then
    xmllint --noout "$_sdef_src"
  fi
  mkdir -p "$_dest_res"
  cp "$_sdef_src" "$_dest_res/Trove.sdef"
  echo "==> [Scripting] 已打包 AppleScript 术语字典：Contents/Resources/Trove.sdef"
}

package_bundled_ffi_dylib() {
  _dest_app="$1"
  [ "$USE_SHARED_FFI_DYLIB" -eq 1 ] || return 0
  _src_dylib="$FFI_DYLIB_LINK_DIR/libtrove_ffi.dylib"
  [ -f "$_src_dylib" ] || return 0
  mkdir -p "$_dest_app/Contents/Frameworks"
  _dst_dylib="$_dest_app/Contents/Frameworks/libtrove_ffi.dylib"
  cp "$_src_dylib" "$_dst_dylib"
  chmod u+w "$_dst_dylib"
  install_name_tool -id "@rpath/libtrove_ffi.dylib" "$_dst_dylib"
  if [ "$DEV_APP" -eq 0 ]; then
    strip -x "$_dst_dylib" 2>/dev/null || true
  fi
  chmod 755 "$_dst_dylib"
  _dylib_kb="$(du -sk "$_dst_dylib" | awk '{print $1}')"
  _dylib_mib="$(awk "BEGIN {printf \"%.2f\", $_dylib_kb / 1024}")"
  echo "==> [FFI] 已内置共享动态库：Contents/Frameworks/libtrove_ffi.dylib (${_dylib_mib} MiB / ${_dylib_kb} KiB)"
}

compile_thin_cli_launcher() {
  _dest_cli="$1"
  _cli_rpath="${2:-@executable_path/../Frameworks}"
  _tmp_c="$BUILD_REL/.trove_thin_cli_$$.c"
  mkdir -p "$(dirname "$_dest_cli")" "$(dirname "$_tmp_c")"
  cat > "$_tmp_c" <<'CEOF'
extern int trove_cli_run(int argc, const char *const *argv);
int main(int argc, const char *const *argv) {
    return trove_cli_run(argc, argv);
}
CEOF
  clang -Os -arch "$ARCH" -isysroot "$SDK_PATH" -mmacosx-version-min="$MIN_OS" \
    -Wl,-dead_strip -Wl,-dead_strip_dylibs \
    -Wl,-rpath,"$_cli_rpath" \
    -L"$FFI_DYLIB_LINK_DIR" -ltrove_ffi \
    "$_tmp_c" -o "$_dest_cli"
  rm -f "$_tmp_c"
  strip -S "$_dest_cli" 2>/dev/null || true
  strip -x "$_dest_cli" 2>/dev/null || true
  chmod +x "$_dest_cli"
}

package_bundled_cli() {
  _dest_app="$1"
  _dest_cli="$_dest_app/Contents/MacOS/trove"
  if [ "$REPACK_ICONS" -eq 1 ] && [ -x "$_dest_cli" ] && [ ! -f "$CLI_REL_BIN" ] && [ "$USE_THIN_CLI" -eq 0 ]; then
    echo "==> [CLI] --repack-icons 保留已有单包伴生 CLI：Contents/MacOS/trove"
    return 0
  fi
  if [ "$USE_THIN_CLI" -eq 1 ] && [ -f "$FFI_DYLIB_LINK_DIR/libtrove_ffi.dylib" ]; then
    compile_thin_cli_launcher "$_dest_cli"
    _cli_kb="$(du -sk "$_dest_cli" | awk '{print $1}')"
    echo "==> [CLI] 已内置方案 C 纯 C 薄启动器 CLI：Contents/MacOS/trove (${_cli_kb} KiB -> @rpath/libtrove_ffi.dylib)"
    return 0
  fi
  if [ -f "$CLI_REL_BIN" ]; then
    mkdir -p "$_dest_app/Contents/MacOS"
    cp "$CLI_REL_BIN" "$_dest_cli"
    strip -S "$_dest_cli" 2>/dev/null || true
    strip -x "$_dest_cli" 2>/dev/null || true
    chmod +x "$_dest_cli"
    _cli_kb="$(du -sk "$_dest_cli" | awk '{print $1}')"
    _cli_mib="$(awk "BEGIN {printf \"%.2f\", $_cli_kb / 1024}")"
    echo "==> [CLI] 已内置单包伴生 CLI：Contents/MacOS/trove (${_cli_mib} MiB / ${_cli_kb} KiB)"
  elif [ "$SKIP_RUST" -eq 1 ] && [ "${TROVE_REQUIRE_BUNDLED_CLI:-0}" != "1" ]; then
    echo "==> [CLI][WARN] --skip-rust 且未发现 ${CLI_REL_BIN}，跳过内置 trove CLI（完整构建将自动编译并打包）" >&2
  else
    _cargo_hint="cargo build --release -p trove-migrate --bin trove"
    if [ -n "$RUST_TRIPLE" ]; then
      _cargo_hint="cargo build --release --target ${RUST_TRIPLE} -p trove-migrate --bin trove"
    fi
    echo "Error: 未找到发布版 trove CLI 二进制：${CLI_REL_BIN}（请运行 ${_cargo_hint}）" >&2
    return 1
  fi
}

report_app_size() {
  _kb="$(du -sk "$1" | awk '{print $1}')"
  _mib="$(awk "BEGIN {printf \"%.2f\", $_kb / 1024}")"
  _breakdown=""
  if [ -f "$1/Contents/MacOS/TroveNative" ]; then
    _main_mib="$(awk "BEGIN {printf \"%.2f\", $(du -sk "$1/Contents/MacOS/TroveNative" | awk '{print $1}') / 1024}")"
    _breakdown="；含主进程 TroveNative ${_main_mib} MiB"
    if [ -f "$1/Contents/Frameworks/libtrove_ffi.dylib" ]; then
      _dylib_mib="$(awk "BEGIN {printf \"%.2f\", $(du -sk "$1/Contents/Frameworks/libtrove_ffi.dylib" | awk '{print $1}') / 1024}")"
      _breakdown="${_breakdown} + 共享内核 libtrove_ffi.dylib ${_dylib_mib} MiB"
    fi
    if [ -f "$1/Contents/MacOS/trove" ]; then
      _cli_kb="$(du -sk "$1/Contents/MacOS/trove" | awk '{print $1}')"
      if [ "$_cli_kb" -lt 256 ]; then
        _breakdown="${_breakdown} + 薄 CLI trove ${_cli_kb} KiB"
      else
        _cli_mib="$(awk "BEGIN {printf \"%.2f\", $_cli_kb / 1024}")"
        _breakdown="${_breakdown} + 同级伴生 CLI trove ${_cli_mib} MiB"
      fi
    fi
  fi
  if [ "$_kb" -gt "$WARN_SIZE_KB" ]; then
    echo "WARN: $1 体积 ${_mib} MiB (${_kb} KiB${_breakdown}) 超过软预算预警线 25.0 MiB（仅提示，不阻断构建）" >&2
  else
    echo "==> [Size] $1 体积 ${_mib} MiB（软预算预警线 <= 25.0 MiB，无硬阻断${_breakdown}）"
  fi
}

build_icns_from_png() {
  _src_png="$1"
  _dest_icns="$2"
  _skip_recomp="${3:-0}"
  _icon_sha="$(shasum -a 256 "$_src_png" | awk '{print substr($1,1,16)}')"
  _rel_cache="$ASSET_CACHE_DIR/AppIcon-${ICON_VARIANT}-${_icon_sha}-rel.icns"
  _dev_cache="$ASSET_CACHE_DIR/AppIcon-${ICON_VARIANT}-${_icon_sha}-dev.icns"
  if [ "$REPACK_ICONS" -eq 0 ]; then
    if [ "$_skip_recomp" -eq 1 ] && [ -f "$_rel_cache" ]; then
      cp "$_rel_cache" "$_dest_icns"
      return 0
    elif [ "$_skip_recomp" -eq 1 ] && [ -f "$_dev_cache" ]; then
      cp "$_dev_cache" "$_dest_icns"
      return 0
    elif [ "$_skip_recomp" -eq 0 ] && [ -f "$_rel_cache" ]; then
      cp "$_rel_cache" "$_dest_icns"
      return 0
    fi
  fi

  mkdir -p "$ASSET_CACHE_DIR"
  _iconset="$ASSET_CACHE_DIR/.native_icon_tmp_$$.iconset"
  _tmp_icns="$ASSET_CACHE_DIR/.AppIcon_tmp_$$.icns"
  rm -rf "$_iconset" "$_tmp_icns" && mkdir -p "$_iconset"
  _pids=""
  for _spec in "16:icon_16x16.png" "32:icon_32x32.png" "64:icon_32x32@2x.png" "128:icon_128x128.png" "256:icon_256x256.png" "512:icon_512x512.png"; do
    sips -z "${_spec%%:*}" "${_spec%%:*}" "$_src_png" --out "$_iconset/${_spec#*:}" >/dev/null &
    _pids="$_pids $!"
  done
  if [ "$(sips -g pixelWidth -g pixelHeight "$_src_png" 2>/dev/null | awk '/pixel(Width|Height):/{printf "%s ", $2}')" = "1024 1024 " ]; then
    cp "$_src_png" "$_iconset/icon_512x512@2x.png"
  else
    sips -z 1024 1024 "$_src_png" --out "$_iconset/icon_512x512@2x.png" >/dev/null &
    _pids="$_pids $!"
  fi
  for _pid in $_pids; do wait "$_pid"; done
  # Deduplicated iconset: 16/32/64/128/256/512/1024 px unique resolutions (avoids verbatim duplicate PNG chunks in .icns)
  iconutil -c icns "$_iconset" -o "$_tmp_icns"
  rm -rf "$_iconset"
  # 无损重压 .icns 内 PNG 块（zlib level 9，保留全部色彩/透明块，100% 像素无损；--dev-app 跳过以节省 ~1.14s）
  if [ "$_skip_recomp" -eq 0 ] && command -v python3 >/dev/null 2>&1 && [ -f "$_tmp_icns" ]; then
    python3 -X utf8 "$BUNDLE_HELPERS" recompress-icns "$_tmp_icns" || true
  fi
  _target_cache="$_rel_cache"
  if [ "$_skip_recomp" -eq 1 ]; then
    _target_cache="$_dev_cache"
  fi
  mv -f "$_tmp_icns" "$_target_cache"
  cp "$_target_cache" "$_dest_icns"
}

sign_and_verify_app() {
  _target_app="$1"
  _base_entitlements="$ROOT/tools/entitlements.plist"
  _dylib="$_target_app/Contents/Frameworks/libtrove_ffi.dylib"
  _cli="$_target_app/Contents/MacOS/trove"

  if [ "$SKIP_SIGN" -eq 1 ]; then
    echo "==> [App 3/3] 跳过签名（--skip-sign，交由 release_mac_dmg.sh 统一签名）"
    return 0
  fi

  if [ "$DEV_APP" -eq 1 ]; then
    echo "==> [DevApp] 快速 Ad-hoc 签名（跳过 --verify --deep --strict）"
    xattr -cr "$_target_app" 2>/dev/null || true
    if [ -f "$_dylib" ]; then
      codesign --force --sign - "$_dylib" >/dev/null 2>&1 || codesign --force --sign - "$_dylib"
    fi
    if [ -x "$_cli" ]; then
      codesign --force --sign - "$_cli" >/dev/null 2>&1 || codesign --force --sign - "$_cli"
    fi
    codesign --force --sign - "$_target_app" >/dev/null 2>&1 || codesign --force --sign - "$_target_app"
    return 0
  fi

  if [ -n "${TROVE_PROVISIONING_PROFILE:-}" ] && [ -z "${TROVE_CODESIGN_IDENTITY:-}" ]; then
    echo "Error: 指定了 TROVE_PROVISIONING_PROFILE 但未提供 TROVE_CODESIGN_IDENTITY，拒绝回退到 Ad-hoc 签名" >&2
    exit 1
  fi

  _ent_tmp_dir=""
  if [ -n "${TROVE_CODESIGN_IDENTITY:-}" ]; then
    [ -f "$_base_entitlements" ] || { echo "Error: 缺少 Hardened Runtime entitlements 文件：$_base_entitlements" >&2; exit 1; }
    plutil -lint "$_base_entitlements" >/dev/null
    _app_entitlements="$_base_entitlements"
    if [ -n "${TROVE_PROVISIONING_PROFILE:-}" ]; then
      _ent_tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/trove-icloud-entitlements.XXXXXX")"
      _app_entitlements="$_ent_tmp_dir/entitlements.icloud.plist"
      trap 'rm -rf "${_ent_tmp_dir:-}"' EXIT INT TERM
      render_icloud_entitlements "$TROVE_PROVISIONING_PROFILE" "$_app_entitlements"
      apply_icloud_profile_to_app "$_target_app" "$TROVE_PROVISIONING_PROFILE"
      echo "==> [App 3/3] Developer ID + Tier 2 iCloud 由内向外签名与严格校验"
    else
      echo "==> [App 3/3] Developer ID (Tier 1 Hardened Runtime) 由内向外签名与严格校验"
    fi
    xattr -cr "$_target_app" 2>/dev/null || true
    if [ -f "$_dylib" ]; then
      codesign --force --timestamp --sign "$TROVE_CODESIGN_IDENTITY" "$_dylib"
    fi
    if [ -x "$_cli" ]; then
      codesign --force --options runtime --timestamp --entitlements "$_base_entitlements" --sign "$TROVE_CODESIGN_IDENTITY" "$_cli"
    fi
    codesign --force --options runtime --timestamp --entitlements "$_app_entitlements" --sign "$TROVE_CODESIGN_IDENTITY" "$_target_app"
    if [ -n "$_ent_tmp_dir" ]; then
      rm -rf "$_ent_tmp_dir"
      _ent_tmp_dir=""
    fi
  else
    echo "==> [App 3/3] Ad-hoc 由内向外重签名与严格校验"
    xattr -cr "$_target_app" 2>/dev/null || true
    if [ -f "$_dylib" ]; then
      codesign --force --sign - "$_dylib"
    fi
    if [ -x "$_cli" ]; then
      codesign --force --sign - "$_cli"
    fi
    codesign --force --sign - "$_target_app"
  fi

  codesign --verify --deep --strict "$_target_app"
  if [ -f "$_dylib" ]; then
    codesign --verify --strict "$_dylib"
  fi
  if [ -x "$_cli" ]; then
    codesign --verify --strict "$_cli"
  fi
}

if [ "$REPACK_ICONS" -eq 0 ]; then
  _rust_flags="${RUSTFLAGS:-}"
  if [ "$ARCH" = "x86_64" ]; then
    case " $_rust_flags " in
      *"target-feature=+sse4.2,+popcnt"*) ;;
      *) _rust_flags="${_rust_flags:+${_rust_flags} }-C target-feature=+sse4.2,+popcnt" ;;
    esac
  fi
  _cargo_jobs="${CARGO_BUILD_JOBS:-$BUILD_JOBS}"

  _need_rust_build=1
  if [ "$SKIP_RUST" -eq 1 ]; then
    if [ "$SHARED_FFI_DYLIB" != "0" ] && [ -f "$FFI_DYLIB_PATH" ]; then
      echo "==> [Rust] --skip-rust 复用已有 libtrove_ffi.dylib (${FFI_DYLIB_PATH})"
      _need_rust_build=0
    elif [ -f "$FFI_LIB_PATH" ]; then
      echo "==> [Rust] --skip-rust 复用已有 libtrove_ffi.a (${FFI_LIB_PATH})"
      _need_rust_build=0
    else
      echo "==> [Rust][WARN] --skip-rust 但未发现 ${FFI_DYLIB_PATH} 或 ${FFI_LIB_PATH}，自动回退编译 Rust" >&2
    fi
  fi

  if [ "$_need_rust_build" -eq 1 ]; then
    _cargo_profile_flag="--release"
    if [ "$DEV_FFI" -eq 1 ]; then
      _cargo_profile_flag="--profile dev-ffi"
    fi
    if [ "$SHARED_FFI_DYLIB" != "0" ]; then
      echo "==> [Rust] 编译方案 C 共享动态库 (trove-ffi cdylib, profile=${RUST_PROFILE}, arch=${ARCH}, minOS=${MIN_OS}, jobs=${_cargo_jobs})"
      # shellcheck disable=SC2086
      if [ -n "$RUST_TRIPLE" ]; then
        (cd "$ROOT/trove-rs" && MACOSX_DEPLOYMENT_TARGET="$MIN_OS" LIBSQLITE3_SYS_USE_PKG_CONFIG=0 CARGO_BUILD_JOBS="$_cargo_jobs" RUSTFLAGS="$_rust_flags" cargo rustc $_cargo_profile_flag --target "$RUST_TRIPLE" -p trove-ffi --lib --crate-type cdylib)
      else
        (cd "$ROOT/trove-rs" && MACOSX_DEPLOYMENT_TARGET="$MIN_OS" LIBSQLITE3_SYS_USE_PKG_CONFIG=0 CARGO_BUILD_JOBS="$_cargo_jobs" RUSTFLAGS="$_rust_flags" cargo rustc $_cargo_profile_flag -p trove-ffi --lib --crate-type cdylib)
      fi
    else
      echo "==> [Rust] 编译静态 C-ABI 核心库 (trove-ffi, profile=${RUST_PROFILE}, arch=${ARCH}, minOS=${MIN_OS}, jobs=${_cargo_jobs})"
      # shellcheck disable=SC2086
      if [ -n "$RUST_TRIPLE" ]; then
        (cd "$ROOT/trove-rs" && MACOSX_DEPLOYMENT_TARGET="$MIN_OS" LIBSQLITE3_SYS_USE_PKG_CONFIG=0 CARGO_BUILD_JOBS="$_cargo_jobs" RUSTFLAGS="$_rust_flags" cargo build $_cargo_profile_flag --target "$RUST_TRIPLE" -p trove-ffi)
      else
        (cd "$ROOT/trove-rs" && MACOSX_DEPLOYMENT_TARGET="$MIN_OS" LIBSQLITE3_SYS_USE_PKG_CONFIG=0 CARGO_BUILD_JOBS="$_cargo_jobs" RUSTFLAGS="$_rust_flags" cargo build $_cargo_profile_flag -p trove-ffi)
      fi
    fi
  fi

  # Determine whether Option C shared dylib + thin C CLI launcher can be activated
  # (Decoupled from BUILD_APP==1 so --verify-only also links signed libtrove_ffi.dylib)
  if [ "$SHARED_FFI_DYLIB" != "0" ]; then
    if [ -f "$FFI_DYLIB_PATH" ]; then
      if dylib_has_cli_entry "$FFI_DYLIB_PATH"; then
        USE_SHARED_FFI_DYLIB=1
        USE_THIN_CLI=1
        echo "==> [FFI] 方案 C 就绪：启用共享 libtrove_ffi.dylib (${RUST_PROFILE}) + 纯 C 薄 CLI (trove_cli_run)"
      elif [ "$SHARED_FFI_DYLIB" = "1" ] || [ ! -f "$FFI_LIB_PATH" ]; then
        USE_SHARED_FFI_DYLIB=1
        USE_THIN_CLI=0
        echo "==> [FFI][WARN] 共享动态库已启用，但 libtrove_ffi.dylib 尚未导出 trove_cli_run；将优雅回退静态 trove CLI" >&2
      else
        USE_SHARED_FFI_DYLIB=0
        USE_THIN_CLI=0
        echo "==> [FFI] libtrove_ffi.dylib 尚未导出 trove_cli_run，自动回退静态 libtrove_ffi.a + 静态 trove CLI"
      fi
    elif [ "$SHARED_FFI_DYLIB" = "1" ]; then
      echo "==> [FFI][WARN] 未发现 ${FFI_DYLIB_PATH}（--skip-rust 场景），优雅回退静态 libtrove_ffi.a + 静态 trove CLI" >&2
    fi
  fi

  if [ "$USE_SHARED_FFI_DYLIB" -eq 1 ]; then
    [ -f "$FFI_DYLIB_PATH" ] || { echo "Error: 缺少共享动态库：${FFI_DYLIB_PATH}" >&2; exit 1; }
  else
    [ -f "$FFI_LIB_PATH" ] || { echo "Error: 缺少静态库：${FFI_LIB_PATH}" >&2; exit 1; }
  fi

  if [ "$SKIP_RUST" -eq 0 ] && [ "$BUILD_APP" -eq 1 ] && [ "$USE_THIN_CLI" -eq 0 ]; then
    echo "==> [Rust] 编译单包伴生 CLI (trove-migrate --bin trove --release, arch=${ARCH}, minOS=${MIN_OS})"
    if [ -n "$RUST_TRIPLE" ]; then
      (cd "$ROOT/trove-rs" && MACOSX_DEPLOYMENT_TARGET="$MIN_OS" LIBSQLITE3_SYS_USE_PKG_CONFIG=0 CARGO_BUILD_JOBS="$_cargo_jobs" RUSTFLAGS="$_rust_flags" cargo build --release --target "$RUST_TRIPLE" -p trove-migrate --bin trove)
    else
      (cd "$ROOT/trove-rs" && MACOSX_DEPLOYMENT_TARGET="$MIN_OS" LIBSQLITE3_SYS_USE_PKG_CONFIG=0 CARGO_BUILD_JOBS="$_cargo_jobs" RUSTFLAGS="$_rust_flags" cargo build --release -p trove-migrate --bin trove)
    fi
  fi

  prepare_ffi_link_dirs

  if [ "$USE_SHARED_FFI_DYLIB" -eq 1 ] && [ -f "$FFI_DYLIB_PATH" ]; then
    check_rust_symbol_floor "$FFI_DYLIB_PATH" "$FFI_LIB_PATH"
  elif [ "$BUILD_APP" -eq 1 ] && [ -f "$CLI_REL_BIN" ]; then
    check_rust_symbol_floor "$FFI_LIB_PATH" "$CLI_REL_BIN"
  else
    check_rust_symbol_floor "$FFI_LIB_PATH"
  fi
  sync_if_changed "$ROOT/trove-rs/crates/trove-ffi/include/trove_ffi.h" "$ROOT/native/TroveMac/Sources/CTroveFFI/include/trove_ffi.h"
  sync_if_changed "$ROOT/trove-rs/crates/trove-ffi/include/module.modulemap" "$ROOT/native/TroveMac/Sources/CTroveFFI/include/module.modulemap"
fi

if [ "$BUILD_APP" -eq 1 ]; then
  # Optional, user-invoked setup tools live beside the app, never in its signed payload.
  if [ "$ARCH" = arm64 ] && [ "$REPACK_ICONS" -eq 0 ]; then
    mkdir -p "$OUT/Trove-Model-Setup"
    install -m 755 "$ROOT/tools/prepare_wemm_runtime.sh" "$OUT/Trove-Model-Setup/Prepare-WeMM.command"
    install -m 755 "$ROOT/native/TroveMac/ModelPreparation/Prepare-AdaFace.command" "$OUT/Trove-Model-Setup/"
    install -m 644 "$ROOT/native/TroveMac/ModelPreparation/prepare_kprpe.py" "$OUT/Trove-Model-Setup/"
  fi
  if [ "$REPACK_ICONS" -eq 1 ]; then
    [ -x "$APP/Contents/MacOS/TroveNative" ] || { echo "Error: --repack-icons requires existing binary at $APP/Contents/MacOS/TroveNative" >&2; exit 1; }
    echo "==> [App 1/2] 复用已有可执行文件，仅刷新图标 (${ICON_VARIANT})、资源与 Info.plist"
    rm -f "$APP/Contents/Resources/icon.icns" "$APP/Contents/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon-Dark.icns" "$APP/Contents/Resources/Assets.car"
    mkdir -p "$APP/Contents/Resources"
  elif [ "$DEV_APP" -eq 1 ]; then
    echo "==> [DevApp 1/2] 增量编译开发版纯生产 Swift + Metal 可执行文件 (TroveNative-Dev -Onone, 0 Verify 文件, target=${ARCH}-apple-macos${MIN_OS}, sdk=${SDK_VER}, jobs=${BUILD_JOBS})"
    compile_swift_target "$BIN_PATH" "" "$SRC_PROD"
    echo "==> [DevApp 2/2] 组装开发包 ${APP}（跳过 dSYM/strip，保留 dist/TroveNative.app 零污染）"
    rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
    cp "$BIN_PATH" "$APP/Contents/MacOS/TroveNative"
    chmod +x "$APP/Contents/MacOS/TroveNative"
    printf 'dev-app arch=%s min_os=%s ffi=%s\n' "$ARCH" "$MIN_OS" "$RUST_PROFILE" > "$APP/Contents/Resources/.trove-dev-build"
  else
    echo "==> [App 1/3] 编译纯生产 Swift + Metal 可执行文件 (TroveNative --release, target=${ARCH}-apple-macos${MIN_OS}, sdk=${SDK_VER}, wmo_threads=${RELEASE_WMO_THREADS})"
    rm -rf "${BIN_PATH}.dSYM"
    compile_swift_target "$BIN_PATH" "" "$SRC_PROD"
    echo "==> [App 2/3] 归档 .dSYM 符号表并组装 $APP"
    DSYM_OUT="$OUT/TroveNative.app.dSYM"
    rm -rf "$DSYM_OUT"
    mkdir -p "$OUT"
    if [ -d "${BIN_PATH}.dSYM" ]; then
      cp -R "${BIN_PATH}.dSYM" "$DSYM_OUT"
      echo "==> [dSYM] 已归档符号表至 $DSYM_OUT ($(du -sh "$DSYM_OUT" | awk '{print $1}')，不计入 .app 包体)"
    elif command -v dsymutil >/dev/null 2>&1; then
      if dsymutil "$BIN_PATH" -o "$DSYM_OUT" >/dev/null 2>&1 && [ -d "$DSYM_OUT" ]; then
        echo "==> [dSYM] 已通过 dsymutil 归档符号表至 $DSYM_OUT ($(du -sh "$DSYM_OUT" | awk '{print $1}')，不计入 .app 包体)"
      else
        rm -rf "$DSYM_OUT"
        echo "==> [dSYM][WARN] dsymutil 未产出符号表，已跳过" >&2
      fi
    fi
    rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
    cp "$BIN_PATH" "$APP/Contents/MacOS/TroveNative"
    strip -S "$APP/Contents/MacOS/TroveNative" 2>/dev/null || true
    strip -N "$APP/Contents/MacOS/TroveNative" 2>/dev/null || strip -x "$APP/Contents/MacOS/TroveNative"
    chmod +x "$APP/Contents/MacOS/TroveNative"
  fi

  ICON_F1_PNG="$ROOT/assets/icons/icon.png"
  ICON_F3_PNG="$ROOT/assets/icons/icon-dark.png"
  PRIMARY_ICON_PNG="$ICON_F1_PNG"
  if [ "$ICON_VARIANT" = "f3" ] && [ -f "$ICON_F3_PNG" ]; then PRIMARY_ICON_PNG="$ICON_F3_PNG"; fi

  HAS_ICON=0
  HAS_ASSETS_CAR=0
  if [ -f "$PRIMARY_ICON_PNG" ] && command -v sips >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
    build_icns_from_png "$PRIMARY_ICON_PNG" "$APP/Contents/Resources/AppIcon.icns" "$DEV_APP"
    HAS_ICON=1
  fi

  if [ "$DEV_APP" -eq 0 ] && [ "$HAS_ICON" -eq 1 ] && [ -f "$ICON_F1_PNG" ] && [ -f "$ICON_F3_PNG" ] && xcrun --find actool >/dev/null 2>&1; then
    _xcassets="$OUT/native_appicon_tmp.xcassets"
    _appiconset="$_xcassets/AppIcon.appiconset"
    rm -rf "$_xcassets" && mkdir -p "$_appiconset"
    cp "$ICON_F1_PNG" "$_appiconset/icon-f1-1024.png"
    cp "$ICON_F3_PNG" "$_appiconset/icon-f3-1024.png"
    printf '{ "info": { "author": "xcode", "version": 1 } }\n' > "$_xcassets/Contents.json"
    cat > "$_appiconset/Contents.json" <<'JSON'
{
  "images": [
    { "filename": "icon-f1-1024.png", "idiom": "mac", "platform": "macos", "size": "512x512", "scale": "2x" },
    { "filename": "icon-f3-1024.png", "idiom": "mac", "platform": "macos", "size": "512x512", "scale": "2x", "appearances": [{ "appearance": "luminosity", "value": "dark" }] }
  ],
  "info": { "author": "xcode", "version": 1 }
}
JSON
    if xcrun actool "$_xcassets" --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target "${MIN_OS}" \
      --app-icon AppIcon --output-partial-info-plist "$OUT/native_assetcatalog_info.plist" >/dev/null 2>&1; then
      HAS_ASSETS_CAR=1
    fi
    rm -rf "$_xcassets" "$OUT/native_assetcatalog_info.plist"
  fi

  if [ "$REPACK_ICONS" -eq 0 ]; then
    if [ "$DEV_APP" -eq 0 ]; then
      build_optional_metallib "$APP/Contents/Resources"
    fi
    package_bundled_ffi_dylib "$APP"
  fi
  package_bundled_cli "$APP"
  package_optional_localizations "$APP/Contents/Resources"
  package_bundled_extension "$APP/Contents/Resources"
  package_scripting_definition "$APP/Contents/Resources"

  PLIST="$APP/Contents/Info.plist"
  VERSION="1.0.0"
  CARGO_VER="$(read_cargo_workspace_version "$ROOT/trove-rs/Cargo.toml" || true)"
  if [ -n "$CARGO_VER" ]; then
    VERSION="$CARGO_VER"
  fi

  # Monotonic CFBundleVersion: explicit TROVE_BUILD_NUMBER override, or deterministic SemVer-derived numeric build
  if [ -n "${TROVE_BUILD_NUMBER:-}" ]; then
    BUILD_VERSION="$(printf '%s' "$TROVE_BUILD_NUMBER" | tr -d '[:space:]')"
    case "$BUILD_VERSION" in
      *[!0-9.]*|""|.*|*.)
        echo "Error: TROVE_BUILD_NUMBER 格式非法（仅允许数字与点，例如 900 或 900.1）：$TROVE_BUILD_NUMBER" >&2
        exit 1 ;;
    esac
  else
    BUILD_VERSION="$(printf '%s' "$VERSION" | awk -F'[.-]' '{
      if ($1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/) {
        printf "%d", ($1 * 10000) + ($2 * 100) + $3
      } else {
        print $0
      }
    }')"
  fi

  python3 -X utf8 "$BUNDLE_HELPERS" render-info-plist \
    --template "$INFO_PLIST_TEMPLATE" \
    --out "$PLIST" \
    --version "$VERSION" \
    --build-version "$BUILD_VERSION" \
    --min-os "$MIN_OS"
  if [ "$HAS_ICON" -eq 1 ]; then /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon.icns" "$PLIST"; fi
  if [ "$HAS_ASSETS_CAR" -eq 1 ]; then /usr/libexec/PlistBuddy -c "Add :CFBundleIconName string AppIcon" "$PLIST"; fi
  if [ -n "${TROVE_APPCAST_URL:-}" ] || [ -n "${TROVE_UPDATE_PUBKEY:-}" ] || [ -n "${TROVE_UPDATE_PUBKEY_BACKUP:-}" ] || [ -n "${TROVE_UPDATE_PUBKEYS:-}" ]; then
    python3 -X utf8 "$BUNDLE_HELPERS" patch-update-plist \
      --plist "$PLIST" \
      --appcast-url "${TROVE_APPCAST_URL:-}" \
      --pubkey "${TROVE_UPDATE_PUBKEY:-}" \
      --pubkey-backup "${TROVE_UPDATE_PUBKEY_BACKUP:-}" \
      --pubkeys "${TROVE_UPDATE_PUBKEYS:-}"
  fi
  plutil -lint "$PLIST"

  sign_and_verify_app "$APP"

  if [ "$DEV_APP" -eq 0 ]; then
    report_app_size "$APP"
  fi
  echo "==> 完成：$APP ($(du -sh "$APP" | awk '{print $1}'))"
  echo "运行方式：open \"$APP\" --args \"/path/to/xxx.trovelib\""
fi

if [ "$BUILD_VERIFY" -eq 1 ]; then
  # Render the same localized controls in offscreen probes as in the app bundle.
  package_optional_localizations "$BUILD_REL"
  if [ "$FAST_VERIFY" -eq 1 ]; then
    echo "==> [Verify] 增量编译验证可执行文件 (TroveVerify -DTROVE_VERIFY -Onone, target=${ARCH}-apple-macos${MIN_OS}, sdk=${SDK_VER}, jobs=${BUILD_JOBS}, ffi=${RUST_PROFILE})"
  else
    echo "==> [Verify] 编译验证/压测可执行文件 (TroveVerify -DTROVE_VERIFY -O, target=${ARCH}-apple-macos${MIN_OS}, sdk=${SDK_VER}, jobs=${BUILD_JOBS}, ffi=${RUST_PROFILE})"
  fi
  compile_swift_target "$VERIFY_BIN" "-DTROVE_VERIFY" "$SRC_PROD" "$SRC_VERIFY"
  chmod +x "$VERIFY_BIN"
  echo "==> 完成：$VERIFY_BIN ($(du -sh "$VERIFY_BIN" | awk '{print $1}'))"

  if [ "$USE_THIN_CLI" -eq 1 ] && [ -f "$FFI_DYLIB_LINK_DIR/libtrove_ffi.dylib" ]; then
    _cli_stamp="$BUILD_REL/.trove_cli.sha256"
    _dylib_sha="$(cat "$FFI_DYLIB_LINK_DIR/.source.sha256" 2>/dev/null || shasum -a 256 "$FFI_DYLIB_LINK_DIR/libtrove_ffi.dylib" | awk '{print $1}')"
    _cur_cli_sha="$(cat "$_cli_stamp" 2>/dev/null || true)"
    if [ ! -x "$VERIFY_CLI_BIN" ] || [ "$_cur_cli_sha" != "$_dylib_sha" ] || ! codesign --verify "$VERIFY_CLI_BIN" >/dev/null 2>&1; then
      compile_thin_cli_launcher "$VERIFY_CLI_BIN" "@loader_path/.ffi_dylib_link"
      codesign --force --sign - "$VERIFY_CLI_BIN" >/dev/null 2>&1
      printf '%s\n' "$_dylib_sha" > "$_cli_stamp"
      echo "==> [Verify][CLI] 已生成伴生薄 CLI：$VERIFY_CLI_BIN ($(du -sk "$VERIFY_CLI_BIN" | awk '{print $1}') KiB -> @loader_path/.ffi_dylib_link/libtrove_ffi.dylib)"
    fi
  fi
fi
