#!/bin/bash
# Fail-closed check that a Mach-O binary contains both arm64 and x86_64.
# Uses `lipo -archs` because some toolchains reject
# `lipo <file> -verify_arch arm64 x86_64` even when both slices are present.
# Compare the raw captured bytes; do not load stdout into a shell string,
# because command substitution drops NUL and can hide illegal output.
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <mach-o>" >&2
  exit 2
fi

BIN="$1"
LIPO_BIN="${PIGI_LIPO:-lipo}"

fail() {
  echo "universal arch check failed: $*" >&2
  exit 1
}

[ -e "$BIN" ] || fail "missing file: $BIN"
[ -f "$BIN" ] || fail "not a regular file: $BIN"

if [ -x "$LIPO_BIN" ]; then
  :
elif command -v "$LIPO_BIN" >/dev/null 2>&1; then
  :
else
  fail "lipo not found: $LIPO_BIN"
fi

RAW_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pigi-universal-arches.XXXXXX")" || fail "could not create temp dir"
trap 'rm -rf "$RAW_DIR"' EXIT
RAW="$RAW_DIR/archs.raw"

STATUS=0
"$LIPO_BIN" -archs "$BIN" >"$RAW" || STATUS=$?
if [ "$STATUS" -ne 0 ]; then
  fail "lipo -archs exited $STATUS for $BIN"
fi

if [ ! -s "$RAW" ]; then
  fail "lipo -archs produced empty output for $BIN"
fi

# Exact allowed payloads, including the trailing LF emitted by lipo -archs.
printf 'arm64 x86_64' >"$RAW_DIR/allow-arm64-first"
printf 'x86_64 arm64' >"$RAW_DIR/allow-x86-first"
printf 'arm64 x86_64\n' >"$RAW_DIR/allow-arm64-first-lf"
printf 'x86_64 arm64\n' >"$RAW_DIR/allow-x86-first-lf"

if cmp -s "$RAW" "$RAW_DIR/allow-arm64-first" \
  || cmp -s "$RAW" "$RAW_DIR/allow-x86-first" \
  || cmp -s "$RAW" "$RAW_DIR/allow-arm64-first-lf" \
  || cmp -s "$RAW" "$RAW_DIR/allow-x86-first-lf"; then
  exit 0
fi

RAW_HEX="$(od -An -tx1 "$RAW" | tr -d ' \n')"
fail "lipo -archs produced invalid output (hex: $RAW_HEX)"
