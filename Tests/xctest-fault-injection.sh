#!/bin/bash
# Fault-path cleanup evidence for the XCTest layer: runs the env-gated
# IsolationFaultProbeTests once per mode and proves the disposable suites are
# gone afterwards. Everything runs inside the isolate-support sandbox profile.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/Tests/isolate-support.sh"
isolate_support_begin "$0" "$@"
WORK="${1:-$ROOT/../xctest-fault-evidence}"
mkdir -p "$WORK"
status=0

if ! before="$(isolate_support_real_prefs_fingerprint)"; then
  echo "FAIL: cannot read real one.yic.pigi translation preferences; refusing to run" >&2
  exit 1
fi

check_domain_empty() { # <label> <domain>
  local rc=0
  isolate_support_domain_empty "$2" || rc=$?
  case "$rc" in
    0) return 0 ;;
    2) echo "FAIL: $1 could not be read" >&2; return 1 ;;
    *) echo "FAIL: $1 still holds keys" >&2; return 1 ;;
  esac
}

for mode in throw assert init-throw; do
  prefix="pigi-tests.fault-probe.${mode}.$(uuidgen | tr 'A-F' 'a-f' | cut -c1-8)"
  out="$WORK/shared-suite-$mode.txt"
  log="$WORK/xctest-fault-$mode.log"
  rm -f "$out"
  PIGI_XCTEST_FAULT="$mode" PIGI_XCTEST_FAULT_SUITE_PREFIX="$prefix" PIGI_XCTEST_FAULT_OUT="$out" \
    swift test --disable-sandbox -Xswiftc -disable-sandbox --filter IsolationFaultProbeTests \
    >"$log" 2>&1
  rc=$?
  if [[ $rc -eq 0 ]]; then
    echo "FAIL: probe mode $mode unexpectedly passed" >&2; status=1
  else
    echo "probe mode $mode: swift test exit $rc (expected nonzero)"
  fi
  case "$mode" in
    throw)      expected="ProbeFault" ;;
    assert)     expected="injected assertion failure" ;;
    init-throw) expected="SeedingError" ;;
  esac
  if grep -q "$expected" "$log"; then
    echo "probe mode $mode: fault text present ($expected)"
  else
    echo "FAIL: probe mode $mode did not hit the expected fault" >&2; status=1
  fi
  # Every suite the probe reported must be empty or absent.
  if [[ -s $out ]]; then
    while IFS= read -r suite; do
      [[ "$suite" == pigi-* ]] && { check_domain_empty "reported suite" "$suite" || status=1; }
    done < "$out"
    echo "probe mode $mode: $(wc -l < "$out" | tr -d ' ') reported suite(s) verified"
  else
    echo "FAIL: probe mode $mode did not report its suites" >&2; status=1
  fi
  # And every plist file matching this run's prefix must be empty.
  found=0
  while IFS= read -r f; do
    found=1
    check_domain_empty "suite ${f%.plist}" "${f%.plist}" || status=1
  done < <(ls "$HOME/Library/Preferences/" 2>/dev/null | grep "^${prefix}" || true)
  if [[ $found -eq 0 ]]; then
    echo "probe mode $mode: no plist files under prefix (suite fully removed)"
  fi
done

# Plain run: probes must be skipped and the run green.
log="$WORK/xctest-fault-plain.log"
if swift test --disable-sandbox -Xswiftc -disable-sandbox --filter IsolationFaultProbeTests >"$log" 2>&1; then
  echo "plain run: exit 0"
else
  echo "FAIL: plain probe run failed" >&2; status=1
fi
if grep -q "skipped" "$log"; then
  echo "plain run: probe reported skipped"
else
  echo "FAIL: plain run did not report the probe as skipped" >&2; status=1
fi

if ! after="$(isolate_support_real_prefs_fingerprint)"; then
  echo "FAIL: cannot read real one.yic.pigi translation preferences after the runs" >&2
  status=1
elif [[ "$after" != "$before" ]]; then
  echo "FAIL: real one.yic.pigi translation preferences changed" >&2
  status=1
else
  echo "real one.yic.pigi translation preferences: match"
fi
exit "$status"
