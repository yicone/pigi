"""Synthetic credentials, loopback servers and isolated launchers only."""
import contextlib
import http.server
import json
import os
from pathlib import Path
import ssl
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

import test_isolation
import transport
from audit import Audit
from pigi_mcp import MCPServer

TOKEN = 'pigi_v1_' + 'A' * 11 + '.' + 'b' * 43
OTHER = 'pigi_v1_' + 'C' * 11 + '.' + 'd' * 43
HERE = Path(__file__).resolve().parent


def setUpModule():
    test_isolation.module_setup()


@contextlib.contextmanager
def http_fixture(mode='ok', tls_context=None):
    requests = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            frame = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            requests.append((self.path, dict(self.headers), frame))
            if self.headers.get('Authorization') != 'Bearer ' + TOKEN or mode == 'revoked':
                self.send_response(401)
                self.end_headers()
                self.wfile.write(TOKEN.encode())  # hostile diagnostics must be discarded
                return
            if mode == 'redirect':
                self.send_response(302)
                self.send_header('Location', '/leak')
                self.end_headers()
                return
            response = {'version': 2, 'id': frame['id'],
                        'result': {'contentTrust': 'untrusted', 'capabilities': ['scoped_accounts'], 'accounts': []}}
            if mode in {'missing', 'permission', 'limited'}:
                response.pop('result')
                response['error'] = {'code': {'missing': 'not_found', 'permission': 'permission_denied', 'limited': 'rate_limited'}[mode]}
            if mode == 'error':
                response.pop('result')
                response['error'] = {'code': TOKEN, 'message': TOKEN}
            if mode == 'id':
                response['id'] = 'wrong'
            if mode == 'version':
                response['version'] = 1
            if mode == 'trust':
                response['result']['contentTrust'] = 'trusted'
            body = json.dumps(response).encode()
            if mode == 'large':
                body = b'x' * (transport.MAX_RESPONSE + 1)
            if mode == 'slow_headers':
                try:
                    self.wfile.write(b'HTTP/1.1 200 OK\r\n')
                    for _ in range(40):
                        self.wfile.write(b'X-Slow: value\r\n')
                        self.wfile.flush()
                        time.sleep(.02)
                except (BrokenPipeError, ConnectionResetError):
                    pass
                return
            self.send_response({'missing': 400, 'permission': 403, 'limited': 429}.get(mode, 200))
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            try:
                if mode == 'slow':
                    for byte in body:
                        self.wfile.write(bytes([byte]))
                        self.wfile.flush()
                        time.sleep(.02)
                else:
                    self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    if tls_context is not None:
        server.socket = tls_context.wrap_socket(server.socket, server_side=True)
    thread = threading.Thread(target=server.serve_forever)
    thread.start()
    try:
        yield ('https' if tls_context else 'http') + '://127.0.0.1:%d' % server.server_port, requests
    finally:
        server.shutdown()
        server.server_close()
        thread.join(3)


class TokenTransportTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='pt-', dir='/tmp')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.token_file = self.root / 'credential'
        self.token_file.write_text(TOKEN + '\n')
        self.token_file.chmod(0o600)
        self.env = patch.dict(os.environ)
        self.env.start()
        self.addCleanup(self.env.stop)
        os.environ.pop('PIGI_TOKEN', None)
        self.addCleanup(test_isolation.active().assert_quiet)

    def test_file_and_environment_precedence(self):
        self.assertEqual(transport.load_token(self.token_file), TOKEN)
        os.environ['PIGI_TOKEN'] = OTHER
        self.assertEqual(transport.load_token(), OTHER)
        self.assertEqual(transport.load_token(self.token_file), TOKEN)
        self.token_file.chmod(0o400)
        self.assertEqual(transport.load_token(self.token_file), TOKEN)

    def test_reject_unsafe_files_without_environment_fallback(self):
        os.environ['PIGI_TOKEN'] = TOKEN
        for mode in (0o644, 0o640, 0o601, 0o660):
            self.token_file.chmod(mode)
            with self.subTest(mode=mode), self.assertRaises(transport.ConfigurationError):
                transport.load_token(self.token_file)
        self.token_file.chmod(0o600)
        link = self.root / 'link'
        link.symlink_to(self.token_file)
        with self.assertRaises(transport.ConfigurationError):
            transport.load_token(link)
        link.unlink()
        os.link(self.token_file, link)
        with self.assertRaises(transport.ConfigurationError):
            transport.load_token(self.token_file)
        with self.assertRaises(transport.ConfigurationError):
            transport.load_token(self.root)
        fifo = self.root / 'fifo'
        os.mkfifo(fifo)
        with self.assertRaises(transport.ConfigurationError):
            transport.load_token(fifo)

    def test_reject_malformed_file_and_environment(self):
        for value in ('', 'pigi_v1_bad', TOKEN + ' ', TOKEN + '\nx', 'x' * 4097, 'é'):
            with self.subTest(value_length=len(value)):
                self.token_file.write_text(value)
                with self.assertRaises(transport.ConfigurationError):
                    transport.load_token(self.token_file)
                os.environ['PIGI_TOKEN'] = value
                with self.assertRaises(transport.ConfigurationError):
                    transport.load_token()

    def test_unix_v1_and_v2(self):
        for token in (None, TOKEN):
            endpoint = self.root / ('sock2' if token else 'sock1')
            listener = socket.socket(socket.AF_UNIX)
            listener.bind(str(endpoint))
            endpoint.chmod(0o600)
            listener.listen()
            listener.settimeout(2)
            requests = []

            def serve():
                with listener:
                    connection, _ = listener.accept()
                    with connection, connection.makefile('rb') as stream:
                        frame = json.loads(stream.readline())
                        requests.append(frame)
                        response = {'version': frame['version'], 'id': frame['id'],
                                    'result': {'contentTrust': 'untrusted', 'capabilities': ['scoped_accounts'], 'accounts': []}}
                        connection.sendall(json.dumps(response).encode() + b'\n')

            thread = threading.Thread(target=serve)
            thread.start()
            try:
                if token:
                    os.environ['PIGI_TOKEN'] = token
                transport.SocketClient(endpoint).call('accounts', {})
            finally:
                thread.join(3)
            self.assertFalse(thread.is_alive())
            self.assertEqual(requests[0]['version'], 2 if token else 1)
            self.assertEqual(requests[0].get('token'), token)

    def test_http_bearer_body_and_no_proxy_environment(self):
        with http_fixture() as (endpoint, requests), patch.dict(os.environ, {'HTTP_PROXY': 'http://invalid.test:1'}):
            result = transport.SocketClient(token_file=self.token_file, endpoint=endpoint).call('accounts', {})
            self.assertEqual(result['accounts'], [])
            path, headers, body = requests[0]
            self.assertEqual(path, '/v1/rpc')
            self.assertEqual(headers['Authorization'], 'Bearer ' + TOKEN)
            self.assertEqual(set(body), {'version', 'id', 'method', 'params'})
            self.assertEqual(body['version'], 2)
            self.assertNotIn(TOKEN, json.dumps(body))

    def test_missing_token_zero_requests(self):
        with http_fixture() as (endpoint, requests):
            with self.assertRaises(transport.ConfigurationError):
                transport.SocketClient(endpoint=endpoint)
            self.assertEqual(requests, [])

    def test_invalid_revoked_and_hostile_errors_do_not_leak_to_audit(self):
        for mode, token, expected in [('ok', OTHER, 'unauthorized'), ('revoked', TOKEN, 'unauthorized'),
                                      ('error', TOKEN, 'invalid_response')]:
            with self.subTest(mode=mode), http_fixture(mode) as (endpoint, requests):
                os.environ['PIGI_TOKEN'] = token
                audit_path = self.root / (mode + '.sqlite3')
                audit = Audit(audit_path)
                try:
                    server = MCPServer(transport.SocketClient(endpoint=endpoint), audit)
                    result = server.call_tool({'name': 'list_accounts', 'arguments': {}})
                    self.assertTrue(result['isError'])
                    self.assertIn(expected, json.dumps(result))
                    self.assertNotIn(token, json.dumps(result))
                    self.assertNotIn(TOKEN, json.dumps(result))
                finally:
                    audit.close()
                self.assertNotIn(token.encode(), audit_path.read_bytes())
                self.assertNotIn(TOKEN.encode(), audit_path.read_bytes())

    def test_endpoint_policy(self):
        for endpoint in ('http://example.test', 'http://localhost', 'http://127.0.0.2',
                         'file:///tmp/sock', 'https://user:pass@example.test',
                         'https://example.test/a', 'https://example.test?token=x',
                         'https://example.test/#frag', 'https://example.test:bad',
                         'https://example.test\n'):
            with self.subTest(endpoint=endpoint), self.assertRaises(transport.ConfigurationError):
                transport.SocketClient(token_file=self.token_file, endpoint=endpoint)
        for endpoint in ('https://example.test', 'https://example.test/v1/rpc', 'http://[::1]:8080'):
            transport.SocketClient(token_file=self.token_file, endpoint=endpoint)

    def test_http_response_checks_limits_and_deadline(self):
        for mode, expected in [('redirect', 'invalid_response'), ('id', 'invalid_response'),
                               ('version', 'invalid_response'), ('trust', 'invalid_response'),
                               ('large', 'too_large'), ('slow', 'timeout'), ('slow_headers', 'timeout'), ('missing', 'not_found'),
                               ('permission', 'permission_denied'), ('limited', 'rate_limited')]:
            with self.subTest(mode=mode), http_fixture(mode) as (endpoint, requests):
                client = transport.SocketClient(token_file=self.token_file, endpoint=endpoint, timeout=.4 if mode in {'slow', 'slow_headers'} else 2)
                with self.assertRaises(transport.ToolError) as caught:
                    client.call('accounts', {})
                self.assertEqual(caught.exception.code, expected)
                self.assertEqual(len(requests), 1)

    def test_https_enforces_default_trust(self):
        # Guard against an accidental unverified context.
        with patch('transport.http.client.HTTPSConnection') as cls:
            cls.return_value.connect.side_effect = OSError('synthetic')
            client = transport.SocketClient(token_file=self.token_file, endpoint='https://example.test')
            with self.assertRaises(transport.ToolError):
                client._http_exchange(b'{}')
            context = cls.call_args.kwargs['context']
            import ssl
            self.assertTrue(context.check_hostname)
            self.assertEqual(context.verify_mode, ssl.CERT_REQUIRED)

    def test_real_https_trust_and_hostname_validation(self):
        cert, key = self.root / 'cert.pem', self.root / 'key.pem'
        result = subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:2048',
            '-nodes', '-keyout', str(key), '-out', str(cert), '-days', '1',
            '-subj', '/CN=fixture.invalid', '-addext', 'subjectAltName=IP:127.0.0.1'],
            capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert, key)
        with http_fixture(tls_context=context) as (endpoint, requests):
            with self.assertRaises(transport.ToolError):
                transport.SocketClient(token_file=self.token_file, endpoint=endpoint).call('accounts', {})
            self.assertEqual(requests, [])
            trusted = ssl.create_default_context(cafile=cert)
            with patch('transport.ssl.create_default_context', return_value=trusted):
                client = transport.SocketClient(token_file=self.token_file, endpoint=endpoint)
                response = json.loads(client._http_exchange(b'{"id":"fixture"}'))
                self.assertEqual(response['result']['accounts'], [])
                with self.assertRaises(transport.ToolError):
                    transport.SocketClient(token_file=self.token_file, endpoint=endpoint.replace('127.0.0.1', 'localhost'))._http_exchange(b'{}')
            self.assertEqual(len(requests), 1)

    def test_total_deadline_kills_dns_tcp_and_tls_workers(self):
        # Inject blocking calls into a throwaway worker module, never the App.
        # Marker files prove each phase was entered; all workers must be reaped
        # before call returns, preventing delayed requests after cancellation.
        import textwrap
        original = Path(transport.__file__).read_text()
        for phase in ('dns', 'tcp', 'tls'):
            with self.subTest(phase=phase), http_fixture() as (endpoint, requests):
                entered = self.root / (phase + '-entered')
                late = self.root / (phase + '-late')
                injection = textwrap.dedent(f"""
                    def block_phase(*args, **kwargs):
                        Path({str(entered)!r}).write_text("entered")
                        time.sleep(1.2)
                        Path({str(late)!r}).write_text("late")
                        raise OSError("synthetic delayed failure")
                """)
                injection += {'dns': 'socket.getaddrinfo = block_phase',
                              'tcp': 'socket.socket.connect = block_phase',
                              'tls': 'ssl.SSLSocket.do_handshake = block_phase'}[phase] + '\n'
                source = self.root / (phase + '-transport.py')
                source.write_text(original.replace('if __name__ == "__main__":', injection + '\nif __name__ == "__main__":'))
                spawned = []
                popen = subprocess.Popen

                def observe(*args, **kwargs):
                    child = popen(*args, **kwargs)
                    spawned.append(child)
                    return child

                # TLS only needs a TCP listener: handshake is blocked before I/O.
                if phase == 'tls':
                    endpoint = endpoint.replace('http:', 'https:')
                client = transport.SocketClient(token_file=self.token_file, endpoint=endpoint, timeout=.4)
                start = time.monotonic()
                with patch.object(transport, '__file__', str(source)), patch('transport.subprocess.Popen', side_effect=observe):
                    with self.assertRaises(transport.ToolError) as caught:
                        client.call('accounts', {})
                elapsed = time.monotonic() - start
                self.assertEqual(caught.exception.code, 'timeout')
                self.assertTrue(entered.exists(), phase + ' was not reached')
                self.assertLess(elapsed, .85, phase + ' exceeded total budget tolerance')
                self.assertFalse(late.exists())
                self.assertEqual(requests, [])
                self.assertEqual(len(spawned), 1)
                self.assertIsNotNone(spawned[0].returncode)
                with self.assertRaises(ChildProcessError):
                    os.waitpid(spawned[0].pid, os.WNOHANG)

    def test_cli_rejections_are_fixed_and_exit_two(self):
        env = {'HOME': str(self.root), 'PATH': '/usr/bin:/bin', 'PIGI_TOKEN': TOKEN}
        for args in (['--token', TOKEN], ['--endpoint', 'http://example.test/' + TOKEN],
                     ['--token-file', str(self.root / TOKEN)], ['--token-file', str(self.root)]):
            result = subprocess.run([sys.executable, '-B', str(HERE / 'pigi_mcp.py'), *args],
                                    env=env, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 2)
            self.assertNotIn(TOKEN.encode(), result.stdout + result.stderr)
        env.pop('PIGI_TOKEN')
        with http_fixture() as (endpoint, requests):
            result = subprocess.run([sys.executable, '-B', str(HERE / 'pigi_mcp.py'), '--endpoint', endpoint],
                                    env=env, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(requests, [])

    def launcher(self, profile, config):
        home = self.root / 'h'
        support = home / 'Library/Application Support/pigi'
        support.mkdir(parents=True, exist_ok=True, mode=0o700)
        path = support / ('oneshot-full.json' if profile == 'full' else 'oneshot.json')
        path.write_text(json.dumps({'account': 'fixture@example.test',
                                   **({'senders': ['sender@example.test']} if profile == 'billing' else {}), **config}))
        path.chmod(0o600)
        scripts = self.root / 'scripts'
        scripts.mkdir(exist_ok=True)
        for name in ('pigi_oneshot.py', 'pigi_oneshot_full.py', 'pigi_mcp.py', 'transport.py', 'audit.py'):
            text = (HERE / name).read_text().replace('PINNED_HOME = "/Users/tr"', 'PINNED_HOME = ' + repr(str(home)))
            (scripts / name).write_text(text)
        launcher = self.root / 'launcher.sh'
        text = (HERE / 'pigi_oneshot.sh').read_text()
        import re
        for key, value in [('PYTHON', sys.executable), ('SCRIPT', str(scripts / 'pigi_oneshot.py')), ('HOME', str(home))]:
            text = re.sub(r"readonly PIGI_OS_" + key + r"='[^']*'", 'readonly PIGI_OS_' + key + "='" + value + "'", text)
        launcher.write_text(text)
        return launcher

    def test_both_profiles_config_cli_and_environment_end_to_end(self):
        for profile in ('billing', 'full'):
            for source in ('config', 'cli', 'environment'):
                with self.subTest(profile=profile, source=source), http_fixture() as (endpoint, requests):
                    config = {'endpoint': endpoint}
                    env = {'HOME': str(self.root), 'PATH': '/usr/bin:/bin'}
                    options = []
                    if source == 'config':
                        config['token_file'] = str(self.token_file)
                        env['PIGI_TOKEN'] = OTHER  # file wins, including in child
                    elif source == 'cli':
                        config['token_file'] = str(self.root / 'missing')
                        options = ['--token-file', str(self.token_file), '--endpoint', endpoint]
                    else:
                        env['PIGI_TOKEN'] = TOKEN
                    launcher = self.launcher(profile, config)
                    result = subprocess.run(['/bin/sh', str(launcher), profile, *options, 'accounts'],
                                            env=env, capture_output=True, timeout=8)
                    self.assertEqual(result.returncode, 0, result.stdout)
                    self.assertEqual(result.stderr, b'')
                    self.assertNotIn(TOKEN.encode(), result.stdout)
                    self.assertEqual(requests[0][1]['Authorization'], 'Bearer ' + TOKEN)
                    if profile == 'billing':
                        self.assertEqual(len(requests), 1)
                        self.assertEqual(requests[0][2]['params']['account'], 'fixture@example.test')
                    else:
                        # v2 full accounts enumerates Token grants; it must not
                        # pin the leftover oneshot-full.json account.
                        self.assertGreaterEqual(len(requests), 1)
                        self.assertEqual(requests[0][2]['method'], 'accounts')
                        self.assertNotIn('account', requests[0][2].get('params') or {})
                        self.assertNotIn('fixture@example.test', json.dumps(requests[0][2]))

    def test_launcher_preserves_malformed_environment_and_exit_two(self):
        with http_fixture() as (endpoint, requests):
            launcher = self.launcher('full', {'endpoint': endpoint})
            for token in ('', TOKEN + '\nextra', 'not-a-token'):
                result = subprocess.run(['/bin/sh', str(launcher), 'full', 'accounts'],
                    env={'PIGI_TOKEN': token}, capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stderr, b'')
                self.assertNotIn(TOKEN.encode(), result.stdout)
            self.assertEqual(requests, [])
