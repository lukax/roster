"""Opt-in integration: python3 tests/test_splash_http.py WORKER FIRST_GGUF PACKAGE [PORT].

Only starts a private, foreground worker; no registration, agents, defaults, or downloads.
"""
import concurrent.futures
import contextlib
import http.client
import json
import math
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import time


def main(worker, model, package, port=0):
    worker, model, package = map(lambda p: str(Path(p).absolute()), (worker, model, package))
    alias, token = 'splash-test-' + secrets.token_hex(8), secrets.token_hex(32)
    with socket.socket() as bound:
        bound.bind(('127.0.0.1', int(port)))
        port = bound.getsockname()[1]
    env = dict(os.environ, ROSTER_IDLE_SWITCH_TOKEN=token)
    proc = subprocess.Popen([worker, '--model', model, '--package', package, '--alias', alias,
                             '--host', '127.0.0.1', '--port', str(port), '--ctx-size', '4096',
                             '--sleep-idle-seconds', '3'], env=env, stdin=subprocess.DEVNULL)

    def client(path, body=None, headers=None):
        conn = http.client.HTTPConnection('127.0.0.1', port, timeout=90)
        try:
            conn.request('GET' if body is None else 'POST', path, None if body is None else json.dumps(body),
                         {'Content-Type': 'application/json', **(headers or {})})
            return conn, conn.getresponse()
        except BaseException:
            conn.close()
            raise

    def fetch(path, body=None, status=200, headers=None):
        conn, response = client(path, body, headers)
        with contextlib.closing(conn), response:
            content = response.read()
            assert response.status == status, (path, response.status, content[:500])
            return json.loads(content)

    def children():
        result = subprocess.run(['/usr/bin/pgrep', '-P', str(proc.pid)], capture_output=True, text=True)
        assert result.returncode in (0, 1), result.stderr
        return set(result.stdout.split())

    def until(predicate, timeout):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            assert proc.poll() is None, ('worker exited', proc.returncode)
            if predicate():
                return
            time.sleep(.08)
        raise AssertionError('Timed out awaiting worker state')

    def started():
        try:
            # Never act on an unrelated listener that raced us for the ephemeral port.
            rows = fetch('/v1/models')['data']
            assert [r['id'] for r in rows] == [alias]
            return True
        except ConnectionRefusedError:
            return False

    auth = {'x-roster-idle-token': token}
    shutdown = '/roster/shutdown-if-sleeping'
    raw = {'model': alias, 'prompt': 'def fibonacci(n):\n    ', 'temperature': 0, 'max_tokens': 16}
    chat_path = '/v1/chat/completions'
    try:
        until(started, 180)
        first = children()
        assert len(first) == 1, ('expected one resident native child', first)
        assert fetch('/health')['status'] == 'ok'
        props, models = fetch('/props'), fetch('/v1/models')
        assert not props['is_sleeping'] and not props['modalities']['vision'] and props['default_generation_settings']['n_ctx'] == 4096
        assert models['data'][0]['meta']['n_ctx'] == 4096 and 'tools' in models['models'][0]['capabilities']
        for path in ['/', '/index.html', '/slots']:
            fetch(path, status=404)
        fetch('/v1/embeddings', {}, 404)
        fetch(shutdown, {}, 403)
        fetch(shutdown, {}, 409, auth)
        fetch(chat_path, {'model': 'wrong'}, 404)
        fetch('/v1/completions', dict(raw, prompt='hello ' * 8192), 400)
        fetch(chat_path, {'messages': [{'role': 'user', 'content': [{'type': 'image_url', 'image_url': {'url': 'https://unused.invalid'}}]}]}, 400)

        # The compiled worker must pass the full history and tooling to the tokenizer, not just
        # concatenate visible content. Growing each independently must change actual token usage.
        def with_history(description='A function.', prior='a'):
            return {'model': alias, 'temperature': 0, 'max_tokens': 1,
                    'tools': [{'type': 'function', 'function': {'name': 'lookup', 'description': description,
                               'parameters': {'type': 'object', 'properties': {'path': {'type': 'string'}}, 'required': ['path']}}}],
                    'messages': [{'role': 'user', 'content': 'Look up the path.'},
                                 {'role': 'assistant', 'content': None, 'tool_calls': [{'type': 'function', 'id': 'a', 'function':
                                   {'name': 'lookup', 'arguments': json.dumps({'path': prior})}}]},
                                 {'role': 'tool', 'tool_call_id': 'a', 'content': 'found'}, {'role': 'user', 'content': 'Say OK.'}]}

        n = fetch(chat_path, with_history())['usage']['prompt_tokens']
        assert fetch(chat_path, with_history(description='a longer description ' * 40))['usage']['prompt_tokens'] > n + 20
        assert fetch(chat_path, with_history(prior='a prior file path ' * 40))['usage']['prompt_tokens'] > n + 20
        # The system message and tools are cached apart from the conversation: another conversation
        # that shares them computes only its own turns, and a next turn only what follows the last.
        def session(question):
            body = with_history(description='Looks a path up in the index. ' * 40)
            body['messages'] = [{'role': 'system', 'content': 'You answer in one word. ' * 40}, {'role': 'user', 'content': question}]
            return dict(body, max_tokens=8)

        turn = session('Name a colour.')
        said = fetch(chat_path, turn)
        other = fetch(chat_path, session('Name an animal.'))['timings']
        assert said['timings']['prompt_n'] - said['timings']['cache_n'] > 256 > 64 >= other['prompt_n'] - other['cache_n'] > 0
        assert other['cache_n'] % 32 == 0 and other['cache_kv_n'] >= other['cache_n']
        turn['messages'] += [said['choices'][0]['message'], {'role': 'user', 'content': 'Another.'}]
        assert fetch(chat_path, turn)['timings']['cache_n'] >= said['usage']['prompt_tokens'] - 40
        # External callers keep the exact prompt. Only the native opt-in bounds tool-result text;
        # independently re-rendering the marked prefix must reproduce the reported prompt size.
        evidence = with_history()
        evidence['max_tokens'] = 16
        tool = evidence['messages'][2]
        tool['content'] = '図表é🙂 42\n' * 1300
        fetch(chat_path, evidence, 400)
        fitted = fetch(chat_path, dict(evidence, roster_fit_tool_results=True))
        cap = fitted['timings']['roster_tool_result_byte_cap']
        marker = '\n[Tool output truncated for context]'
        tool['content'] = tool['content'].encode()[:cap - len(marker)].decode('utf-8', errors='ignore') + marker
        marked = fetch(chat_path, evidence)
        assert fitted['usage']['prompt_tokens'] == marked['usage']['prompt_tokens'] <= 4096 - evidence['max_tokens']
        assert 'roster_tool_result_byte_cap' not in marked['timings']
        evidence['messages'][0]['content'] = 'user-controlled only ' * 5000
        fetch(chat_path, dict(evidence, roster_fit_tool_results=True), 400)
        # A one-token thinking-mode reply cannot contain any visible answer before its closing
        # delimiter: the token is reasoning, counted and kept out of the answer.
        hidden = {'model': alias, 'enable_thinking': True, 'max_tokens': 1,
                  'messages': [{'role': 'user', 'content': 'Calculate 4872 * 7133.'}]}
        result = fetch(chat_path, hidden)
        message = result['choices'][0]['message']
        assert message['content'] == '' and set(message) <= {'role', 'content', 'reasoning_content'}
        assert result['usage']['completion_tokens'] == 1 and result['timings']['predicted_n'] == 1
        # Reasoning returns beside the answer and ends at its budget, which leaves the answer room.
        # Sent back with its turn, the template renders it for the model again.
        thought = fetch(chat_path, dict(hidden, max_tokens=256, thinking_budget_tokens=48))['choices'][0]['message']
        assert thought['reasoning_content'] and thought['content']

        def resumed(turn):
            later = hidden['messages'] + [turn, {'role': 'user', 'content': 'Halve it.'}]
            return fetch(chat_path, dict(hidden, messages=later))['usage']['prompt_tokens']
        assert resumed(thought) > resumed({'role': 'assistant', 'content': thought['content']})
        fetch(chat_path, dict(hidden, thinking_budget_tokens=-2), 400)

        def frames(path, payload):
            conn, resp = client(path, dict(payload, stream=True, stream_options={'include_usage': True}, timings_per_token=True))
            with contextlib.closing(conn), resp:
                assert resp.status == 200 and resp.getheader('Content-Type').startswith('text/event-stream')
                data = [line[6:].strip() for line in resp if line.startswith(b'data: ')]
                assert data[-1] == b'[DONE]'
                return [json.loads(line) for line in data[:-1]]

        hidden_chunks = frames(chat_path, hidden)
        assert not any(c.get('delta', {}).get('content') for f in hidden_chunks for c in f['choices'])
        a = {'model': alias, 'thinking': {'type': 'enabled'}, 'messages': hidden['messages']}
        r = {'model': alias, 'input': hidden['messages'][0]['content'], 'enable_thinking': True}
        assert fetch('/v1/messages/count_tokens', a)['input_tokens'] == result['usage']['prompt_tokens']
        assert fetch('/v1/responses/input_tokens', r)['input_tokens'] == result['usage']['prompt_tokens']
        chunks = frames('/v1/completions', raw)
        usage = chunks[-1]['usage']
        timing = next(f['timings'] for f in chunks if f.get('choices') and f['choices'][0].get('finish_reason'))
        assert timing['predicted_n'] == usage['completion_tokens'] > 0 and timing['prompt_n'] == usage['prompt_tokens'] > 0
        assert usage['total_tokens'] == usage['completion_tokens'] + usage['prompt_tokens']
        assert ''.join(c['text'] for f in chunks for c in f['choices'])
        if timing['decoded_after_first_batch'] > 0:
            assert math.isclose(timing['predicted_per_second'], timing['decoded_after_first_batch'] * 1000 / timing['predicted_ms'])
            assert any(f.get('timings', {}).get('predicted_per_second', 0) > 0 and not f['choices'] for f in chunks)

        conn, resp = client(chat_path, dict(hidden, stream=True, max_tokens=3800))
        with contextlib.closing(conn), resp, concurrent.futures.ThreadPoolExecutor(1) as pool:
            assert resp.status == 200 and resp.readline().startswith(b'data: ')
            # A second request waits for the single slot instead of failing.
            queued = pool.submit(fetch, '/v1/completions', dict(raw, max_tokens=1))
            time.sleep(1)
            assert not queued.done()
            # Disconnecting cancels the stream and releases the slot to the waiting request,
            # without killing the worker or orphaning a child and spawning another.
            conn.close()
            assert queued.result(timeout=30)['usage']['completion_tokens'] == 1
        assert children() == first
        until(lambda: fetch('/props')['is_sleeping'], 15)
        assert not children() and fetch('/health')['status'] == 'ok' and fetch('/v1/models')['data'][0]['id'] == alias
        fetch(shutdown, {}, 403, {'x-roster-idle-token': 'incorrect'})
        assert not children()
        fetch('/v1/completions', dict(raw, max_tokens=1))
        second = children()
        assert len(second) == 1 and not first.intersection(second) and not fetch('/props')['is_sleeping']
        until(lambda: fetch('/props')['is_sleeping'], 15)
        assert not children() and fetch(shutdown, {}, 200, auth)['status'] == 'shutting_down'
        assert proc.wait(timeout=10) == 0
        print('Splash HTTP streaming, tool history, cancellation and unload/wake/shutdown passed')
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=30)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


if __name__ == '__main__':
    if len(sys.argv) not in (4, 5):
        sys.exit(__doc__)
    main(*sys.argv[1:])
