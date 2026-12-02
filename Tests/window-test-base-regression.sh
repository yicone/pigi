#!/bin/bash
# Regression for Tests/window-test-base.sh: validator policy, byte-exact socket
# length checks (incl. CJK byte-vs-char), fallback lifecycle, and real
# list-translation-window.sh rejection behaviour — all on synthetic dirs.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/Tests/window-test-base.sh"

fails=0
check() { # check <label> <expected 0|1> <actual rc>
  if [[ "$3" == "$2" ]]; then echo "PASS: $1"; else echo "FAIL: $1 (want rc=$2 got rc=$3)"; fails=$((fails+1)); fi
}
expect() { # expect <label> <0|1> <command...>
  local label="$1" want="$2"; shift 2
  "$@" >/dev/null 2>&1; check "$label" "$want" $?
}
expect_output() { # expect_output <label> <regex> <command...>
  local label="$1" re="$2"; shift 2
  local out; out="$("$@" 2>&1)"; local rc=$?
  if [[ $rc -eq 0 && $out =~ $re ]]; then echo "PASS: $label"; else echo "FAIL: $label (rc=$rc out='$out')"; fails=$((fails+1)); fi
}

# Short root: the resolved base must stay under ~44 bytes for the socket fit,
# so the fixture root itself has to be short (real TMPDIR can be deep).
ROOTDIR="$(mktemp -d /private/tmp/wtb.XXXXXX)"
PROOT=""
trap 'rm -rf "$ROOTDIR" ${PROOT:+"$PROOT"}' EXIT
FAKE_HOME="$ROOTDIR/home"
mkdir -m 0700 "$FAKE_HOME"
RROOT="$(cd "$ROOTDIR" && pwd -P)"
TB=$(window_test_sock_tail_bytes)
# Resolved base must satisfy: bytes + 15 + TB + 1 <= 104  =>  bytes <= 104-16-TB
LIMIT=$((104 - 16 - TB))
echo "socket-tail-bytes=$TB base-byte-limit=$LIMIT"

mk() { local d="$1" m="$2"; mkdir -m "$m" "$d"; }

