#!/usr/bin/env python3
"""Strict, read-only fingerprint of a preference domain's translation keys.

Usage: real_prefs_fingerprint.py <domain> [--defaults-bin PATH]

Prints one line per watched key, in fixed order:
    <key> <state> <type> <length> <sha256>
state: absent|present; type: data|string|integer|real|bool|date|array|dict|other
(bool is distinguished from integer); length: byte count for data, element or
character count for string/array/dict, else 0; sha256: raw bytes for data,
plistlib.dumps of the value for other types, '-' when absent. Stored values
are never printed.

Fail closed: exits 2 with a one-line reason (no values) when the domain cannot
be read — spawn error/timeout, nonzero exit, empty output, plist parse error,
or a non-dictionary top level. Verified on this platform: a never-created
domain exports exit 0 with an empty <dict/>, so any nonzero exit is a real
failure.
"""
import datetime
import hashlib
import plistlib
import subprocess
import sys

KEYS = ("translation.config", "translation.privacy.v1")
TIMEOUT_SECONDS = 15


def fail(reason):
    print(f"FAIL: {reason}", file=sys.stderr)
    raise SystemExit(2)


def describe(value):
    """-> (kind, length, payload-for-sha256). Never returns the value itself."""
    if isinstance(value, bytes):
        return "data", len(value), value
    if isinstance(value, str):
        return "string", len(value), plistlib.dumps(value)
    if isinstance(value, bool):
        # bool must be checked before int (bool subclasses int).
        return "bool", 0, plistlib.dumps(value)
    if isinstance(value, int):
        return "integer", 0, plistlib.dumps(value)
    if isinstance(value, float):
        return "real", 0, plistlib.dumps(value)
    if isinstance(value, (list, tuple)):
        return "array", len(value), plistlib.dumps(list(value))
    if isinstance(value, dict):
        return "dict", len(value), plistlib.dumps(value)
    if isinstance(value, (datetime.datetime, datetime.date)):
        return "date", 0, plistlib.dumps(value)
    try:
        return "other", 0, plistlib.dumps(value)
    except Exception:
        return "other", 0, repr(type(value)).encode()


def main():
    args = sys.argv[1:]
    defaults_bin = "/usr/bin/defaults"
    if "--defaults-bin" in args:
        index = args.index("--defaults-bin")
        try:
            defaults_bin = args[index + 1]
        except IndexError:
            fail("--defaults-bin requires a path")
        del args[index:index + 2]
    if len(args) != 1:
        fail("usage: real_prefs_fingerprint.py <domain> [--defaults-bin PATH]")
    domain = args[0]
    try:
        proc = subprocess.run([defaults_bin, "export", domain, "-"],
                              capture_output=True, timeout=TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired:
        fail("defaults export timed out")
    except OSError as error:
        fail(f"cannot run defaults binary: {error.strerror or type(error).__name__}")
    if proc.returncode != 0:
        fail("defaults export exited nonzero")
    if not proc.stdout:
        fail("defaults export produced no output")
    try:
        plist = plistlib.loads(proc.stdout)
    except Exception:
        fail("defaults export output was not a plist")
    if not isinstance(plist, dict):
        fail("defaults export top level was not a dictionary")
    for key in KEYS:
        if key not in plist:
            print(f"{key} absent - 0 -")
            continue
        kind, length, payload = describe(plist[key])
        print(f"{key} present {kind} {length} {hashlib.sha256(payload).hexdigest()}")


if __name__ == "__main__":
    main()
