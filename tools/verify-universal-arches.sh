#!/bin/bash
# Fail-closed check that a Mach-O binary contains both arm64 and x86_64.
# Uses `lipo -archs` because some toolchains reject
# `lipo <file> -verify_arch arm64 x86_64` even when both slices are present.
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

ARCHS_NORM="$(printf '%s' "$ARCHS_RAW" | tr '\n\t' '  ' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/[[:space:]][[:space:]]*/ /g')"
[ -n "$ARCHS_NORM" ] || fail "lipo -archs produced empty output for $BIN"

have_arm64=0
have_x86_64=0
# Split on spaces only; disable globbing so unexpected tokens stay intact.
set -f
# shellcheck disable=SC2086
set -- $ARCHS_NORM
set +f
for token in "$@"; do
  case "$token" in
    *[!A-Za-z0-9_]*)
      fail "lipo -archs produced invalid output: $ARCHS_RAW"
      ;;
  esac
  [ "$token" = arm64 ] && have_arm64=1
  [ "$token" = x86_64 ] && have_x86_64=1
done

[ "$have_arm64" -eq 1 ] || fail "missing arm64 (lipo -archs: $ARCHS_NORM)"
[ "$have_x86_64" -eq 1 ] || fail "missing x86_64 (lipo -archs: $ARCHS_NORM)"
