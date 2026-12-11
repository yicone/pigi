#!/usr/bin/env python3
"""Synthetic only: no NSApplication, real credentials, app launch or external network.

Prepare locked Go source dependencies with prepare.sh / go mod download first.
The test processes fail closed under Seatbelt; do not fall back to unguarded runs.
"""
import json
import os
from pathlib import Path
import pwd
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    if not Path('/usr/bin/sandbox-exec').is_file():
        raise SystemExit('BLOCKED: sandbox-exec is required')
    with tempfile.TemporaryDirectory(prefix='pigi-read-regression-') as scratch:
        temp = Path(scratch).resolve()
        home = temp / 'home'
        home.mkdir()
        real_home = Path(pwd.getpwuid(os.getuid()).pw_dir)
        (temp / 'sentinel').write_text('disposable isolation probe')
        # No probing or enumeration of production files. Deny the entire Library,
        # known daily checkout, credential daemon and all non-loopback networking.
        guard = temp / 'guard.sb'
        guard.write_text('\n'.join([
            '(version 1)', '(allow default)', '(deny network*)',
            '(allow network* (local ip "localhost:*"))',
            '(allow network-outbound (remote ip "localhost:*"))',
            f'(deny file-read* file-write* (subpath {json.dumps(str(real_home / "Library"))}))',
            f'(deny file-read* file-write* (subpath {json.dumps(str(real_home / "Workspace/pigi"))}))',
            '(deny mach-lookup (global-name "com.apple.securityd"))',
            # A disposable sentinel proves the inherited policy without touching user data.
            f'(deny file-read* file-write* (literal {json.dumps(str(temp / "sentinel"))}))',
        ]) + '\n')
        env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), PIGI_REGRESSION='1',
                   GOCACHE=str(ROOT / '.build/proton-read-go-cache'), GOPROXY='off', GOSUMDB='off', GOTOOLCHAIN='local',
                   GOMODCACHE=subprocess.check_output(['go', 'env', 'GOMODCACHE'], text=True).strip())

        def run(args, cwd=ROOT):
            subprocess.run(['/usr/bin/sandbox-exec', '-f', str(guard), *map(str, args)],
                           cwd=cwd, env=env, check=True, timeout=240)

        run(['/usr/bin/python3', '-c',
             'import os,sys,errno\ntry: os.open(sys.argv[1],os.O_RDONLY)\n'
             'except OSError as e: assert e.errno==errno.EPERM\nelse: raise SystemExit("guard missing")',
             temp / 'sentinel'])
        go = shutil.which('go')
        run([go, 'test', '-mod=readonly', './...', '-count=1'], ROOT / 'tools/proton-spike')
        run([go, 'vet', '-mod=readonly', './...'], ROOT / 'tools/proton-spike')
        run([go, 'build', '-mod=readonly', '-o', temp / 'pigi-proton-helper', './cmd/pigi-proton-helper'], ROOT / 'tools/proton-spike')
        helper = temp / 'fake-helper'
        shutil.copyfile(ROOT / 'Tests/proton-read-fake-helper.py', helper)
        helper.chmod(0o700)
        shutil.copyfile(helper, temp / 'old-helper')
        (temp / 'old-helper').chmod(0o700)
        app_sources = sorted(p for p in (ROOT / 'Pigi').glob('*.swift') if p.name not in ('PigiApp.swift', 'MailCache.swift'))
        core_sources = sorted(p for p in (ROOT / 'Sources/PigiCore').rglob('*.swift') if p.name != 'Keychain.swift')
        sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
        run(['/usr/bin/xcrun', 'swiftc', '-disable-sandbox', '-module-cache-path', temp / 'swift-cache',
             '-swift-version', '5', '-D', 'PIGI_REGRESSION', '-parse-as-library', '-sdk', sdk,
             '-target', os.uname().machine + '-apple-macosx15.0',
             *app_sources, *core_sources, ROOT / 'Tests/ProtonReadRegression.swift',
             '-lsqlite3', '-lz', '-o', temp / 'read-regression'])
        run([temp / 'read-regression', helper])
        # Existing headless protocol/login regression, under the same stricter guard.
        run(['/usr/bin/xcrun', 'swiftc', '-disable-sandbox', '-module-cache-path', temp / 'swift-cache',
             '-swift-version', '5', '-parse-as-library',
             *[ROOT / path for path in [
                 'Sources/PigiCore/CorePreferences.swift', 'Sources/PigiCore/ProtonHelper.swift',
                 'Sources/PigiCore/ProtonNetworkSettings.swift', 'Sources/PigiCore/ProtonVerificationPolicy.swift',
                 'Pigi/ProtonLoginPrompt.swift', 'Tests/ProtonLoginRegression.swift', 'Tests/ProtonHelperRegression.swift']],
             '-o', temp / 'helper-regression'])
        run([temp / 'helper-regression', temp])
        print('PASS: isolated Go tests/vet, Swift UI compilation and headless synthetic read regression')


if __name__ == '__main__':
    main()
