"""Opt-in integration: python3 tests/test_splash_http.py WORKER FIRST_GGUF PACKAGE [PORT].

Only starts private, foreground workers, one lane on PORT and then two on PORT + 1 (any free ports
without one); no registration, agents, defaults, or downloads.
"""
import base64
import concurrent.futures
import contextlib
import http.client
import json
import math
import os
from pathlib import Path
import secrets
import socket
import struct
import subprocess
import sys
import threading
import time
import zlib


class Worker:
    """A private foreground worker and the requests the checks send it."""

    def __init__(self, worker, model, package, port=0, lanes=1, *, text_only=False):
        worker, model, package = map(lambda p: str(Path(p).absolute()), (worker, model, package))
        self.vision = not text_only and json.loads((Path(package) / 'model.json').read_text())['vision_format'] == 'gguf'
        self.alias, self.token = 'splash-test-' + secrets.token_hex(8), secrets.token_hex(32)
        with socket.socket() as bound:
            bound.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)  # a port this test has just used
            bound.bind(('127.0.0.1', int(port)))
            self.port = bound.getsockname()[1]
        env = dict(os.environ, ROSTER_IDLE_SWITCH_TOKEN=self.token)
        if text_only:
            # Admitted 4K, one lane, no vision allowance.
            env['ROSTER_RESERVATION_MIB'] = '25600'
        self.proc = subprocess.Popen([worker, '--model', model, '--package', package, '--alias', self.alias,
                                      '--host', '127.0.0.1', '--port', str(self.port), '--ctx-size', '4096',
                                      '--sleep-idle-seconds', '3'] + (['--parallel', str(lanes)] if lanes > 1 else [])
                                     + (['--mmproj', str(Path(package) / 'vision/mmproj.gguf')] if self.vision else []),
                                     env=env, stdin=subprocess.DEVNULL)

    def client(self, path, body=None, headers=None):
        conn = http.client.HTTPConnection('127.0.0.1', self.port, timeout=90)
        try:
            conn.request('GET' if body is None else 'POST', path, None if body is None else json.dumps(body),
                         {'Content-Type': 'application/json', **(headers or {})})
            return conn, conn.getresponse()
        except BaseException:
            conn.close()
            raise

    def fetch(self, path, body=None, status=200, headers=None):
        conn, response = self.client(path, body, headers)
        with contextlib.closing(conn), response:
            content = response.read()
            assert response.status == status, (path, response.status, content[:500])
            return json.loads(content)

    def children(self):
        result = subprocess.run(['/usr/bin/pgrep', '-P', str(self.proc.pid)], capture_output=True, text=True)
        assert result.returncode in (0, 1), result.stderr
        return set(result.stdout.split())

    def until(self, predicate, timeout):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            assert self.proc.poll() is None, ('worker exited', self.proc.returncode)
            if predicate():
                return
            time.sleep(.08)
        raise AssertionError('Timed out awaiting worker state')

    def started(self):
        try:
            # Never act on an unrelated listener that raced us for the ephemeral port.
            rows = self.fetch('/v1/models')['data']
            assert [r['id'] for r in rows] == [self.alias]
            return True
        except ConnectionRefusedError:
            return False

    def close(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=30)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()


def check_images(w):
    """No text in either picture. Identical prompts must not reuse another image's cached features."""
    path = '/v1/chat/completions'
    prompt = 'What color fills the image? Give just the English color name.'

    def picture(rgb):
        def chunk(tag, data):
            return struct.pack('>I', len(data)) + tag + data + struct.pack('>I', zlib.crc32(tag + data))
        header = struct.pack('>IIBBBBB', 256, 256, 8, 2, 0, 0, 0)
        pixels = (b'\0' + bytes(rgb) * 256) * 256
        png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header) + chunk(b'IDAT', zlib.compress(pixels)) + chunk(b'IEND', b'')
        return 'data:image/png;base64,' + base64.b64encode(png).decode('ascii')

    def request(url):
        return {'model': w.alias, 'temperature': 0, 'enable_thinking': False, 'max_tokens': 128, 'messages': [{'role': 'user', 'content': [
            {'type': 'text', 'text': prompt}, {'type': 'image_url', 'image_url': {'url': url}}]}]}

    red, blue = picture((255, 0, 0)), picture((0, 0, 255))
    w.fetch(path, request('https://unused.invalid/photo.png'), 400)
    w.fetch(path, request('data:image/png;base64,AAAA'), 400)
    if not w.vision:
        w.fetch(path, request(red), 400)
        return
    for url, expected in [(red, 'red'), (blue, 'blue'), (red, 'red')]:
        body = request(url)
        result = w.fetch(path, body)
        answer = result['choices'][0]['message']['content'].strip().lower()
        assert expected in answer and ('red' if expected == 'blue' else 'blue') not in answer, (expected, answer)
        count = result['usage']['prompt_tokens']
        assert count > 64 and result['timings']['prompt_n'] == count
        assert w.fetch('/v1/messages/count_tokens', {'model': w.alias, 'messages': [{'role': 'user', 'content': [
            {'type': 'text', 'text': prompt},
            {'type': 'image', 'source': {'type': 'base64', 'media_type': 'image/png', 'data': url.split(',')[1]}}]}]})['input_tokens'] == count
        assert w.fetch('/v1/responses/input_tokens', {'model': w.alias, 'input': [{'role': 'user', 'content': [
            {'type': 'input_text', 'text': prompt}, {'type': 'input_image', 'image_url': url}]}]})['input_tokens'] == count
    print('Verified actual image colors, cache isolation and multimodal token counts')


