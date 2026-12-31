#!/bin/bash
# Regression for fail-closed universal arch checks used by the Proton helper build.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/Tests/isolate-support.sh"
isolate_support_begin "$0" "$@"

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/pigi-arch-check.XXXXXX")"
trap 'rm -rf "$WORKDIR"' EXIT
VERIFY="$ROOT/tools/verify-universal-arches.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

expect_ok() {
  local label="$1"
  shift
  if ! "$@"; then
    fail "$label should have succeeded"
  fi
}

expect_fail() {
  local label="$1"
  shift
  local status=0
  "$@" >/dev/null 2>"$WORKDIR/stderr" || status=$?
  if [ "$status" -eq 0 ]; then
    fail "$label should have failed closed"
  fi
}

printf 'int main(void){return 0;}\n' > "$WORKDIR/t.c"
clang -arch arm64 -o "$WORKDIR/arm64" "$WORKDIR/t.c"
clang -arch x86_64 -o "$WORKDIR/x86_64" "$WORKDIR/t.c"
lipo -create "$WORKDIR/arm64" "$WORKDIR/x86_64" -output "$WORKDIR/universal"
printf 'not-a-mach-o\n' > "$WORKDIR/invalid"

expect_ok "universal binary" bash "$VERIFY" "$WORKDIR/universal"
expect_fail "arm64-only binary" bash "$VERIFY" "$WORKDIR/arm64"
expect_fail "x86_64-only binary" bash "$VERIFY" "$WORKDIR/x86_64"
expect_fail "missing file" bash "$VERIFY" "$WORKDIR/missing"
expect_fail "invalid mach-o" bash "$VERIFY" "$WORKDIR/invalid"

mkdir -p "$WORKDIR/mock"
cat > "$WORKDIR/mock/lipo-fail" <<'EOF'
#!/bin/bash
echo "mock lipo failed" >&2
exit 7
EOF
cat > "$WORKDIR/mock/lipo-empty" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$WORKDIR/mock/lipo-garbage" <<'EOF'
#!/bin/bash
echo 'not a mach-o file'
exit 0
EOF
cat > "$WORKDIR/mock/lipo-arm64" <<'EOF'
#!/bin/bash
echo 'arm64'
exit 0
EOF
cat > "$WORKDIR/mock/lipo-x86_64" <<'EOF'
#!/bin/bash
echo 'x86_64'
exit 0
EOF
cat > "$WORKDIR/mock/lipo-ok" <<'EOF'
#!/bin/bash
echo 'x86_64 arm64'
exit 0
EOF
cat > "$WORKDIR/mock/lipo-ok-reversed" <<'EOF'
#!/bin/bash
echo 'arm64 x86_64'
exit 0
EOF
cat > "$WORKDIR/mock/lipo-error-plus-arches" <<'EOF'
#!/bin/bash
printf '%s\n' 'ERROR arm64 x86_64'
exit 0
EOF
cat > "$WORKDIR/mock/lipo-bogus-plus-arches" <<'EOF'
#!/bin/bash
printf '%s\n' 'arm64 x86_64 bogus'
exit 0
EOF
cat > "$WORKDIR/mock/lipo-multiline-diagnostic" <<'EOF'
#!/bin/bash
printf '%s\n' 'arm64 x86_64' 'not valid'
exit 0
EOF
# Real NUL bytes: after an arch name, inside an arch name, and at end of output.
printf '#!/bin/bash\nprintf %%b %s\n' "'arm64\\000 x86_64'" > "$WORKDIR/mock/lipo-nul-between"
printf '#!/bin/bash\nprintf %%b %s\n' "'ar\\000m64 x86_64'" > "$WORKDIR/mock/lipo-nul-inside"
printf '#!/bin/bash\nprintf %%b %s\n' "'arm64 x86_64\\000'" > "$WORKDIR/mock/lipo-nul-suffix"
chmod +x "$WORKDIR/mock/"*

assert_mock_hex() {
  local mock="$1" expected_hex="$2" label="$3"
  local actual_hex
  "$mock" > "$WORKDIR/emitted.raw"
  actual_hex="$(od -An -tx1 "$WORKDIR/emitted.raw" | tr -d ' \n')"
  if [ "$actual_hex" != "$expected_hex" ]; then
    fail "$label mock emitted $actual_hex, expected $expected_hex"
  fi
}

expect_fail "lipo tool failure" env PIGI_LIPO="$WORKDIR/mock/lipo-fail" bash "$VERIFY" "$WORKDIR/universal"
expect_fail "empty lipo output" env PIGI_LIPO="$WORKDIR/mock/lipo-empty" bash "$VERIFY" "$WORKDIR/universal"
expect_fail "invalid lipo output" env PIGI_LIPO="$WORKDIR/mock/lipo-garbage" bash "$VERIFY" "$WORKDIR/universal"
expect_fail "mock missing x86_64" env PIGI_LIPO="$WORKDIR/mock/lipo-arm64" bash "$VERIFY" "$WORKDIR/universal"
expect_fail "mock missing arm64" env PIGI_LIPO="$WORKDIR/mock/lipo-x86_64" bash "$VERIFY" "$WORKDIR/universal"
expect_ok "mock dual-arch output" env PIGI_LIPO="$WORKDIR/mock/lipo-ok" bash "$VERIFY" "$WORKDIR/universal"
expect_ok "mock reversed dual-arch output" env PIGI_LIPO="$WORKDIR/mock/lipo-ok-reversed" bash "$VERIFY" "$WORKDIR/universal"
expect_fail "ERROR mixed with both arches" env PIGI_LIPO="$WORKDIR/mock/lipo-error-plus-arches" bash "$VERIFY" "$WORKDIR/universal"
expect_fail "bogus mixed with both arches" env PIGI_LIPO="$WORKDIR/mock/lipo-bogus-plus-arches" bash "$VERIFY" "$WORKDIR/universal"
expect_fail "multiline diagnostic after both arches" env PIGI_LIPO="$WORKDIR/mock/lipo-multiline-diagnostic" bash "$VERIFY" "$WORKDIR/universal"
assert_mock_hex "$WORKDIR/mock/lipo-nul-between" "61726d363400207838365f3634" "NUL after arch"
assert_mock_hex "$WORKDIR/mock/lipo-nul-inside" "6172006d3634207838365f3634" "NUL inside arch"
assert_mock_hex "$WORKDIR/mock/lipo-nul-suffix" "61726d3634207838365f363400" "NUL at end"
expect_fail "NUL after arch name" env PIGI_LIPO="$WORKDIR/mock/lipo-nul-between" bash "$VERIFY" "$WORKDIR/universal"
expect_fail "NUL inside arch name" env PIGI_LIPO="$WORKDIR/mock/lipo-nul-inside" bash "$VERIFY" "$WORKDIR/universal"
expect_fail "NUL at end of output" env PIGI_LIPO="$WORKDIR/mock/lipo-nul-suffix" bash "$VERIFY" "$WORKDIR/universal"
expect_fail "missing lipo binary" env PIGI_LIPO="$WORKDIR/mock/no-such-lipo" bash "$VERIFY" "$WORKDIR/universal"

echo "verify-universal-arches regression passed"
