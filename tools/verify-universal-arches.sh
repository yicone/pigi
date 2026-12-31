#!/bin/bash
# Fail-closed check that a Mach-O binary contains both arm64 and x86_64.
# Uses `lipo -archs` because some toolchains reject
# `lipo <file> -verify_arch arm64 x86_64` even when both slices are present.
# Accept only a single line whose entire payload is those two arch names.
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

ARCHS_RAW=""
STATUS=0
ARCHS_RAW="$("$LIPO_BIN" -archs "$BIN")" || STATUS=$?
if [ "$STATUS" -ne 0 ]; then
  fail "lipo -archs exited $STATUS for $BIN"
fi

[ -n "$ARCHS_RAW" ] || fail "lipo -archs produced empty output for $BIN"

# Command substitution strips trailing newlines only. Any remaining newline
# means extra diagnostic text and must fail closed.
case "$ARCHS_RAW" in
  *$'\n'*)
    fail "lipo -archs produced invalid output: $ARCHS_RAW"
    ;;
esac

# Complete output grammar: exactly the two required arch names, either order,
# separated by a single space. Unknown words such as ERROR or bogus fail even
# when both required names are also present.
case "$ARCHS_RAW" in
  "arm64 x86_64"|"x86_64 arm64")
    ;;
  *)
    fail "lipo -archs produced invalid output: $ARCHS_RAW"
    ;;
esac