def single(w):
    client, fetch, children, until, started, alias, token, proc = w.client, w.fetch, w.children, w.until, w.started, w.alias, w.token, w.proc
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
        assert not props['is_sleeping'] and props['modalities']['vision'] == w.vision and props['default_generation_settings']['n_ctx'] == 4096
        assert ('vision' in models['models'][0]['capabilities']) == w.vision
        assert props['ui'] is False and props['chat_template_caps'] == dict(supports_tools=True, supports_tool_calls=True, supports_thinking=True)
        check_images(w)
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
        w.close()


def parallel(w):
    """Two lanes: requests run side by side, each with its own stream, usage, queue place and cancellation."""
    fetch, children, until, alias = w.fetch, w.children, w.until, w.alias
    chat_path = '/v1/chat/completions'
    # Prose the draft cannot run ahead of, so a stream lasts long enough to work beside.
    prose = {'model': alias, 'temperature': 0, 'max_tokens': 3600, 'stream': True, 'stream_options': {'include_usage': True},
             'cache_prompt': False, 'prompt': 'The history of the steam engine begins with'}

    class Stream:
        """A streaming request on a socket of its own, read on a thread until it ends or is cut."""

        def __init__(self, path, body):
            self.frames, self.text, self.done = [], 0, threading.Event()
            payload = json.dumps(body).encode()
            self.sock = socket.create_connection(('127.0.0.1', w.port), timeout=90)
            self.sock.sendall(b'POST %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n'
                              % (path.encode(), w.port, len(payload)) + payload)
            self.lines = self.sock.makefile('rb')
            assert self.lines.readline().split()[1] == b'200'
            self.thread = threading.Thread(target=self.read)
            self.thread.start()

        def read(self):
            try:
                for line in self.lines:
                    if line.startswith(b'data: ') and line.strip() != b'data: [DONE]':
                        frame = json.loads(line[6:])
                        self.frames.append(frame)
                        self.text += any(c.get('text') or c.get('delta', {}).get('content') for c in frame.get('choices', []))
            except OSError:
                pass  # cut by disconnect
            finally:
                self.done.set()

        def finish(self):
            return next((c['finish_reason'] for f in self.frames for c in f.get('choices', []) if c.get('finish_reason')), None)

        def disconnect(self):
            self.sock.shutdown(socket.SHUT_RDWR)
            self.thread.join(30)
            self.sock.close()

    def short(word, **options):
        return dict({'model': alias, 'temperature': 0, 'max_tokens': 24, 'cache_prompt': False,
                     'messages': [{'role': 'user', 'content': 'Reply with exactly this one word and nothing else: ' + word}]}, **options)

    try:
        until(w.started, 180)
        engine = children()
        assert len(engine) == 1 and fetch('/props')['total_slots'] == 2
        # A long decoder, and once it has produced 100 output events a short cold request beside it:
        # the short one finishes while the decoder is still going.
        decoder = Stream('/v1/completions', prose)
        until(lambda: decoder.text >= 100, 60)
        beside = fetch(chat_path, short('PINEAPPLE'))
        assert beside['choices'][0]['finish_reason'] == 'stop' and 'PINEAPPLE' in beside['choices'][0]['message']['content']
        assert not decoder.done.is_set(), 'the side request waited for the decoder'
        # With both lanes taken a third request waits its turn instead of failing.
        second = Stream('/v1/completions', prose)
        until(lambda: second.text >= 50, 60)
        with concurrent.futures.ThreadPoolExecutor(3) as pool:
            queued = pool.submit(fetch, chat_path, short('BANANA'))
            time.sleep(1)
            assert not queued.done() and not decoder.done.is_set()
            # One client goes away: its lane goes to the waiting request; the other stream is untouched.
            before = decoder.text
            second.disconnect()
            assert 'BANANA' in queued.result(timeout=30)['choices'][0]['message']['content']
            assert not decoder.done.is_set() and children() == engine
        # The decoder ran through all of it at its own pace and ended on its own terms.
        assert decoder.done.wait(60) and decoder.text > before and decoder.finish() in ('length', 'stop')
        usage = decoder.frames[-1]['usage']
        assert 0 < usage['completion_tokens'] <= prose['max_tokens'] and children() == engine
        assert (decoder.finish() == 'length') == (usage['completion_tokens'] == prose['max_tokens'])
        # Each request keeps its own channels and counts beside another: reasoning stays with the
        # request that thinks, a tool call with the request that was offered the tool.
        thinks = short('CHERRY', enable_thinking=True, max_tokens=300)
        tool = {'type': 'function', 'function': {'name': 'lookup_path', 'description': 'Looks a path up.', 'parameters': {
            'type': 'object', 'properties': {'path': {'type': 'string'}}, 'required': ['path']}}}
        calls = dict(short('unused'), tools=[tool], max_tokens=120, messages=[
            {'role': 'user', 'content': 'Call lookup_path with path /tmp/quince. Do not answer in words.'}])
        alone = [fetch(chat_path, body) for body in (thinks, calls)]
        for _ in range(3):
            with concurrent.futures.ThreadPoolExecutor(2) as pool:
                thought, called = [f.result(timeout=60) for f in [pool.submit(fetch, chat_path, body) for body in (thinks, calls)]]
            for got, solo in ((thought, alone[0]), (called, alone[1])):
                assert got['usage']['prompt_tokens'] == got['timings']['prompt_n'] == solo['usage']['prompt_tokens']
                assert got['usage']['completion_tokens'] == got['timings']['predicted_n'] > 0
            message = thought['choices'][0]['message']
            assert message.get('reasoning_content') and 'CHERRY' in message['content'] and 'tool_calls' not in message
            assert 'quince' not in json.dumps(message)
            message = called['choices'][0]['message']
            assert 'reasoning_content' not in message and 'CHERRY' not in json.dumps(message)
            assert [c['function']['name'] for c in message['tool_calls']] == ['lookup_path'] and called['choices'][0]['finish_reason'] == 'tool_calls'
            assert json.loads(message['tool_calls'][0]['function']['arguments']) == {'path': '/tmp/quince'}
        # Two requests wake a sleeping worker together: one engine serves both.
        until(lambda: fetch('/props')['is_sleeping'], 15)
        assert not children()
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            woke = [f.result(timeout=120) for f in [pool.submit(fetch, chat_path, short(word)) for word in ('DAMSON', 'ELDERBERRY')]]
        assert ['DAMSON' in woke[0]['choices'][0]['message']['content'], 'ELDERBERRY' in woke[1]['choices'][0]['message']['content']] == [True, True]
        assert len(children()) == 1 and not fetch('/props')['is_sleeping']
        print('Splash HTTP two lanes: side request, queue, slot-local cancellation, per-request channels and wake passed')
    finally:
        w.close()


