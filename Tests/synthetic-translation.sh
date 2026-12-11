#!/bin/bash
# Read/write-deny isolation for synthetic translation regressions. Never weaken isolate-support.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/pigi-synthetic-translation.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/home" "$TEST_ROOT/cache"
python3 - "$TEST_ROOT" <<'PY'
import json, os, pwd, sys
from pathlib import Path
root = Path(sys.argv[1]).resolve()
home = Path(pwd.getpwuid(os.getuid()).pw_dir)
rules = ['(version 1)', '(allow default)', '(deny network*)']
def deny_path(path):
    return '(deny file-read* file-write* (subpath ' + json.dumps(str(path)) + '))'
# Use the passwd home, not HOME. Do NOT stat/resolve/open the daily checkout.
daily_workspace_rule = deny_path(home / 'Workspace/pigi')
rules.append(daily_workspace_rule)
# An additive disposable twin verifies the SAME subpath rule without touching the daily tree.
workspace_probe = root / 'fixture-home/Workspace/pigi'
workspace_probe.mkdir(parents=True)
(workspace_probe / 'probe').touch()
rules.append(deny_path(workspace_probe))
assert daily_workspace_rule in rules
# Deny both reads and writes, including securityd IPC, not merely HOME redirection.
for suffix in ['Library/Application Support/pigi', 'Library/Containers', 'Library/Preferences', 'Library/Keychains', '.config/pigi']:
    path = home / suffix
    for value in {str(path), str(path.resolve())}:
        rules.append(deny_path(value))
for service in ['com.apple.securityd', 'com.apple.securityd.xpc', 'com.apple.cfprefsd.daemon', 'com.apple.cfprefsd.agent']:
    rules.append('(deny mach-lookup (global-name ' + json.dumps(service) + '))')
rules.append('(deny file-read* file-write* (literal ' + json.dumps(str(root / 'probe')) + '))')
(root / 'probe').touch()
(root / 'profile.sb').write_text('\n'.join(rules))
PY
export PIGI_REGRESSION=1 HOME="$TEST_ROOT/home" CFFIXED_USER_HOME="$TEST_ROOT/home"
export CLANG_MODULE_CACHE_PATH="$TEST_ROOT/cache/clang" SWIFTPM_MODULECACHE_OVERRIDE="$TEST_ROOT/cache/swift"
# Verify the profile denies a disposable read/write probe before running code.
/usr/bin/sandbox-exec -f "$TEST_ROOT/profile.sb" /usr/bin/python3 - "$TEST_ROOT/probe" "$TEST_ROOT/fixture-home/Workspace/pigi" <<'PY'
import errno, os, sys
for path in [sys.argv[1], os.path.join(sys.argv[2], 'probe'), os.path.join(sys.argv[2], 'new-file')]:
    flags_to_test = [os.O_WRONLY | os.O_CREAT]
    if not path.endswith('new-file'):
        flags_to_test.append(os.O_RDONLY)
    for flags in flags_to_test:
        try:
            os.close(os.open(path, flags, 0o600))
        except OSError as error:
            assert error.errno == errno.EPERM, error
        else:
            raise SystemExit('FAIL: synthetic sandbox probe allowed access')
try:
    os.listdir(sys.argv[2])
except OSError as error:
    assert error.errno == errno.EPERM, error
else:
    raise SystemExit('FAIL: workspace sandbox allowed listing')
print('PASS: daily workspace deny rule installed; disposable workspace read/write/list denied')
PY
SWIFT=(/usr/bin/sandbox-exec -f "$TEST_ROOT/profile.sb" /usr/bin/xcrun swift)
COMMON=(--scratch-path "$TEST_ROOT/build" --disable-sandbox -Xswiftc -disable-sandbox -Xswiftc -DPIGI_REGRESSION --jobs 4)
"${SWIFT[@]}" build "${COMMON[@]}"
"${SWIFT[@]}" test "${COMMON[@]}" --skip 'TranslationPrivacyTests.testDefaultCacheDoesNotTouchRealTranslationsDatabase' --filter 'SyntheticTranslationTests|ListBatchTranslationTests|TranslationClientTests|TranslationPrivacyTests|MailTranslationReaderTests|ProductionTranslationTests|MailTranslationTests'
