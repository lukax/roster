"""Drive a compiled test_local_model_router.swift against loopback-only HTTP workers."""
import argparse
from contextlib import contextmanager
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
from time import monotonic, sleep


HOST = '127.0.0.1'
CHAT = '/v1/chat/completions'
COMPLETION = '/v1/completions'


def event(model, delta, finish=None):
    chunk = {'id': 'chatcmpl-router', 'object': 'chat.completion.chunk', 'created': 100, 'model': model,
             'choices': [{'index': 0, 'delta': delta, 'finish_reason': finish}]}
    return b'data: ' + json.dumps(chunk).encode() + b'\n\n'


class Worker(BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def send_json(self, status, body):
        data = json.dumps(body, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path != '/v1/models': return self.send_error(404)
        if self.server.model is None:
            return self.send_json(503, {'error': {'message': 'Loading model'}})
        self.send_json(200, {'object': 'list', 'data': [self.server.model]})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        self.server.calls.append((self.path, body))
        model = self.server.model['id']
        if self.path == COMPLETION:
            if body['prompt'] == 'too long':
                return self.send_json(422, {'error': {'code': 'context_length', 'message': 'Prompt exceeds context'}})
            if body['prompt'] == 'worker stopped':
                return  # Simulate a worker shutting down before sending response headers.
            return self.send_json(200, {'object': 'text_completion', 'model': model,
                                        'choices': [{'text': 'Worker completion.', 'finish_reason': 'stop'}]})
        if self.path != CHAT: return self.send_error(404)
        if not body.get('stream'):
            return self.send_json(200, {'object': 'chat.completion', 'model': model,
                                        'choices': [{'message': {'role': 'assistant', 'content': 'Réponse.'}}]})
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream; charset=utf-8')
        self.end_headers()
        self.wfile.write(event(model, {'role': 'assistant', 'content': 'Hello from '}))
        self.wfile.flush()
        if body['messages'][-1].get('content') == 'gated stream':
            # The client must receive an event while the generation is still in progress.
            if not self.server.release.wait(timeout=8): return
        self.wfile.write(event(model, {'content': 'Roster.'}) + event(model, {}, 'stop') + b'data: [DONE]\n\n')


@contextmanager
def worker(wire_id=None, context=None):
    with ThreadingHTTPServer((HOST, 0), Worker) as server:
        server.model = ({'id': wire_id, 'object': 'model', 'owned_by': 'local', 'meta': {'n_ctx': context}}
                        if wire_id else None)
        server.calls = []
        server.release = threading.Event()
        thread = threading.Thread(target=server.serve_forever, kwargs={'poll_interval': .05}, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.release.set()
            server.shutdown()
            thread.join()


@contextmanager
def request(port, path, body=None):
    conn = HTTPConnection(HOST, port, timeout=6)
    try:
        if body is None:
            conn.request('GET', path)
        else:
            conn.request('POST', path, json.dumps(body).encode(), {'Content-Type': 'application/json'})
        with conn.getresponse() as response:
            yield response
    finally:
        conn.close()


def fetch(port, path, body=None, status=200):
    with request(port, path, body) as response:
        data = response.read()
        assert response.status == status, (path, response.status, data)
        assert response.headers.get_content_type() == 'application/json', response.headers
        return json.loads(data)


def chat(model, text, **options):
    return {'model': model, 'messages': [{'role': 'user', 'content': text}], **options}


def check_http(port, first, second, loading):
    assert fetch(port, '/health') == {'status': 'ok', 'models': 2}
    listing = fetch(port, '/v1/models')
    assert listing['object'] == 'list'
    rows = sorted(listing['data'], key=lambda row: row['id'])
    assert rows == [dict(first.model, id='fixture-a'), dict(second.model, id='fixture-b')], rows

    # A public ID wins even when it is the other worker's display alias.
    body = chat('fixture-a', 'réponds', temperature=0.25, max_tokens=32)
    reply = fetch(port, CHAT, body)
    assert reply['choices'][0]['message'] == {'role': 'assistant', 'content': 'Réponse.'}, reply
    assert first.calls == [(CHAT, dict(body, model=first.model['id'], reasoning_budget_tokens=3))], first.calls
    assert not second.calls, second.calls

    body = {'model': 'fixture-b', 'prompt': 'Complete this', 'stop': ['END', '\n']}
    reply = fetch(port, COMPLETION, body)
    assert reply['choices'][0] == {'text': 'Worker completion.', 'finish_reason': 'stop'}, reply
    assert second.calls == [(COMPLETION, dict(body, model=second.model['id']))], second.calls

    body = chat('wRiTeR', 'gated stream', stream=True)
    wire = first.model['id']
    with request(port, CHAT, body) as response:
        assert response.status == 200 and response.headers.get_content_type() == 'text/event-stream', response.headers
        try:
            assert response.readline() + response.readline() == event(wire, {'role': 'assistant', 'content': 'Hello from '})
        finally:
            first.release.set()
        assert response.read() == event(wire, {'content': 'Roster.'}) + event(wire, {}, 'stop') + b'data: [DONE]\n\n'
    assert first.calls[-1] == (CHAT, dict(body, model=wire)), first.calls

    # Local routing failures must not dispatch to a default or unverified worker.
    counts = (len(first.calls), len(second.calls))
    for payload, status in [([], 400), ({'messages': []}, 400), (chat('missing', 'q'), 404),
                            (chat('Twin', 'q'), 404), (chat('fixture-loading', 'q'), 503)]:
        assert fetch(port, CHAT, payload, status)['error']['message']
    assert fetch(port, '/v1/unknown', status=404)['error']['message']
    assert counts == (len(first.calls), len(second.calls)) and not loading.calls

    # HTTP errors retain the upstream status and diagnostic; loss of the worker
    # before headers is a gateway error, not a successful empty completion.
    assert fetch(port, COMPLETION, {'model': 'fixture-b', 'prompt': 'too long'}, 422) == {
        'error': {'code': 'context_length', 'message': 'Prompt exceeds context'}}
    assert fetch(port, COMPLETION, {'model': 'fixture-b', 'prompt': 'worker stopped'}, 502)['error']['message']


def check_omp_config(executable, home):
    # The copied configuration is a different path from the auto-linked plugin:
    # it addresses stable IDs on the unified port, without extension discovery.
    root = Path(home)
    agent = root / '.omp/agent'
    agent.mkdir(parents=True)
    (root / 'models.yml').replace(agent / 'models.yml')
    env = dict(PATH=os.environ['PATH'], HOME=home, CFFIXED_USER_HOME=home, PI_CODING_AGENT_DIR=str(agent),
               HTTP_PROXY='http://127.0.0.1:1', HTTPS_PROXY='http://127.0.0.1:1', NO_PROXY=HOST)
    result = subprocess.run([executable, '-p', '--offline', '--no-session', '--no-title', '--no-tools',
                             '--model', 'roster/fixture-a', 'Say hello.'], cwd=home, env=env,
                            capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=30)
    assert result.returncode == 0 and result.stdout.strip() == 'Hello from Roster.', (result.stderr, result.stdout)
    print('omp received a streamed reply through its copied unified-router config.')


def exercise(executable, opencode, omp):
    with tempfile.TemporaryDirectory() as home, worker('wire-a', 16384) as first, \
            worker('wire-b', 8192) as second, worker() as loading:
        # sync(enabled:port:) requires a concrete unprivileged port. Let the OS
        # choose one; the Swift host announces readiness only after its own bind.
        with socket.socket() as reservation:
            reservation.bind((HOST, 0))
            port = reservation.getsockname()[1]
        config = Path(home).resolve() / 'ready.json'
        args = [executable, str(port), *(str(w.server_port) for w in (first, second, loading)), str(config)]
        env = dict(os.environ, HOME=home, CFFIXED_USER_HOME=home)
        with subprocess.Popen(args, stdin=subprocess.PIPE, env=env) as proc:
            try:
                deadline = monotonic() + 12
                while not config.exists():
                    assert proc.poll() is None, f'Fixture host exited: {proc.returncode}'
                    assert monotonic() < deadline, 'Timed out starting router'
                    sleep(.02)
                check_http(port, first, second, loading)
                if opencode:
                    from opencode_client import check_opencode
                    check_opencode(opencode, config.read_text(), 'fixture-a')
                    check_opencode(opencode, (Path(home) / 'opencode.json').read_text(), 'fixture-b')
                    assert second.calls[-1][0] == CHAT and second.calls[-1][1]['model'] == second.model['id']
                if omp:
                    before = len(first.calls)
                    check_omp_config(omp, home)
                    # Fresh omp profiles must dispatch the user's turn directly, not
                    # queue reasoning-effort probe completions on the same worker.
                    sent = first.calls[before:]
                    assert len(sent) == 1, f'One omp turn submitted {len(sent)} worker requests'
                    _, body = sent[0]
                    assert body['chat_template_kwargs']['enable_thinking'] is False and 'reasoning_effort' not in body

                proc.stdin.write(b'retire-b\n')
                proc.stdin.flush()
                deadline = monotonic() + 6
                while fetch(port, '/health')['models'] != 1:
                    assert monotonic() < deadline, 'Retired worker is still advertised'
                    sleep(.02)
                assert [r['id'] for r in fetch(port, '/v1/models')['data']] == ['fixture-a']
                assert fetch(port, CHAT, chat('fixture-b', 'q'), 404)['error']['message']
                # The previously ambiguous display name now resolves to the surviving worker.
                assert fetch(port, CHAT, chat('Twin', 'q'))['choices'][0]['message']['content'] == 'Réponse.'
                assert first.calls[-1] == (CHAT, chat(first.model['id'], 'q'))
            finally:
                proc.stdin.close()
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
            assert proc.returncode == 0, f'Fixture host exited: {proc.returncode}'


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('router_host', help='compiled test_local_model_router.swift executable')
    parser.add_argument('--opencode', metavar='EXECUTABLE', help='also drive the router with this OpenCode CLI')
    parser.add_argument('--omp', metavar='EXECUTABLE', help='exercise the generated models.yml without the plugin')
    args = parser.parse_args()
    exercise(args.router_host, args.opencode, args.omp)
    print('test_local_model_router: OK')
