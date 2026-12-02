#!/bin/bash
# PIGI_TEST_SUITE is generated here and handed to the harness; the harness-side
# PIGI_WINDOW_FAULT / PIGI_WINDOW_WATCHDOG_SECONDS hooks exist only to produce
# acceptance evidence for the exit-path cleanup below.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/Tests/isolate-support.sh"
isolate_support_begin "$0" "$@"
EVIDENCE="${1:-$ROOT/../list-translation-evidence}"
mkdir -p "$EVIDENCE"
TEST_BUILD="$(mktemp -d "${TMPDIR:-/tmp}/pigi-list-window.XXXXXX")"
RUN_DIR=""
FALLBACK_BASE=""
PIGI_TEST_SUITE="pigi-tests.list-translation-window.$(uuidgen)"
export PIGI_TEST_SUITE

SOCK_TAIL="/Library/Application Support/pigi/agent.sock"

# 0 = domain absent or has no keys, 1 = keys remain, 2 = cannot determine
domain_is_empty() {
  python3 - "$1" <<'PY'
import plistlib, subprocess, sys
try:
    proc = subprocess.run(["/usr/bin/defaults", "export", sys.argv[1], "-"],
                          capture_output=True, timeout=15)
except (OSError, subprocess.TimeoutExpired):
    sys.exit(2)
if proc.returncode != 0 or not proc.stdout:
    sys.exit(2)
try:
    domain = plistlib.loads(proc.stdout)
except Exception:
    sys.exit(2)
sys.exit(0 if isinstance(domain, dict) and not domain else 1)
PY
}

# A base fits when <resolved base>/lw.XXXXXX/home + SOCK_TAIL + NUL stays
# within the 104-byte unix socket limit: len(base) + 15 + len(SOCK_TAIL) + 1.
base_fits() {
  local base="$1" resolved
  resolved="$(cd "$base" 2>/dev/null && pwd -P)" || return 1
  [[ $(( ${#resolved} + 15 + ${#SOCK_TAIL} + 1 )) -le 104 ]]
}

# The fallback must be a real directory owned by this user, not a symlink, and
# outside the sandbox deny set (real pigi data and protected Library roots).
fallback_ok() {
  local base="$1" resolved home
  [[ -d "$base" && ! -L "$base" && -O "$base" ]] || return 1
  resolved="$(cd "$base" && pwd -P)"
  home="$(cd "$HOME" && pwd -P)"
  case "$resolved" in
    "$home/Library/Preferences"* | "$home/Library/Containers"* | \
    "$home/Library/Keychains"* | "$home/Library/Application Support/pigi"* ) return 1 ;;
  esac
  base_fits "$base"
}

cleanup() {
  local status=$? rc
  if [[ -n "${RUN_DIR:-}" ]]; then rm -rf "$RUN_DIR"; fi
  if [[ -n "${TEST_BUILD:-}" ]]; then rm -rf "$TEST_BUILD"; fi
  if [[ -n "${FALLBACK_BASE:-}" ]]; then rmdir "$FALLBACK_BASE" 2>/dev/null || true; fi
  if [[ "${PIGI_TEST_SUITE:-}" == pigi-tests.list-translation-window.* ]]; then
    /usr/bin/defaults delete "$PIGI_TEST_SUITE" 2>/dev/null || true
    rc=0
    domain_is_empty "$PIGI_TEST_SUITE" || rc=$?
    case "$rc" in
      0) ;;
      2) echo "FAIL: could not verify disposable suite removal" >&2; status=1 ;;
      *) echo "FAIL: disposable suite still holds keys after cleanup" >&2; status=1 ;;
    esac
  fi
  exit "$status"
}
trap cleanup EXIT

base_kind=""
if [[ -n "${PIGI_TEST_TMPDIR:-}" ]]; then
  mkdir -p "$PIGI_TEST_TMPDIR"
  if ! base_fits "$PIGI_TEST_TMPDIR"; then
    echo "FAIL: PIGI_TEST_TMPDIR is too long for a 104-byte unix socket path" >&2
    exit 1
  fi
  base="$PIGI_TEST_TMPDIR"
  base_kind="PIGI_TEST_TMPDIR"
elif [[ -n "${TMPDIR:-}" ]] && [[ -d "$TMPDIR" ]] && base_fits "$TMPDIR"; then
  base="$TMPDIR"
  base_kind="TMPDIR"
else
  FALLBACK_BASE="$HOME/.pigi-test-tmp"
  if [[ -L "$FALLBACK_BASE" ]] || [[ -e "$FALLBACK_BASE" && ! -d "$FALLBACK_BASE" ]]; then
    echo "FAIL: fallback test base exists but is not a plain directory; set PIGI_TEST_TMPDIR to a short path" >&2
    exit 1
  fi
  mkdir -p -m 0700 "$FALLBACK_BASE"
  if ! fallback_ok "$FALLBACK_BASE"; then
    echo "FAIL: fallback test base is not a safe short directory; set PIGI_TEST_TMPDIR to a short path" >&2
    exit 1
  fi
  base="$FALLBACK_BASE"
  base_kind="fallback"
fi
resolved_base="$(cd "$base" && pwd -P)"
RUN_DIR="$(mktemp -d "$resolved_base/lw.XXXXXX")"
resolved_run="$(cd "$RUN_DIR" && pwd -P)"
RUN_HOME="$resolved_run/home"
if [[ $(( ${#RUN_HOME} + ${#SOCK_TAIL} + 1 )) -gt 104 ]]; then
  echo "FAIL: agent.sock path exceeds the 104-byte unix socket limit; set PIGI_TEST_TMPDIR to a short path" >&2
  exit 1
fi
echo "test home base: kind=${base_kind} resolved-path-length=${#resolved_base}"

before=""
if ! before="$(isolate_support_real_prefs_fingerprint)"; then
  echo "FAIL: cannot read real one.yic.pigi translation preferences; refusing to run" >&2
  exit 1
fi

SOURCES=()
for source in "$ROOT/Pigi/"*.swift; do
    case "$source" in
        */PigiApp.swift|*/MailCache.swift) ;;
        *) SOURCES+=("$source") ;;
    esac
done
while IFS= read -r source; do
    case "$source" in
        */Keychain.swift) ;;
        *) SOURCES+=("$source") ;;
    esac
done < <(find "$ROOT/Sources/PigiCore" -name '*.swift' | sort)
isolate_support_swiftc -swift-version 5 -O -D PIGI_REGRESSION -parse-as-library \
    -target "$(uname -m)-apple-macosx15.0" -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
    "${SOURCES[@]}" -lsqlite3 -lz "$ROOT/Tests/AgentServiceTests/RealPreferencesFingerprint.swift" \
    "$ROOT/Tests/ListTranslationWindowRegression.swift" \
    -o "$TEST_BUILD/list-translation-window"
status=0
isolate_support_env "$RUN_HOME" -- "$TEST_BUILD/list-translation-window" "$EVIDENCE" || status=$?
after=""
if ! after="$(isolate_support_real_prefs_fingerprint)"; then
    echo "FAIL: cannot read real one.yic.pigi translation preferences after the run" >&2
    status=1
elif [[ "$after" != "$before" ]]; then
    echo "FAIL: real one.yic.pigi translation preferences changed" >&2
    status=1
fi
if [[ "$status" -eq 0 ]]; then
    isolated="$RUN_HOME/Library/Application Support/pigi/translations.db"
    if [[ -e "$isolated" ]]; then
        echo "FAIL: shared translations.db was created; the window harness must use the injected cache" >&2
        status=1
    fi
fi
exit "$status"
