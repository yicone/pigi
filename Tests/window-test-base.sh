# Base-directory selection and validation for list-translation-window.sh.
# Sourced, never executed directly. All checks are UTF-8 BYTE counts on fully
# resolved paths so the preflight and the final socket check cannot diverge.
# Validation policy for every base kind: the supplied path's final component
# must not be a symlink; the resolved target must be a directory owned by the
# current uid with no group/other permission bits (mode & 077 == 0); it must
# not sit inside the protected Library roots; and the derived agent.sock path
# must fit the 104-byte unix socket limit including its NUL terminator.

WINDOW_TEST_SOCK_TAIL="/Library/Application Support/pigi/agent.sock"
# Fixed mktemp suffix appended by the script: "/lw.XXXXXX/home" (15 bytes).
WINDOW_TEST_RUN_SUFFIX_BYTES=15

window_test_path_bytes() {
  python3 -c 'import os,sys; sys.stdout.write(str(len(os.fsencode(sys.argv[1]))))' "$1"
}

window_test_sock_tail_bytes() {
  window_test_path_bytes "$WINDOW_TEST_SOCK_TAIL"
}

# 0 when a fully resolved base dir yields a socket path within the limit.
window_test_base_fits() {
  local resolved="$1" rb tb
  rb=$(window_test_path_bytes "$resolved")
  tb=$(window_test_sock_tail_bytes)
  (( rb + WINDOW_TEST_RUN_SUFFIX_BYTES + tb + 1 <= 104 ))
}

# 0 when the fully resolved RUN_HOME socket path fits; used after mktemp so the
# check applies to the real directory, not the preflight estimate.
window_test_sock_path_fits() {
  local run_home="$1" hb
  hb=$(window_test_path_bytes "$run_home")
  (( hb + $(window_test_sock_tail_bytes) + 1 <= 104 ))
}

window_test_resolve() {
  (cd "$1" 2>/dev/null && pwd -P)
}

# Validate one candidate base directory. $1 = candidate path as supplied.
window_test_base_valid() {
  local candidate="${1%/}" resolved home_res root mode
  [[ -z $candidate ]] && return 1
  # A symlink final component is never accepted, whatever it points at.
  [[ -L $candidate ]] && return 1
  resolved=$(window_test_resolve "$candidate") || return 1
  [[ -d $resolved && -O $resolved ]] || return 1
  mode=$(stat -f %Lp "$resolved" 2>/dev/null) || return 1
  (( (8#$mode & 8#077) == 0 )) || return 1
  home_res=$(window_test_resolve "$HOME") || return 1
  for root in "$home_res/Library/Preferences" \
              "$home_res/Library/Containers" \
              "$home_res/Library/Keychains" \
              "$home_res/Library/Application Support/pigi"; do
    [[ $resolved == "$root" || $resolved == "$root/"* ]] && return 1
  done
  window_test_base_fits "$resolved"
}

# Select the run base. Prints "<kind> <resolved-base> <created>" on stdout;
# prints a FAIL line on stderr and returns 1 on a hard rejection.
# created is 1 only when this call mkdir'ed the fallback itself.
window_test_select_base() {
  local resolved
  if [[ -n ${PIGI_TEST_TMPDIR:-} ]]; then
    if ! window_test_base_valid "$PIGI_TEST_TMPDIR"; then
      echo "FAIL: PIGI_TEST_TMPDIR is missing, unsafe, or too long for the 104-byte socket path" >&2
      return 1
    fi
    resolved=$(window_test_resolve "${PIGI_TEST_TMPDIR%/}")
    echo "PIGI_TEST_TMPDIR $resolved 0"
    return 0
  fi
  if [[ -n ${TMPDIR:-} ]] && window_test_base_valid "$TMPDIR"; then
    resolved=$(window_test_resolve "${TMPDIR%/}")
    echo "TMPDIR $resolved 0"
    return 0
  fi
  local fb="$HOME/.pigi-test-tmp" created=0
  if [[ -e $fb || -L $fb ]]; then
    if ! window_test_base_valid "$fb"; then
      echo "FAIL: existing fallback $fb is unsafe; set PIGI_TEST_TMPDIR to a safe short directory" >&2
      return 1
    fi
  else
    if ! mkdir -m 0700 "$fb" 2>/dev/null; then
      echo "FAIL: cannot create fallback $fb (mode 0700); set PIGI_TEST_TMPDIR to a safe short directory" >&2
      return 1
    fi
    created=1
    if ! window_test_base_valid "$fb"; then
      rmdir "$fb" 2>/dev/null || true
      echo "FAIL: fallback $fb cannot host the socket path; set PIGI_TEST_TMPDIR to a safe short directory" >&2
      return 1
    fi
  fi
  resolved=$(window_test_resolve "$fb")
  echo "fallback $resolved $created"
  return 0
}
