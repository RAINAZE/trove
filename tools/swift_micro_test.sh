#!/usr/bin/env bash
set -euo pipefail

# Pure-Swift Micro-Unit-Test Runner (zero Xcode / XCTest dependency, pure CLT swiftc).
# Reads suite definitions from native/TroveMac/MicroTests/suites.json and compiles + runs
# each decoupled slice in ~1-2s (cached binaries re-run in ~20-100ms).

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MICRO_DIR="$REPO_ROOT/native/TroveMac/MicroTests"
MANIFEST="$MICRO_DIR/suites.json"
PROD_SRC_ROOT="$REPO_ROOT/native/TroveMac/Sources/TroveNative"
BUILD_DIR="$REPO_ROOT/native/TroveMac/.build/micro-tests"

# 1. Linux / non-Darwin safety gate
OS_NAME="$(uname -s)"
if [[ "$OS_NAME" != "Darwin" ]]; then
  echo "[MicroTests][SKIP] non-Darwin host ($OS_NAME); skipping Swift micro-tests"
  exit 0
fi

if ! command -v swiftc >/dev/null 2>&1; then
  echo "[MicroTests][SKIP] swiftc not found on PATH; skipping Swift micro-tests"
  exit 0
fi

if [[ ! -f "$MANIFEST" ]]; then
  echo "[MicroTests][FAIL] Missing manifest: $MANIFEST" >&2
  exit 1
fi

# 2. Respect TROVE_BUILD_JOBS (default <= 6 on <=16 GiB hosts; NEVER hardcode -j10)
if [[ -n "${TROVE_BUILD_JOBS:-}" ]]; then
  BUILD_JOBS="$TROVE_BUILD_JOBS"
else
  MEM_BYTES="$(sysctl -n hw.memsize 2>/dev/null || echo 17179869184)"
  NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
  if (( MEM_BYTES <= 17179869184 )); then
    BUILD_JOBS=$(( NCPU < 6 ? NCPU : 6 ))
  else
    BUILD_JOBS=$(( NCPU < 8 ? NCPU : 8 ))
  fi
fi
if (( BUILD_JOBS < 1 )); then
  BUILD_JOBS=1
fi

REBUILD=0
LIST_ONLY=0
SELECTED_SUITES=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rebuild|--no-cache)
      REBUILD=1
      shift
      ;;
    --list)
      LIST_ONLY=1
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage: tools/swift_micro_test.sh [options] [suite ...]

Options:
  --list        List available suites from MicroTests/suites.json
  --rebuild     Force fresh swiftc compilation (ignore source hash cache)
  -h, --help    Show this help

Environment:
  TROVE_BUILD_JOBS   Max parallel swiftc jobs (default: min(ncpu, 6) on <=16 GiB hosts)
EOF
      exit 0
      ;;
    -*)
      echo "[MicroTests][FAIL] Unknown option: $1" >&2
      exit 2
      ;;
    *)
      SELECTED_SUITES+=("$1")
      shift
      ;;
  esac
done

if [[ "$LIST_ONLY" -eq 1 ]]; then
  python3 -X utf8 - "$MANIFEST" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
for name, spec in data["suites"].items():
    print(f"  {name:14s} - {spec.get('description', '')}")
PY
  exit 0
fi