def check_text_only(worker, model, package):
    # Reuse a previous backend's port while its server-side socket is still in TIME_WAIT.
    with socket.socket() as previous:
        previous.bind(('127.0.0.1', 0))
        previous.listen()
        address = previous.getsockname()
        with socket.create_connection(address, timeout=5) as client:
            accepted, _ = previous.accept()
            accepted.close()
            assert client.recv(1) == b''
    w = Worker(worker, model, package, address[1], text_only=True)
    try:
        w.until(w.started, 180)
        assert not w.fetch('/props')['modalities']['vision']
        assert 'vision' not in w.fetch('/v1/models')['models'][0]['capabilities']
        check_images(w)
        query = dict(model=w.alias, prompt='The capital of France is', max_tokens=4, temperature=0)
        assert w.fetch('/v1/completions', query)['choices'][0]['text']
        w.until(lambda: w.fetch('/props')['is_sleeping'], 15)
        assert w.fetch('/v1/completions', query)['choices'][0]['text']
        assert not w.fetch('/props')['modalities']['vision']
        print('Verified text-only Splash at the lower reservation, image rejection and wake')
    finally:
        w.close()


def main(worker, model, package, port=0):
    if (Path(package) / 'vision/mmproj.gguf').is_file():
        check_text_only(worker, model, package)
    single(Worker(worker, model, package, port))
    parallel(Worker(worker, model, package, int(port) and int(port) + 1, lanes=2))


if __name__ == '__main__':
    if len(sys.argv) not in (4, 5):
        sys.exit(__doc__)
    main(*sys.argv[1:])
