#!/bin/bash
# Run against generated fixtures only. Keep reports separate from application state.
set -euo pipefail
cd "$(dirname "$0")/.."
unset EAGLE_REAL_LIB TROVE_LIBRARY
result=0
windows=0
cycles=1
profile=0
for option in "$@"; do
    case "$option" in
        --profile) profile=1 ;;
        --windows) windows=1 ;;
        --workspace-cycles=*)
            cycles=${option#*=}
            [[ "$cycles" =~ ^[1-9][0-9]*$ ]] || { echo "Expected a positive workspace cycle count" >&2; exit 2; }
            windows=1 ;;
        *) echo "Usage: $0 [--profile] [--windows] [--workspace-cycles=N]" >&2; exit 2 ;;
    esac
done
tv=${TROVE_VERIFY_BIN:-native/TroveMac/.build/release/TroveVerify}
out=$(mktemp -d "${TMPDIR:-/tmp}/TroveWorkflows.XXXXXXXX")
echo "Reports: $out"
export TROVE_STATE_DIR="$out/state"
mkdir -p "$TROVE_STATE_DIR"
if [[ -z "${TROVE_VERIFY_APP:-}" && -d dist/TroveNative-Dev.app ]]; then
    export TROVE_VERIFY_APP="$PWD/dist/TroveNative-Dev.app"
fi
for language in zh-Hans en; do
    "$tv" --workspace --out "$out/controls-$language" -trove.l10n.languagePreference "$language" 2>&1 | tee "$out/workspace-$language.log"
done
"$tv" --e2e-suite --suite all --out "$out/flows.json" > "$out/flows.log"
if (( windows )); then
    # The only media here are controls rendered by the synthetic fixture above.
    cli="${TROVE_VERIFY_APP:?Set TROVE_VERIFY_APP to a local app bundle}/Contents/MacOS/trove"
    mkdir "$out/empty" "$out/png"
    for part in {1..8}; do
        cp -R "$out/controls-zh-Hans" "$out/png/batch-$part"
    done
    lib="$out/Controls.trovelib"
    "$cli" migrate --inplace --from "$out/empty" --to "$lib" --no-ai-cache --json > "$out/create.json"
    "$cli" import --lib "$lib" "$out/png" --tree --json > "$out/import.json"
    python3 -c 'import sys,json; sys.exit(json.load(open(sys.argv[1]))["imported"] == 0)' "$out/import.json"
    "$tv" --live-ui-test --day0 "$out/day0" > "$out/day0.log" || result=$?
    "$tv" --live-ui-test "$lib" "$out/live" --workspace-cycles "$cycles" > "$out/live.log" || result=$?
fi
if (( profile )); then
    for round in 1 2 3; do
        "$tv" --work-records --out "$out/records-$round.json" > "$out/records-$round.log" || result=$?
        "$tv" --scale-500k-stress --profile-wall --items 500000 --out "$out/wall-$round.json" > "$out/wall-$round.log" || result=$?
    done
fi
report_args=("$out")
if (( windows )); then report_args+=(--windows); fi
if (( profile )); then report_args+=(--profile); fi
python3 -X utf8 tools/report_workflows.py "${report_args[@]}" > "$out/summary.json" || result=$?
exit "$result"