# Resolve suite list
if [[ ${#SELECTED_SUITES[@]} -eq 0 ]]; then
  while IFS= read -r s; do
    [[ -n "$s" ]] && SELECTED_SUITES+=("$s")
  done < <(python3 -X utf8 - "$MANIFEST" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
for name in data["suites"].keys():
    print(name)
PY
  )
fi

SDK_PATH="$(xcrun --show-sdk-path)"
mkdir -p "$BUILD_DIR"

# Worktree-safe isolated TROVE_STATE_DIR so micro-tests never touch ~/Library/Application Support/Trove
ISO_STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/trove-micro-state.XXXXXX")"
trap 'rm -rf "$ISO_STATE_DIR"' EXIT
export TROVE_STATE_DIR="$ISO_STATE_DIR"
export TROVE_REPO_ROOT="$REPO_ROOT"

TOTAL_SUITES=0
FAILED_SUITES=0
T_ALL_START="$(python3 -c 'import time; print(f"{time.perf_counter():.6f}")')"

for SUITE in "${SELECTED_SUITES[@]}"; do
  TOTAL_SUITES=$((TOTAL_SUITES + 1))

  # Parse suite files, frameworks, and deterministic input hash via Python stdlib
  SUITE_META="$(python3 -X utf8 - "$MANIFEST" "$SUITE" "$PROD_SRC_ROOT" "$MICRO_DIR" "$SDK_PATH" <<'PY'
import hashlib, json, pathlib, sys
manifest_path, suite_name, prod_root, micro_dir, sdk_path = sys.argv[1:6]
data = json.load(open(manifest_path, encoding="utf-8"))
suites = data.get("suites", {})
if suite_name not in suites:
    print(f"ERR:Unknown micro-test suite: {suite_name}")
    raise SystemExit(0)
spec = suites[suite_name]
files = []
for rel in spec.get("prod_sources", []):
    p = pathlib.Path(prod_root) / rel
    if not p.exists():
        print(f"ERR:Missing prod source: {p}")
        raise SystemExit(0)
    files.append(str(p))
for rel in spec.get("test_sources", []):
    p = pathlib.Path(micro_dir) / rel
    if not p.exists():
        print(f"ERR:Missing test source: {p}")
        raise SystemExit(0)
    files.append(str(p))
frameworks = spec.get("frameworks", [])
libraries = spec.get("libraries", [])
h = hashlib.sha256()
h.update(sdk_path.encode("utf-8"))
h.update(b"\0")
h.update(",".join(frameworks).encode("utf-8"))
h.update(b"\0")
h.update(",".join(libraries).encode("utf-8"))
h.update(b"\0")
for f in files:
    h.update(f.encode("utf-8"))
    h.update(b"\0")
    h.update(pathlib.Path(f).read_bytes())
    h.update(b"\0")
print("HASH:" + h.hexdigest())
for fw in frameworks:
    print("FW:" + fw)
for lib in libraries:
    print("LIB:" + lib)
for f in files:
    print("FILE:" + f)
PY
)"

  if [[ "$SUITE_META" == ERR:* ]]; then
    echo "[MicroTests][FAIL] ${SUITE_META#ERR:}" >&2
    FAILED_SUITES=$((FAILED_SUITES + 1))
    continue
  fi

  SUITE_HASH=""
  SWIFTC_FILES=()
  SWIFTC_FW_FLAGS=()
  while IFS= read -r line; do
    case "$line" in
      HASH:*) SUITE_HASH="${line#HASH:}" ;;
      FW:*)   SWIFTC_FW_FLAGS+=("-framework" "${line#FW:}") ;;
      LIB:*)  SWIFTC_FW_FLAGS+=("-l${line#LIB:}") ;;
      FILE:*) SWIFTC_FILES+=("${line#FILE:}") ;;
    esac
  done <<< "$SUITE_META"

  BIN_PATH="$BUILD_DIR/micro-$SUITE"
  HASH_PATH="$BUILD_DIR/micro-$SUITE.sha256"

  NEED_COMPILE=1
  if [[ "$REBUILD" -eq 0 && -x "$BIN_PATH" && -f "$HASH_PATH" ]]; then
    OLD_HASH="$(cat "$HASH_PATH" 2>/dev/null || true)"
    if [[ "$OLD_HASH" == "$SUITE_HASH" ]]; then
      NEED_COMPILE=0
    fi
  fi

  COMPILE_NOTE="cached"
  if [[ "$NEED_COMPILE" -eq 1 ]]; then
    T_C0="$(python3 -c 'import time; print(f"{time.perf_counter():.6f}")')"
    TMP_BIN="$BIN_PATH.tmp.$$"
    if ! swiftc -Onone -j"$BUILD_JOBS" -sdk "$SDK_PATH" \
         "${SWIFTC_FW_FLAGS[@]}" \
         "${SWIFTC_FILES[@]}" \
         -o "$TMP_BIN"; then
      rm -f "$TMP_BIN"
      echo "[MicroTests][FAIL] Suite '$SUITE' failed to compile" >&2
      FAILED_SUITES=$((FAILED_SUITES + 1))
      continue
    fi
    mv -f "$TMP_BIN" "$BIN_PATH"
    printf '%s\n' "$SUITE_HASH" > "$HASH_PATH"
    T_C1="$(python3 -c 'import time; print(f"{time.perf_counter():.6f}")')"
    COMPILE_MS="$(python3 -c "print(f'{($T_C1 - $T_C0)*1000:.0f}')")"
    COMPILE_NOTE="compiled in ${COMPILE_MS} ms, -j${BUILD_JOBS}"
  fi

  echo "=== MicroTest Suite: $SUITE ($COMPILE_NOTE) ==="
  if ! "$BIN_PATH"; then
    FAILED_SUITES=$((FAILED_SUITES + 1))
  fi
done

T_ALL_END="$(python3 -c 'import time; print(f"{time.perf_counter():.6f}")')"
TOTAL_MS="$(python3 -c "print(f'{($T_ALL_END - $T_ALL_START)*1000:.0f}')")"

if [[ "$FAILED_SUITES" -eq 0 ]]; then
  echo "[MicroTests][SUMMARY] $TOTAL_SUITES/$TOTAL_SUITES suites passed in ${TOTAL_MS} ms (jobs=$BUILD_JOBS)"
  exit 0
else
  echo "[MicroTests][SUMMARY] $FAILED_SUITES/$TOTAL_SUITES suite(s) FAILED in ${TOTAL_MS} ms" >&2
  exit 1
fi
