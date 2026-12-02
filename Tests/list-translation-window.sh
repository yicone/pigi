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
TEST_BUILD=""
RUN_DIR=""
FALLBACK_BASE=""
PIGI_TEST_SUITE="pigi-tests.list-translation-window.$(uuidgen)"
export PIGI_TEST_SUITE

source "$ROOT/Tests/window-test-base.sh"

cleanup() {
  local status=$? rc
  if [[ -n "${RUN_DIR:-}" ]]; then rm -rf "$RUN_DIR"; fi
  if [[ -n "${TEST_BUILD:-}" ]]; then rm -rf "$TEST_BUILD"; fi
  if [[ "${FALLBACK_CREATED:-0}" == 1 && -n "${FALLBACK_BASE:-}" ]]; then
    rmdir "$FALLBACK_BASE" 2>/dev/null || true
  fi
  if [[ "${PIGI_TEST_SUITE:-}" == pigi-tests.list-translation-window.* ]]; then
    /usr/bin/defaults delete "$PIGI_TEST_SUITE" 2>/dev/null || true
    rc=0
    isolate_support_domain_empty "$PIGI_TEST_SUITE" || rc=$?
    case "$rc" in
      0) ;;
      2) echo "FAIL: could not verify disposable suite removal" >&2; status=1 ;;
      *) echo "FAIL: disposable suite still holds keys after cleanup" >&2; status=1 ;;
    esac
  fi
  exit "$status"
}
trap cleanup EXIT

FALLBACK_CREATED=0
selection=""
if ! selection="$(window_test_select_base)"; then
  exit 1
fi
base_kind="${selection%% *}"
FALLBACK_CREATED="${selection##* }"
resolved_base="${selection#* }"
resolved_base="${resolved_base% *}"
if [[ "$base_kind" == fallback ]]; then
  FALLBACK_BASE="$resolved_base"
  echo "fallback: created=${FALLBACK_CREATED}"
fi
RUN_DIR="$(mktemp -d "$resolved_base/lw.XXXXXX")"
resolved_run="$(cd "$RUN_DIR" && pwd -P)"
RUN_HOME="$resolved_run/home"
if ! window_test_sock_path_fits "$RUN_HOME"; then
  echo "FAIL: agent.sock path exceeds the 104-byte unix socket limit; set PIGI_TEST_TMPDIR to a safe short directory" >&2
  exit 1
fi
echo "test home base: kind=${base_kind} resolved-path-bytes=$(window_test_path_bytes "$resolved_base")"
TEST_BUILD="$(mktemp -d "${TMPDIR:-/tmp}/pigi-list-window.XXXXXX")"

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
