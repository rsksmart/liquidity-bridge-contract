#!/usr/bin/env bash
#
# Verifies that production bytecode is reproducible: the project is built twice, once
# in place and once from a copy at a different absolute path, and the per-contract
# sha256 digests of creation + runtime bytecode must match. Also asserts that every
# production contract was compiled with a single solc version (optionally pinned).
#
# Env:
#   EXPECTED_SOLC  optional solc version every production contract must use (e.g. 0.8.25)
#   SRC_DIR        production sources dir (default src)
#   OUT_DIR        forge artifacts dir (default out)
#   PRODUCTION_EXCLUDE  ERE matched against source paths to skip (default: legacy/test/interfaces)
set -euo pipefail
export LC_ALL=C   # locale-independent sort/compare

echo "================ BYTECODE DETERMINISM CHECK ================"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

EXPECTED_SOLC="${EXPECTED_SOLC:-}"
SRC_DIR="${SRC_DIR:-src}"; SRC_DIR="${SRC_DIR%/}"
OUT_DIR="${OUT_DIR:-out}"; OUT_DIR="${OUT_DIR%/}"
PRODUCTION_EXCLUDE="${PRODUCTION_EXCLUDE:-^${SRC_DIR}/(legacy|test|test-contracts|interfaces)/}"

# ---- preconditions ---------------------------------------------------------
for bin in jq forge tar; do
    command -v "$bin" >/dev/null 2>&1 || { echo "::error::'$bin' is required"; exit 1; }
done

if command -v sha256sum >/dev/null 2>&1; then
    SHA() { sha256sum | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
    SHA() { shasum -a 256 | awk '{print $1}'; }
else
    echo "::error::need sha256sum or shasum"; exit 1
fi

# Dependencies are resolved from node_modules via remappings (see foundry.toml)
if [ ! -d node_modules/@openzeppelin ]; then
    echo "::error::node_modules is missing; run 'npm ci' first"; exit 1
fi

FORGE_USE=()
[ -n "$EXPECTED_SOLC" ] && FORGE_USE=(--use "$EXPECTED_SOLC")

echo "forge: $(forge --version | head -n1)" >&2

# ---- helpers ---------------------------------------------------------------

# Clean + build the project rooted at $1 (pinned solc if configured)
build_in() {
    local where="$1" log
    log="$(mktemp)"
    echo "Building in ${where} ..." >&2
    if ! ( cd "$where" \
        && forge clean >/dev/null \
        && forge build ${FORGE_USE[@]+"${FORGE_USE[@]}"} >"$log" 2>&1 ); then
        cat "$log" >&2
        rm -f "$log"
        echo "::error::forge build failed in ${where}" >&2
        exit 1
    fi
    rm -f "$log"
}

# Write a deterministic per-contract digest for the project rooted at $1 into $2
# Each line: "<src>:<name>\t<solcVersion>\t<sha256(creation)>\t<sha256(runtime)>"
collect_digest() {
    local base="$1" digest_file="$2" raw
    raw="$(mktemp)"
    : > "$digest_file"

    # One jq pass over every artifact: "<src>\t<name>\t<solc>\t<creation>\t<runtime>"
    # shellcheck disable=SC2016  # \$vars below are jq variables
    find "${base}/${OUT_DIR}" -type f -name '*.json' -not -path "${base}/${OUT_DIR}/build-info/*" -print0 \
        | xargs -0 jq -r '
            (.metadata.settings.compilationTarget // {} | to_entries[0] // empty) as $t
            | (.bytecode.object // "" | ltrimstr("0x")) as $creation
            | (.deployedBytecode.object // "" | ltrimstr("0x")) as $runtime
            | select($creation != "" or $runtime != "")
            | [$t.key, $t.value, (.metadata.compiler.version // ""), $creation, $runtime] | @tsv' \
        | awk -F'\t' -v src="^${SRC_DIR}/" -v ex="$PRODUCTION_EXCLUDE" '$1 ~ src && $1 !~ ex' > "$raw"

    local src name ver creation runtime
    while IFS=$'\t' read -r src name ver creation runtime; do
        printf '%s\t%s\t%s\t%s\n' "${src}:${name}" "$ver" \
            "$(printf '%s' "$creation" | SHA)" "$(printf '%s' "$runtime" | SHA)" >> "$digest_file"
    done < "$raw"
    rm -f "$raw"

    sort -u -o "$digest_file" "$digest_file"   # ordering independent of FS traversal

    if [ ! -s "$digest_file" ]; then
        echo "::error::no production contracts discovered under ${SRC_DIR}/ in ${base}" >&2
        exit 1
    fi
}

# Assert a single solc version across production contracts (+ optional pin)
assert_solc() {
    local digest_file="$1" versions count
    versions="$(cut -f2 "$digest_file" | sort -u)"
    count="$(printf '%s\n' "$versions" | grep -c . || true)"
    if [ "$count" -ne 1 ]; then
        echo "::error::multiple solc versions across production contracts:" >&2
        printf '  %s\n' "$versions" >&2
        exit 1
    fi
    if [ -n "$EXPECTED_SOLC" ]; then
        case "$versions" in
            "$EXPECTED_SOLC"|"$EXPECTED_SOLC"+*) : ;;
            *) echo "::error::solc ${versions} != expected ${EXPECTED_SOLC}" >&2; exit 1 ;;
        esac
    fi
    echo "solc: ${versions} ($(grep -c . "$digest_file") production contracts)" >&2
}

# ---- run -------------------------------------------------------------------
ALT_ROOT="$(mktemp -d)"
DIGEST_A="$(mktemp)"
DIGEST_B="$(mktemp)"
trap 'rm -rf "$ALT_ROOT" "$DIGEST_A" "$DIGEST_B"' EXIT

# Top-level paths that do not affect compilation. Anchored to the repo root so that
# nested directories with the same name (e.g. inside lib/ or node_modules/) are kept.
# node_modules is NOT excluded: foundry.toml remaps OpenZeppelin and @rsksmart into it.
COPY_EXCLUDE=(
    "$OUT_DIR"
    cache
    broadcast
    build
    coverage
    coverage.json
    lcov.info
    .git
    .venv
    .DS_Store
)

TAR_EXCLUDE_ARGS=()
for pattern in "${COPY_EXCLUDE[@]}"; do
    TAR_EXCLUDE_ARGS+=(--exclude="./${pattern}")
done

echo "Replicating working tree to ${ALT_ROOT} ..." >&2
tar -c -C "$ROOT" "${TAR_EXCLUDE_ARGS[@]}" . | tar -x -C "$ALT_ROOT"

build_in "$ROOT"
collect_digest "$ROOT" "$DIGEST_A"
assert_solc "$DIGEST_A"

build_in "$ALT_ROOT"
collect_digest "$ALT_ROOT" "$DIGEST_B"

HASH_A="$(SHA < "$DIGEST_A")"
HASH_B="$(SHA < "$DIGEST_B")"
echo "Digest (pass 1, ${ROOT}):     ${HASH_A}"
echo "Digest (pass 2, ${ALT_ROOT}): ${HASH_B}"

if [ "$HASH_A" != "$HASH_B" ]; then
    echo "::error::bytecode is not reproducible across independent build paths" >&2
    echo "---- per-contract digest diff (name<TAB>solc<TAB>sha(creation)<TAB>sha(runtime)) ----" >&2
    diff -u "$DIGEST_A" "$DIGEST_B" >&2 || true
    exit 1
fi

echo "Bytecode determinism check passed"
