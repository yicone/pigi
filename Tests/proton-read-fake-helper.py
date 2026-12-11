#!/usr/bin/python3
"""Private-pipe synthetic session; deliberately no network or credential imports."""
import json
import sys

calls = 0
for line in sys.stdin:
    request = json.loads(line)
    method, params = request['method'], request['params']
    response = {'version': 1, 'id': request['id']}
    if method == 'hello':
        response['result'] = dict(protocol=1, helper_version='synthetic', max_frame_bytes=8388608,
                                  methods=['configure_network', 'login', 'list', 'decrypt', 'logout', 'session', 'mark_read'])
        if sys.argv[0].endswith('old-helper'):
            response['result']['methods'].remove('mark_read')
    elif method == 'configure_network':
        assert params['scheme'] == 'direct'
        response['result'] = {'configured': True}
    elif method == 'mark_read':
        assert not sys.argv[0].endswith('old-helper')
        assert params == {'id': 'a'}
        calls += 1
        if calls == 1:
            response['error'] = {'code': 'network'}
        else:
            response['result'] = {'marked_read': calls != 4}
    elif method == 'session':
        response['result'] = dict(uid='synthetic', access='rotated-' + str(calls), refresh='synthetic',
                                  salted='c3ludGhldGlj', email='fixture' + '@example.test')
    elif method == 'logout':
        response['result'] = {'logged_out': True}
    else:
        raise SystemExit('unexpected method')
    print(json.dumps(response), flush=True)
