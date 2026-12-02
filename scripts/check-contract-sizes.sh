#!/usr/bin/env bash
#
# Fails when any production contract's runtime bytecode exceeds the quality-gate
# threshold (CONTRACT_MAX_RUNTIME_SIZE, bytes; default 20000). EIP-170 hard limit is 24576 B.
#
# Production contracts are discovered from the compiled artifacts (not file names):
# every artifact whose compilation target lives under src/ (minus PRODUCTION_EXCLUDE)
# and has non-empty runtime bytecode. Interfaces and abstract contracts are skipped.
#
# Env:
#   CONTRACT_MAX_RUNTIME_SIZE  threshold in bytes (default 20000)
#   PRODUCTION_EXCLUDE         ERE matched against the source path (default excludes legacy/test/interfaces)
#   SIZE_REPORT_FILE           optional path where a markdown report is written (used for the PR comment)
#   GITHUB_STEP_SUMMARY        set by GitHub Actions; the report is appended to the job summary
set -euo pipefail
export LC_ALL=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

MAX_RUNTIME_SIZE="${CONTRACT_MAX_RUNTIME_SIZE:-20000}"
PRODUCTION_EXCLUDE="${PRODUCTION_EXCLUDE:-^src/(legacy|test|test-contracts|interfaces)/}"
OUT_DIR="${OUT_DIR:-out}"
EIP170_LIMIT=24576
MARKER="<!-- contract-size-check -->"

if ! [[ "$MAX_RUNTIME_SIZE" =~ ^[0-9]+$ ]] || [ "$MAX_RUNTIME_SIZE" -le 0 ]; then
    echo "::error::CONTRACT_MAX_RUNTIME_SIZE must be a positive integer (got: ${MAX_RUNTIME_SIZE})"
    exit 1
fi

for bin in jq forge; do
    command -v "$bin" >/dev/null 2>&1 || { echo "::error::'$bin' is required"; exit 1; }
done

kb() { awk -v b="$1" 'BEGIN { printf "%.2f", b / 1000 }'; }
group() { awk -v n="$1" 'BEGIN { s = ""; while (length(n) > 3) { s = "," substr(n, length(n) - 2) s; n = substr(n, 1, length(n) - 3) } print n s }'; }

echo "================ CONTRACT SIZE CHECK (max ${MAX_RUNTIME_SIZE} B) ================"

BUILD_LOG="$(mktemp)"
trap 'rm -f "$BUILD_LOG"' EXIT
if ! forge build >"$BUILD_LOG" 2>&1; then
    cat "$BUILD_LOG"
    echo "::error::forge build failed"
    exit 1
fi

# "<src>\t<name>\t<runtime size in bytes>" for every deployable artifact under src/
# shellcheck disable=SC2016  # \$vars below are jq variables
SIZES="$(find "$OUT_DIR" -type f -name '*.json' -not -path "${OUT_DIR}/build-info/*" -print0 \
    | xargs -0 jq -r '
        (.metadata.settings.compilationTarget // {} | to_entries[0] // empty) as $t
        | (.deployedBytecode.object // "" | ltrimstr("0x")) as $code
        | select($code != "")
        | [$t.key, $t.value, (($code | length) / 2 | floor)] | @tsv' \
    | awk -F'\t' -v ex="$PRODUCTION_EXCLUDE" '$1 ~ /^src\// && $1 !~ ex' | sort -u)"

if [ -z "$SIZES" ]; then
    echo "::error::no production contracts found under src/ in ${OUT_DIR}/"
    exit 1
fi

OVER_ROWS=()
while IFS=$'\t' read -r src name size; do
    if [ "$size" -gt "$MAX_RUNTIME_SIZE" ]; then
        over_by=$((size - MAX_RUNTIME_SIZE))
        printf '  %-36s %6s B  OVER by %s B\n' "$name" "$size" "$over_by"
        echo "::error file=${src}::${name} runtime size is ${size} B, $(kb "$size")/$(kb "$MAX_RUNTIME_SIZE") KB (+${over_by} B over the quality-gate target; EIP-170 limit is ${EIP170_LIMIT} B)"
        OVER_ROWS+=("| \`${name}\` | $(kb "$size")/$(kb "$MAX_RUNTIME_SIZE") KB ($(group "$size")/$(group "$MAX_RUNTIME_SIZE") B) | +$(group "$over_by") B |")
    else
        printf '  %-36s %6s B\n' "$name" "$size"
    fi
done <<< "$SIZES"

if [ "${#OVER_ROWS[@]}" -eq 0 ]; then
    SUMMARY="All production contracts are within the $(kb "$MAX_RUNTIME_SIZE") KB ($(group "$MAX_RUNTIME_SIZE") B) runtime size target."
    REPORT="${MARKER}
### Contract size check :white_check_mark:

${SUMMARY}"
    STATUS=0
else
    SUMMARY="${#OVER_ROWS[@]} production contract(s) exceed the $(kb "$MAX_RUNTIME_SIZE") KB ($(group "$MAX_RUNTIME_SIZE") B) runtime size target."
    REPORT="${MARKER}
### Contract size check :x:

${SUMMARY}

| Contract | Runtime size | Over by |
|---|---|---|
$(printf '%s\n' "${OVER_ROWS[@]}")

_EIP-170 hard limit is $(group "$EIP170_LIMIT") B._"
    STATUS=1
fi

echo "$SUMMARY"
[ -n "${SIZE_REPORT_FILE:-}" ] && printf '%s\n' "$REPORT" > "$SIZE_REPORT_FILE"
[ -n "${GITHUB_STEP_SUMMARY:-}" ] && printf '%s\n' "$REPORT" >> "$GITHUB_STEP_SUMMARY"
exit "$STATUS"