# Craft a directory whose resolved path has exactly N bytes.
mk_len() {
  local want="$1" n
  n=$((want - ${#RROOT} - 1))
  if (( n < 1 )); then echo "mk_len: root too long for target $want" >&2; exit 2; fi
  local name; name=$(python3 -c "print('x'*$n)")
  mkdir -m 0700 "$RROOT/$name"
  echo "$RROOT/$name"
}

# --- validator: permissions / symlinks / ownership ---
mk "$ROOTDIR/p0700" 0700; expect "0700 dir accepted" 0 window_test_base_valid "$ROOTDIR/p0700"
mk "$ROOTDIR/p0755" 0755; expect "0755 dir rejected" 1 window_test_base_valid "$ROOTDIR/p0755"
mk "$ROOTDIR/p0777" 0777; expect "0777 dir rejected" 1 window_test_base_valid "$ROOTDIR/p0777"
ln -s "$ROOTDIR/p0700" "$ROOTDIR/link-ok";  expect "symlink->0700 rejected" 1 window_test_base_valid "$ROOTDIR/link-ok"
ln -s "$ROOTDIR/p0777" "$ROOTDIR/link-bad"; expect "symlink->0777 rejected" 1 window_test_base_valid "$ROOTDIR/link-bad"
expect "/Library (not ours) rejected" 1 window_test_base_valid /Library
expect "absent path rejected" 1 window_test_base_valid "$ROOTDIR/absent"

# --- validator: protected roots (synthetic HOME, kept short so byte-limit
# does not mask the prefix policy) ---
PROOT="$(mktemp -d /private/tmp/wth.XXXXXX)"
P="$PROOT/Library/Preferences"; mkdir -m 0700 -p "$P"
expect "HOME/Library/Preferences rejected" 1 env HOME="$PROOT" bash -c 'source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_base_valid "$1"' _ "$P"
P2="$PROOT/Library/Preferences2"; mkdir -m 0700 -p "$P2"
expect "Preferences2 sibling accepted" 0 env HOME="$PROOT" bash -c 'source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_base_valid "$1"' _ "$P2"
PIN="$P/in"; mkdir -m 0700 "$PIN"
expect "inside Preferences rejected" 1 env HOME="$PROOT" bash -c 'source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_base_valid "$1"' _ "$PIN"
C="$PROOT/Library/Containers"; mkdir -m 0700 "$C"
expect "HOME/Library/Containers rejected" 1 env HOME="$PROOT" bash -c 'source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_base_valid "$1"' _ "$C"
K="$PROOT/Library/Keychains"; mkdir -m 0700 "$K"
expect "HOME/Library/Keychains rejected" 1 env HOME="$PROOT" bash -c 'source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_base_valid "$1"' _ "$K"
AP="$PROOT/Library/Application Support/pigi"; mkdir -m 0700 -p "$AP"
expect "Application Support/pigi rejected" 1 env HOME="$PROOT" bash -c 'source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_base_valid "$1"' _ "$AP"

# --- byte-exact socket length ---
ok_dir=$(mk_len "$LIMIT")
expect "base at exact byte limit accepted" 0 window_test_base_valid "$ok_dir"
over_dir=$(mk_len $((LIMIT+1)))
expect "base at byte limit+1 rejected" 1 window_test_base_valid "$over_dir"
# 108-byte total: resolved base so that base+15+TB+1 = 108
d108=$(mk_len $((108 - 15 - TB - 1)))
expect "108-byte socket path rejected" 1 window_test_base_valid "$d108"
# CJK: char count would pass the old ${#} rule, byte count must not.
cjk_name=$(python3 - "$RROOT" "$LIMIT" <<'PY'
import os, sys
root, limit = sys.argv[1], int(sys.argv[2])
for n in range(1, 200):
    path = root + "/" + "测" * n
    if len(path) <= limit and len(os.fsencode(path)) > limit:
        print("测" * n); break
else:
    sys.exit("no CJK name fits chars<=%d<bytes under %s" % (limit, root))
PY
) || exit 2
mkdir -m 0700 "$RROOT/$cjk_name"
expect "CJK base (chars fit, bytes exceed) rejected" 1 window_test_base_valid "$RROOT/$cjk_name"

# --- select_base policy ---
echo "--- selection ---"
expect_output "explicit PIGI_TEST_TMPDIR accepted" '^PIGI_TEST_TMPDIR ' \
  env TMPDIR= PIGI_TEST_TMPDIR="$ROOTDIR/p0700" bash -c 'source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_select_base'
expect "absent PIGI_TEST_TMPDIR hard-fails" 1 \
  env TMPDIR= PIGI_TEST_TMPDIR="$ROOTDIR/absent" bash -c 'source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_select_base'
expect "0755 PIGI_TEST_TMPDIR hard-fails" 1 \
  env TMPDIR= PIGI_TEST_TMPDIR="$ROOTDIR/p0755" bash -c 'source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_select_base'
expect "symlink PIGI_TEST_TMPDIR hard-fails" 1 \
  env TMPDIR= PIGI_TEST_TMPDIR="$ROOTDIR/link-ok" bash -c 'source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_select_base'
expect_output "valid TMPDIR chosen" '^TMPDIR ' \
  env PIGI_TEST_TMPDIR= HOME="$FAKE_HOME" TMPDIR="$ROOTDIR/p0700" bash -c 'source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_select_base'
expect_output "bad TMPDIR falls through to fallback (created=1)" '^fallback .* 1$' \
  env PIGI_TEST_TMPDIR= HOME="$ROOTDIR/h2" TMPDIR="$ROOTDIR/p0755" bash -c 'h="$1"; mkdir -m 0700 "$h"; source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_select_base' _ "$ROOTDIR/h2"
[[ -d "$ROOTDIR/h2/.pigi-test-tmp" && $(stat -f %Lp "$ROOTDIR/h2/.pigi-test-tmp") == 700 ]] \
  && echo "PASS: absent fallback created mode 0700" || { echo "FAIL: fallback not created 0700"; fails=$((fails+1)); }
expect "unsafe pre-existing fallback hard-fails" 1 \
  env PIGI_TEST_TMPDIR= HOME="$ROOTDIR/h3" TMPDIR="$ROOTDIR/p0755" bash -c 'h="$1"; mkdir -m 0755 -p "$h"; mkdir -m 0755 "$h/.pigi-test-tmp"; source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_select_base' _ "$ROOTDIR/h3"
[[ -d "$ROOTDIR/h3/.pigi-test-tmp" && $(stat -f %Lp "$ROOTDIR/h3/.pigi-test-tmp") == 755 ]] \
  && echo "PASS: rejected 0755 fallback left at 0755" || { echo "FAIL: rejected 0755 fallback mutated"; fails=$((fails+1)); }
expect "symlink pre-existing fallback hard-fails" 1 \
  env PIGI_TEST_TMPDIR= HOME="$ROOTDIR/h4" TMPDIR="$ROOTDIR/p0755" bash -c 'h="$1"; mkdir -m 0700 -p "$h/real"; ln -s "$h/real" "$h/.pigi-test-tmp"; source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_select_base' _ "$ROOTDIR/h4"
[[ -L "$ROOTDIR/h4/.pigi-test-tmp" ]] \
  && echo "PASS: rejected symlink fallback untouched" || { echo "FAIL: symlink fallback mutated"; fails=$((fails+1)); }
expect_output "pre-existing 0700 fallback used (created=0)" '^fallback .* 0$' \
  env PIGI_TEST_TMPDIR= HOME="$ROOTDIR/h5" TMPDIR="$ROOTDIR/p0755" bash -c 'h="$1"; mkdir -m 0700 -p "$h/.pigi-test-tmp"; source "'"$ROOT"'/Tests/window-test-base.sh"; window_test_select_base' _ "$ROOTDIR/h5"

# --- real-script rejection runs (fail before build/harness) ---
echo "--- real script rejection ---"
real_reject() { # <label> <pigibase>
  local label="$1" pigibase="$2"
  local ev="$ROOTDIR/ev-$label" log="$ROOTDIR/log-$label.txt"
  env HOME="$FAKE_HOME" TMPDIR="$ROOTDIR" PIGI_TEST_TMPDIR="$pigibase" \
      bash "$ROOT/Tests/list-translation-window.sh" "$ev" >"$log" 2>&1
  local rc=$?
  [[ $rc -eq 1 ]] && echo "PASS: $label exit 1" || { echo "FAIL: $label rc=$rc"; fails=$((fails+1)); }
  grep -q "FAIL: PIGI_TEST_TMPDIR" "$log" && echo "PASS: $label rejection message" || { echo "FAIL: $label no rejection message"; fails=$((fails+1)); }
  ! grep -q "test home base:" "$log" && echo "PASS: $label no base line" || { echo "FAIL: $label printed base line"; fails=$((fails+1)); }
  ! grep -q "PASS:" "$log" && echo "PASS: $label harness never started" || { echo "FAIL: $label harness ran"; fails=$((fails+1)); }
  [[ -z "$(find "$ROOTDIR" \( -name 'lw.*' -o -name 'pigi-list-window.*' \) -print -quit)" ]] \
    && echo "PASS: $label no run/build dirs" || { echo "FAIL: $label leftover dirs"; fails=$((fails+1)); }
}
long_dir=$(mk_len $((LIMIT+10)))
real_reject "overlong-ascii" "$long_dir"
cjk_long=$(python3 - "$RROOT" "$LIMIT" <<'PY'
import os, sys
root, limit = sys.argv[1], int(sys.argv[2])
n = 1
while len(os.fsencode(root + "/" + "長" * n)) <= limit and n < 200:
    n += 1
print("長" * n)
PY
)
mkdir -m 0700 "$RROOT/$cjk_long"
real_reject "overlong-cjk" "$RROOT/$cjk_long"

echo "== window-test-base regression: $fails failures =="
[[ $fails -eq 0 ]]
