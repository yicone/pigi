#!/usr/bin/env python3
"""Regression tests for real_prefs_fingerprint.py using stub defaults binaries.

Never touches a real preference domain: every case points the script at a stub
`defaults` binary (or a sandbox denying it) and synthetic domain names.
"""
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent
SCRIPT = ROOT / "real_prefs_fingerprint.py"
DOMAIN = "pigi-tests.fingerprint.probe"


def run_script(domain=DOMAIN, defaults_bin=None):
    command = [sys.executable, str(SCRIPT), domain]
    if defaults_bin is not None:
        command += ["--defaults-bin", str(defaults_bin)]
    return subprocess.run(command, capture_output=True, timeout=30)


class FingerprintRegressionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="pigi-fingerprint-")
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def stub(self, name, body):
        path = self.dir / name
        path.write_text(body)
        path.chmod(0o755)
        return path

    def stub_serving(self, name, payload):
        served = self.dir / f"{name}.plist"
        served.write_bytes(payload)
        return self.stub(name, f"#!/bin/sh\ncat '{served}'\n")

    def fingerprint(self, domain_dict, name="defaults-ok"):
        return run_script(defaults_bin=self.stub_serving(name, plistlib.dumps(domain_dict)))

    def lines(self, proc):
        self.assertEqual(proc.returncode, 0, proc.stderr.decode(errors="replace"))
        return proc.stdout.decode().splitlines()

    def test_exit_nonzero_fails_closed(self):
        stub = self.stub("defaults-fail", "#!/bin/sh\nexit 1\n")
        proc = run_script(defaults_bin=stub)
        self.assertEqual(proc.returncode, 2)

    def test_garbage_output_fails_closed(self):
        stub = self.stub("defaults-garbage", "#!/bin/sh\nprintf 'not a plist'\n")
        proc = run_script(defaults_bin=stub)
        self.assertEqual(proc.returncode, 2)

    def test_empty_output_fails_closed(self):
        stub = self.stub("defaults-empty", "#!/bin/sh\nexit 0\n")
        proc = run_script(defaults_bin=stub)
        self.assertEqual(proc.returncode, 2)

    def test_non_dictionary_top_level_fails_closed(self):
        stub = self.stub_serving("defaults-array", plistlib.dumps(["a", "b"]))
        proc = run_script(defaults_bin=stub)
        self.assertEqual(proc.returncode, 2)

    def test_missing_binary_fails_closed(self):
        proc = run_script(defaults_bin=self.dir / "does-not-exist")
        self.assertEqual(proc.returncode, 2)

    def test_unexecutable_binary_fails_closed(self):
        stub = self.dir / "defaults-noexec"
        stub.write_text("#!/bin/sh\nexit 0\n")
        stub.chmod(0o644)
        proc = run_script(defaults_bin=stub)
        self.assertEqual(proc.returncode, 2)

    def test_moved_data_is_not_equal(self):
        first = self.lines(self.fingerprint({"translation.config": b"same-bytes"}))
        second = self.lines(self.fingerprint({"translation.privacy.v1": b"same-bytes"}))
        self.assertNotEqual(first, second)

    def test_absent_to_integer_differs(self):
        first = self.lines(self.fingerprint({}))
        second = self.lines(self.fingerprint({"translation.config": 7}))
        self.assertNotEqual(first, second)

    def test_absent_to_empty_data_differs(self):
        first = self.lines(self.fingerprint({}))
        second = self.lines(self.fingerprint({"translation.privacy.v1": b""}))
        self.assertNotEqual(first, second)

    def test_data_to_string_differs(self):
        first = self.lines(self.fingerprint({"translation.config": b"same text"}))
        second = self.lines(self.fingerprint({"translation.config": "same text"}))
        self.assertNotEqual(first, second)

    def test_bool_differs_from_integer(self):
        first = self.lines(self.fingerprint({"translation.config": True}))
        second = self.lines(self.fingerprint({"translation.config": 1}))
        self.assertNotEqual(first, second)

    def test_length_change_differs(self):
        first = self.lines(self.fingerprint({"translation.config": b"a"}))
        second = self.lines(self.fingerprint({"translation.config": b"aa"}))
        self.assertNotEqual(first, second)

    def test_identical_input_is_identical(self):
        domain = {"translation.config": b"\x00\x01", "translation.privacy.v1": 42}
        first = self.lines(self.fingerprint(domain))
        second = self.lines(self.fingerprint(domain))
        self.assertEqual(first, second)

    def test_output_shape_and_absent_marker(self):
        lines = self.lines(self.fingerprint({}))
        self.assertEqual(len(lines), 2)
        self.assertEqual(lines[0], "translation.config absent - 0 -")
        self.assertEqual(lines[1], "translation.privacy.v1 absent - 0 -")

    def test_sandbox_denied_exec_fails_closed(self):
        sandbox = Path("/usr/bin/sandbox-exec")
        if not sandbox.exists():
            self.skipTest("sandbox-exec unavailable")
        profile = self.dir / "deny-defaults.sb"
        profile.write_text(
            '(version 1)\n(allow default)\n'
            '(deny process-exec (literal "/usr/bin/defaults"))\n')
        never_created = "pigi-tests.fingerprint.never-created"
        proc = subprocess.run(
            [str(sandbox), "-f", str(profile), sys.executable, str(SCRIPT), never_created],
            capture_output=True, timeout=60)
        self.assertEqual(proc.returncode, 2,
                         proc.stderr.decode(errors="replace") + proc.stdout.decode(errors="replace"))


if __name__ == "__main__":
    unittest.main()
