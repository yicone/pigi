"""Bounded v1/v2 Unix and authenticated HTTPS client. Never opens the mail database or Keychain."""
import http.client
import ssl
import re
from urllib.parse import urlsplit
import json
import os
from pathlib import Path
import socket
import stat
import sys
import time
import subprocess
import uuid

DEFAULT_SOCKET = Path.home() / "Library/Application Support/pigi/agent.sock"
MAX_REQUEST = 65_536
MAX_RESPONSE = 2_097_152
ERRORS = {"invalid_request", "unsupported_version", "method_not_found", "not_found",
          "unauthorized", "rate_limited", "permission_denied", "audit_unavailable", "too_large", "timeout", "internal_error"}


class ToolError(Exception):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


def decode(data):
    # Reject non-JSON constants (Python otherwise accepts NaN/Infinity).
    def reject(_):
        raise ValueError("Invalid JSON constant")
    return json.loads(data, parse_constant=reject)


class ConfigurationError(Exception):
    """Fixed diagnostic only; never carry paths, URLs or credential values."""


def load_token(token_file=None):
    try:
        if token_file is not None:
            fd = os.open(Path(token_file).expanduser(), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            try:
                info = os.fstat(fd)
                if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
                        or info.st_uid != os.geteuid() or info.st_mode & 0o077):
                    raise ConfigurationError
                raw = os.read(fd, 4097)
                if len(raw) > 4096:
                    raise ConfigurationError
                token = raw.decode("ascii").strip("\r\n")
            finally:
                os.close(fd)
        else:
            token = os.environ.get("PIGI_TOKEN")
        if token is not None and (not isinstance(token, str) or not re.fullmatch(
                r"pigi_v1_[A-Za-z0-9_-]{11}\.[A-Za-z0-9_-]{43}", token)):
            raise ConfigurationError
        return token
    except (OSError, ValueError, UnicodeError, TypeError):
        raise ConfigurationError from None


def validate_endpoint(endpoint):
    try:
        url = urlsplit(endpoint)
        if (url.scheme not in {"https", "http"} or not url.hostname
                or url.username is not None or url.password is not None
                or url.path not in {"", "/", "/v1/rpc"} or url.query or url.fragment
                or any(ord(c) <= 32 or ord(c) >= 127 for c in endpoint)
                or (url.scheme == "http" and url.hostname not in {"127.0.0.1", "::1"})):
            raise ConfigurationError
        _ = url.port
        return url
    except (ValueError, TypeError, AttributeError):
        raise ConfigurationError from None


class SocketClient:
    def __init__(self, path=DEFAULT_SOCKET, timeout=7, token_file=None, endpoint=None):
        self.path = Path(path).expanduser()
        self.timeout = timeout
        self.token = load_token(token_file)
        self.endpoint = validate_endpoint(endpoint) if endpoint is not None else None
        if self.endpoint is not None and self.token is None:
            raise ConfigurationError

    def call(self, method, params):
        if method not in {"accounts", "list", "search", "get", "codes"}:
            raise ToolError("method_not_found")
        request_id = uuid.uuid4().hex
        version = 2 if self.token else 1
        request = {"version": version, "id": request_id, "method": method, "params": params}
        if self.token and self.endpoint is None:
            request["token"] = self.token
        frame = json.dumps(request, ensure_ascii=False).encode("utf-8")
        if len(frame) > MAX_REQUEST:
            raise ToolError("too_large")
        try:
            if self.endpoint is not None:
                raw = self.http_call(frame)
            else:
                parent, endpoint = self.path.parent.lstat(), self.path.lstat()
                if (not stat.S_ISDIR(parent.st_mode) or not stat.S_ISSOCK(endpoint.st_mode)
                        or parent.st_uid != os.geteuid() or endpoint.st_uid != os.geteuid()
                        or stat.S_IMODE(parent.st_mode) != 0o700
                        or stat.S_IMODE(endpoint.st_mode) != 0o600):
                    raise ToolError("unauthorized")
                deadline = time.monotonic() + self.timeout
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
                    connection.settimeout(self.timeout)
                    connection.connect(str(self.path))
                    # macOS LOCAL_PEERCRED; Linux SO_PEERCRED supports synthetic CI tests.
                    if sys.platform == "darwin":
                        import ctypes
                        libc = ctypes.CDLL(None, use_errno=True)
                        peer_uid, peer_gid = ctypes.c_uint(), ctypes.c_uint()
                        getpeereid = libc.getpeereid
                        getpeereid.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint)]
                        getpeereid.restype = ctypes.c_int
                        if getpeereid(connection.fileno(), ctypes.byref(peer_uid), ctypes.byref(peer_gid)) != 0:
                            raise ToolError("unauthorized")
                        uid = peer_uid.value
                    elif hasattr(socket, "SO_PEERCRED"):
                        import struct
                        _, uid, _ = struct.unpack("3i", connection.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
                    else:
                        raise ToolError("unauthorized")
                    if uid != os.geteuid():
                        raise ToolError("unauthorized")
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise ToolError("timeout")
                    connection.settimeout(remaining)
                    connection.sendall(frame + b"\n")
                    data = bytearray()
                    while b"\n" not in data:
                        remaining = deadline - time.monotonic()
                        if remaining <= 0:
                            raise ToolError("timeout")
                        connection.settimeout(remaining)
                        chunk = connection.recv(min(8192, MAX_RESPONSE + 2 - len(data)))
                        if not chunk:
                            raise ToolError("unavailable")
                        data.extend(chunk)
                        if len(data.partition(b"\n")[0]) > MAX_RESPONSE:
                            raise ToolError("too_large")
                    raw, _, trailing = data.partition(b"\n")
                    if trailing:
                        raise ToolError("invalid_response")
            response = decode(raw.decode("utf-8"))
            if (not isinstance(response, dict) or type(response.get("version")) is not int
                    or response["version"] != version or response.get("id") != request_id
                    or ("result" in response) == ("error" in response)):
                raise ToolError("invalid_response")
            if "error" in response:
                error = response["error"]
                code = error.get("code") if isinstance(error, dict) else None
                raise ToolError(code if isinstance(code, str) and code in ERRORS else "invalid_response")
            result = response["result"]
            if not isinstance(result, dict) or result.get("contentTrust") != "untrusted":
                raise ToolError("invalid_response")
            capabilities = result.get("capabilities", [])
            if any(key in params for key in ("since", "status")) and (
                    not isinstance(capabilities, list) or "filters" not in capabilities):
                # Older v1 Apps ignore additive keys. Never silently broaden a filtered read.
                raise ToolError("unsupported_server")
            if method == "accounts" and "account" in params:
                if not isinstance(capabilities, list) or "scoped_accounts" not in capabilities:
                    raise ToolError("unsupported_server")
                accounts = result.get("accounts")
                if (not isinstance(accounts, list) or len(accounts) > 1
                        or any(not isinstance(item, dict) or set(item) - {"account", "kind"}
                               or (item.get("kind") is not None and not isinstance(item["kind"], str))
                               or item.get("account") != params["account"] for item in accounts)
                        or set(result) - {"accounts", "nextOffset", "contentTrust", "capabilities"}
                        or "nextOffset" in result):
                    raise ToolError("invalid_response")
            if method == "accounts" and not isinstance(result.get("accounts"), list):
                raise ToolError("unsupported_server")
            if method in {"list", "search"} and not isinstance(result.get("items"), list):
                raise ToolError("invalid_response")
            if method == "get" and (not isinstance(result.get("message"), dict) or not isinstance(result.get("text"), str)):
                raise ToolError("invalid_response")
            if method == "codes":
                if not isinstance(capabilities, list) or "codes" not in capabilities:
                    raise ToolError("unsupported_server")
                codes = result.get("codes")
                allowed = {"code", "fromName", "fromEmail", "date", "account", "messageID"}
                if not isinstance(codes, list) or any(
                        not isinstance(item, dict) or set(item) - allowed
                        or not all(isinstance(item.get(key), str) for key in ("code", "account", "messageID"))
                        or type(item.get("date")) is not int
                        or any(key in item and not isinstance(item[key], str) for key in ("fromName", "fromEmail"))
                        for item in codes) or set(result) - {"codes", "nextOffset", "contentTrust", "capabilities"}:
                    raise ToolError("invalid_response")
            return result
        except (TimeoutError, socket.timeout):
            raise ToolError("timeout") from None
        except (OSError, ValueError, UnicodeError, RecursionError):
            raise ToolError("unavailable") from None

    def http_call(self, frame):
        # DNS resolution is not interruptible by socket timeouts. Isolate the
        # entire exchange in a disposable process, including TLS setup/connect.
        # Credentials and requests travel through stdin, never process arguments.
        deadline = time.monotonic() + self.timeout
        payload = json.dumps({"endpoint": self.endpoint.geturl(), "token": self.token,
                              "timeout": self.timeout, "deadline": deadline, "frame": frame.decode("utf-8")}).encode("utf-8")
        worker = subprocess.Popen(
            [sys.executable, "-I", "-S", "-B", str(Path(__file__).resolve())],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env={key: os.environ[key] for key in ("HOME", "PATH") if key in os.environ})
        try:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise subprocess.TimeoutExpired(worker.args, self.timeout)
            raw, error = worker.communicate(payload, timeout=remaining)
            if time.monotonic() >= deadline:
                raise ToolError("timeout")
            if worker.returncode:
                code = error.decode("ascii", errors="replace")
                raise ToolError(code if code in ERRORS else "invalid_response")
            if len(raw) > MAX_RESPONSE:
                raise ToolError("too_large")
            return raw
        except subprocess.TimeoutExpired:
            raise ToolError("timeout") from None
        finally:
            # No abandoned resolver threads or late requests after a timeout.
            # Always reap even when a caller interrupts communicate().
            if worker.poll() is None:
                worker.kill()
            worker.communicate()

    def _http_exchange(self, frame, deadline=None):
        """Worker-only network I/O; the parent owns the enforceable deadline."""
        url = self.endpoint
        deadline = time.monotonic() + self.timeout if deadline is None else deadline
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ToolError("timeout")
        if url.scheme == "https":
            connection = http.client.HTTPSConnection(url.hostname, url.port,
                timeout=remaining, context=ssl.create_default_context())
        else:
            connection = http.client.HTTPConnection(url.hostname, url.port, timeout=remaining)
        try:
            connection.connect()
            wire = connection.sock
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ToolError("timeout")

            wire.settimeout(max(0.001, deadline - time.monotonic()))
            connection.request("POST", "/v1/rpc", body=frame, headers={
                "Authorization": "Bearer " + self.token, "Content-Type": "application/json"})
            wire.settimeout(max(0.001, deadline - time.monotonic()))
            with connection.getresponse() as response:
                # No redirects, proxy environment, or server diagnostics forwarded.
                if response.status in {401, 403, 429}:
                    raise ToolError({401: "unauthorized", 403: "permission_denied", 429: "rate_limited"}[response.status])
                if response.status not in {200, 400}:
                    raise ToolError("invalid_response")
                data = bytearray()
                while not response.isclosed():
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise ToolError("timeout")
                    wire.settimeout(remaining)
                    chunk = response.read1(min(8192, MAX_RESPONSE + 1 - len(data)))
                    if not chunk:
                        break
                    data.extend(chunk)
                    if len(data) > MAX_RESPONSE:
                        raise ToolError("too_large")
                if response.length not in (None, 0):
                    raise ToolError("invalid_response")
                if time.monotonic() >= deadline:
                    raise ToolError("timeout")
                if response.status == 400:
                    failure = decode(bytes(data).decode("utf-8"))
                    if not isinstance(failure, dict) or "error" not in failure or "result" in failure:
                        raise ToolError("invalid_response")
                return bytes(data)
        except (http.client.HTTPException, OSError):
            raise ToolError("timeout" if time.monotonic() >= deadline else "invalid_response") from None
        finally:
            connection.close()


def _http_worker():
    try:
        data = sys.stdin.buffer.read(MAX_REQUEST * 6 + 8193)
        if len(data) > MAX_REQUEST * 6 + 8192:
            raise ToolError("too_large")
        request = decode(data.decode("utf-8"))
        os.environ["PIGI_TOKEN"] = request["token"]
        client = SocketClient(endpoint=request["endpoint"], timeout=request["timeout"])
        frame = request["frame"].encode("utf-8")
        if len(frame) > MAX_REQUEST:
            raise ToolError("too_large")
        sys.stdout.buffer.write(client._http_exchange(frame, deadline=request["deadline"]))
        return 0
    except ToolError as error:
        sys.stderr.write(error.code if error.code in ERRORS else "invalid_response")
    except Exception:
        # Do not expose TLS, resolver or HTTP diagnostics (or a traceback).
        sys.stderr.write("invalid_response")
    return 1


if __name__ == "__main__":
    sys.exit(_http_worker())
