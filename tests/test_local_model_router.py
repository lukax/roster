"""Drive a compiled test_local_model_router.swift against loopback-only HTTP workers."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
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
MESSAGES = '/v1/messages'
COUNT_TOKENS = '/v1/messages/count_tokens'
RESPONSES = '/v1/responses'
RESPONSES_INPUT = '/v1/responses/input_tokens'
EMBEDDINGS = '/v1/embeddings'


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
        if self.path == '/props' and self.server.model:
            first = self.server.model['id'] == 'wire-a'
            tools = self.server.model['id'] in ('wire-a', 'wire-c')
            return self.send_json(200, {'modalities': {'vision': first},
                                        'chat_template': '{% if enable_thinking %}' if first else '{{ messages }}',
                                        'chat_template_caps': {'supports_tools': tools, 'supports_tool_calls': tools}})
        if self.path != '/v1/models': return self.send_error(404)
        if self.server.model is None:
            self.server.loading_probe.set()
            return self.send_json(503, {'error': {'message': 'Loading model'}})
        self.send_json(200, {'object': 'list', 'data': [self.server.model]})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        self.server.calls.append((self.path, body))
        self.server.last_headers = dict(self.headers.items())
        model = self.server.model['id']
        if self.path == COMPLETION:
            if body['prompt'] == 'too long':
                return self.send_json(422, {'error': {'code': 'context_length', 'message': 'Prompt exceeds context'}})
            if body['prompt'] == 'worker stopped':
                return  # Simulate a worker shutting down before sending response headers.
            return self.send_json(200, {'object': 'text_completion', 'model': model,
                                        'choices': [{'text': 'Worker completion.', 'finish_reason': 'stop'}]})
        if self.path == MESSAGES:
            return self.send_json(200, {'id': 'msg_1', 'type': 'message', 'role': 'assistant', 'model': model,
                                        'content': [{'type': 'text', 'text': 'Anthropic reply.'}]})
        if self.path == COUNT_TOKENS:
            return self.send_json(200, {'input_tokens': 42})
        if self.path == RESPONSES:
            return self.send_json(200, {'id': 'resp_1', 'object': 'response', 'model': model, 'output_text': 'Codex reply.'})
        if self.path == RESPONSES_INPUT:
            return self.send_json(200, {'input_tokens': 17})
        if self.path == EMBEDDINGS:
            return self.send_json(200, {'object': 'list', 'model': model, 'data': [{'embedding': [0.1, 0.2]}]})
        if self.path != CHAT: return self.send_error(404)
        if not body.get('stream'):
            if body['messages'][-1].get('content') == 'broken tool':
                return self.send_json(200, {
                    'object': 'chat.completion', 'model': model,
                    'timings': {'prompt_n': 100, 'cache_n': 80, 'predicted_per_second': 123.5},
                    'choices': [{'message': {
                        'role': 'assistant', 'content': None,
                        'tool_calls': [{'id': 'c1', 'type': 'function',
                                        'function': {'name': 'read_file', 'arguments': '{"path": "a.txt",}'}}]
                    }, 'finish_reason': 'tool_calls'}]
                })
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
        opening = body['messages'][0].get('content')
        gate = self.server.gates.get(opening) if isinstance(opening, str) else None
        if gate:
            # Hold this reply alone until the test releases it, so two can be answered in either order.
            gate[0].set()
            if not gate[1].wait(timeout=8): return
        self.wfile.write(event(model, {'content': 'Roster.'}) + event(model, {}, 'stop') + b'data: [DONE]\n\n')


@contextmanager
def worker(wire_id=None, context=None):
    with ThreadingHTTPServer((HOST, 0), Worker) as server:
        server.model = ({'id': wire_id, 'object': 'model', 'owned_by': 'local', 'meta': {'n_ctx': context}}
                        if wire_id else None)
        server.calls = []
        server.release = threading.Event()
        server.gates = {}
        server.loading_probe = threading.Event()
        thread = threading.Thread(target=server.serve_forever, kwargs={'poll_interval': .05}, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.release.set()
            server.shutdown()
            thread.join()


@contextmanager
def request(port, path, body=None, extra_headers=None):
    conn = HTTPConnection(HOST, port, timeout=6)
    try:
        if body is None:
            conn.request('GET', path)
        else:
            headers = {'Content-Type': 'application/json'}
            if extra_headers:
                headers.update(extra_headers)
            conn.request('POST', path, json.dumps(body).encode(), headers)
        with conn.getresponse() as response:
            yield response
    finally:
        conn.close()


def fetch(port, path, body=None, status=200, extra_headers=None):
    with request(port, path, body, extra_headers=extra_headers) as response:
        data = response.read()
        assert response.status == status, (path, response.status, data)
        assert response.headers.get_content_type() == 'application/json', response.headers
        return json.loads(data)


def chat(model, text, **options):
    return {'model': model, 'messages': [{'role': 'user', 'content': text}], **options}


def check_tool_loops(port, server, model):
    def history(path, n=6, name='eval', notice=False, period=1, drift=False):
        messages = []
        for i in range(n):
            cid = f'call_{i}'
            code = f'inspect {i % period}' if period > 1 else 'inspect'
            offset = i if drift else 0
            args = json.dumps({'code': code, 'offset': offset}) if i % 2 else json.dumps({'offset': offset, 'code': code}, indent=1)
            output = f'data-watch: {i % period}' if period > 1 else 'data-watch: null'
            if path == CHAT:
                messages += [{'role': 'assistant', 'tool_calls': [{'id': cid, 'type': 'function',
                              'function': {'name': name, 'arguments': args}}]},
                             {'role': 'tool', 'tool_call_id': cid, 'content': output}]
            elif path == MESSAGES:
                messages += [{'role': 'assistant', 'content': [{'type': 'tool_use', 'id': cid, 'name': name, 'input': json.loads(args)}]},
                             {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': cid, 'content': 'data-watch: null'}]}]
            else:
                messages += [{'type': 'function_call', 'call_id': cid, 'name': name, 'arguments': args},
                             {'type': 'function_call_output', 'call_id': cid, 'output': 'data-watch: null'}]
            if notice:
                messages.append({'role': 'user', 'content': [{'type': 'text', 'text':
                                 f'<system-interrupt reason="tool_call_loop_detected">\nRepeated {i+1} times.\n</system-interrupt>'}]})
        return messages

    def submit(path, messages, mode='pass'):
        key = 'input' if path in (RESPONSES, RESPONSES_INPUT) else 'messages'
        before = len(server.calls)
        with request(port, path, {'model': model, key: messages}) as raw:
            data = raw.read()
            assert raw.status == (400 if mode == 'block' else 200), (path, raw.status, data)
            loop = raw.getheader('X-Roster-Loop')
        response = json.loads(data)
        if mode == 'block':
            assert response['error']['code'] == 'repeated_tool_loop' and len(server.calls) == before
            assert 'Most repeated: ' in response['error']['message'] and 'Send a new message' in response['error']['message'], response
            return
        assert len(server.calls) == before + 1
        body = server.calls[-1][1]
        sent = body[key]
        if mode == 'pass':
            assert sent == messages and loop is None, (sent[-1], loop)
            return
        assert loop and loop.startswith('nudge; kind='), loop
        # The forwarded request ends with a corrective note the client never stores.
        if path == MESSAGES:
            assert sent[:-1] == messages[:-1] and sent[-1]['content'][:-1] == messages[-1]['content'], sent[-1]
            note = sent[-1]['content'][-1]['text']
        else:
            assert sent[:-1] == messages and sent[-1]['role'] == 'user', sent[-1]
            note = sent[-1]['content']
        assert 'enable_thinking' not in body and 'thinking' not in body, body
        assert note.startswith('<system-reminder>') and 'Do not repeat them' in note, note
        return note

    for path in (CHAT, MESSAGES, RESPONSES):
        submit(path, history(path, 2))
        submit(path, history(path, 3), 'nudge')
        submit(path, history(path, 11), 'nudge')
        submit(path, history(path, 12), 'block')
        submit(path, history(path, 12) + [{'role': 'user', 'content': 'Try once more.'}])
        submit(path, history(path, 12, name='wait'))
        submit(path, history(path, 12, name='poll'))
    submit(COUNT_TOKENS, history(MESSAGES, 12))
    submit(RESPONSES_INPUT, history(RESPONSES, 12))
    redirected = history(CHAT, 12, notice=True)
    submit(CHAT, redirected, 'block')
    redirected[-1]['content'].append({'type': 'text', 'text': 'New instruction'})
    submit(CHAT, redirected)
    for change in ('output', 'offset', 'missing', 'name', 'user'):
        h = history(CHAT)
        if change == 'output': h[-5]['content'] = 'data-watch: updated'
        if change == 'offset': h[-4]['tool_calls'][0]['function']['arguments'] = '{"code":"inspect","offset":1}'
        if change == 'missing': h[-1]['tool_call_id'] = 'unmatched'
        if change == 'name': h[-2]['tool_calls'][0]['function']['name'] = 'different'
        if change == 'user': h.insert(-2, {'role': 'user', 'content': 'Try again'})
        # A drifting argument breaks the identical-call run but keeps one output: nudged, not refused.
        submit(CHAT, h, 'nudge' if change == 'offset' else 'pass')
    parallel = []
    for call, output in zip(history(CHAT, 12)[::2], history(CHAT, 12)[1::2]):
        cid = output['tool_call_id'] + '-second'
        call['tool_calls'].append({'type': 'function', 'id': cid, 'function': {'name': 'read', 'arguments': '{}'}})
        parallel.extend([call, {'role': 'tool', 'tool_call_id': cid, 'content': 'other result'}, output])
    submit(CHAT, parallel, 'block')
    parallel[-2]['content'] = 'changed'
    # One changed result breaks the run but leaves only two distinct calls in the window.
    submit(CHAT, parallel, 'nudge')
    relabeled = history(CHAT, 12)
    for n, item in enumerate(relabeled[::2]):
        args = json.loads(item['tool_calls'][0]['function']['arguments'])
        item['tool_calls'][0]['function']['arguments'] = json.dumps({**args, 'title': f'Check keys v{n}', 'i': f'try {n}'})
    submit(CHAT, relabeled, 'block')
    # Cycles: read A, read B, read C, read A, … nudge after three cycles and refuse after six.
    assert 'cycle of 3 calls' in submit(CHAT, history(CHAT, 9, period=3), 'nudge')
    submit(CHAT, history(CHAT, 8, period=3))
    submit(CHAT, history(CHAT, 17, period=3), 'nudge')
    submit(CHAT, history(CHAT, 18, period=3), 'block')
    submit(CHAT, history(CHAT, 24, period=4), 'block')
    # Drifting arguments (a growing range, a counter) with one unchanging output.
    submit(CHAT, history(CHAT, 3, drift=True))
    assert 'repeated or only extended' in submit(CHAT, history(CHAT, 4, drift=True), 'nudge')
    submit(CHAT, history(CHAT, 15, drift=True), 'nudge')
    submit(CHAT, history(CHAT, 16, drift=True), 'block')
    # One more appended check per call: each output only extends the last.
    grown = history(CHAT, 4, drift=True)
    for n, item in enumerate(grown[1::2]):
        item['content'] = '\n'.join(['68'] * (n + 1))
    submit(CHAT, grown, 'nudge')
    # A series of silent writes is not a loop.
    silent = history(CHAT, 16, drift=True)
    for item in silent[1::2]:
        item['content'] = ''
    submit(CHAT, silent)
    # Bursts that each stop short of a run (A A B A A C …) still revisit the same few calls.
    def bursts(n):
        h = history(CHAT, n)
        for k, item in enumerate(h[::2]):
            code = 'inspect' if k % 3 else f'other {(k // 3) % 3}'
            item['tool_calls'][0]['function']['arguments'] = json.dumps({'code': code, 'offset': 0})
            h[2 * k + 1]['content'] = f'result {code}'
        return h
    submit(CHAT, bursts(11))
    assert 'only 4 different calls' in submit(CHAT, bursts(12), 'nudge')
    submit(CHAT, bursts(24), 'block')
    # Rotating a few variants with an occasional new call: distinct stays above 6 in 24
    # rounds, but 10 or more of them revisit a call and result already seen.
    def rotation(n, every):
        h = history(CHAT, n)
        for k, item in enumerate(h[::2]):
            code = f'variant {k % 3}' if k % every else f'search {k}'
            item['tool_calls'][0]['function']['arguments'] = json.dumps({'code': code})
            h[2 * k + 1]['content'] = f'result {code}'
        return h
    submit(CHAT, rotation(23, 4), 'nudge')
    submit(CHAT, rotation(24, 4), 'block')
    submit(CHAT, rotation(24, 3), 'block')
    submit(CHAT, rotation(24, 2))
    # A repeated check paired with one new call per reply: no round repeats as a whole,
    # but the check itself keeps returning the same result.
    def paired(n, every):
        mixed, out = rotation(n, every), []
        for k in range(n):
            cid = f'pair_{k}'
            mixed[2 * k]['tool_calls'].append({'id': cid, 'type': 'function', 'function': {'name': 'eval', 'arguments': json.dumps({'code': f'new {k}'})}})
            out += [mixed[2 * k], mixed[2 * k + 1], {'role': 'tool', 'tool_call_id': cid, 'content': f'new result {k}'}]
        return out
    submit(CHAT, paired(24, 4), 'block')
    submit(CHAT, paired(24, 2))
    assert 'variant' in submit(CHAT, paired(12, 100), 'nudge')
    submit(CHAT, paired(11, 100))
    # A short identical run at the end must not hide a refusal the window already earned.
    tail = rotation(24, 4)
    for k in (21, 22, 23):
        tail[2 * k]['tool_calls'][0]['function']['arguments'] = json.dumps({'code': 'variant 0'})
        tail[2 * k + 1]['content'] = 'result variant 0'
    submit(CHAT, tail, 'block')
    # Healthy: after each edit, rerun the same check, lint and test with identical output.
    def edit_and_retest(edits, applied='ok'):
        h = []
        for k in range(edits):
            for name, code, out in [('edit', f'change {k}', applied), ('eval', 'check', 'same'), ('eval', 'lint', 'clean'), ('eval', 'test', 'pass')]:
                cid = f'e{k}-{code}'
                h += [{'role': 'assistant', 'tool_calls': [{'id': cid, 'type': 'function', 'function': {'name': name, 'arguments': json.dumps({'code': code})}}]},
                      {'role': 'tool', 'tool_call_id': cid, 'content': out}]
        return h
    submit(CHAT, edit_and_retest(10))
    # A rejected edit changed nothing, so the same checks still count as repeats.
    submit(CHAT, edit_and_retest(10, 'Edit rejected: stale tag'), 'block')

    # Two requests to one model at once, as a Splash model with two lanes serves them: the verdict, its
    # header and its corrective note belong to the looping request alone, and neither reply waits for the other.
    def together(mode, first_done):
        order = ['healthy', 'looping']
        bodies = {name: {'model': model, 'stream': True, 'messages': [{'role': 'user', 'content': 'gate ' + name}] + turns}
                  for name, turns in [('healthy', history(CHAT, 2)), ('looping', history(CHAT, 12 if mode == 'block' else 3))]}
        server.gates = {'gate ' + name: (threading.Event(), threading.Event()) for name in order}
        got = {name: {'headers': threading.Event()} for name in order}
        before = len(server.calls)

        def send(name):
            with request(port, CHAT, bodies[name]) as raw:
                got[name].update(status=raw.status, loop=raw.getheader('X-Roster-Loop'))
                got[name]['headers'].set()
                got[name]['data'] = raw.read()
        threads = {name: threading.Thread(target=send, args=(name,), daemon=True) for name in order}
        for name in order:
            threads[name].start()
            if mode == 'block' and name == 'looping':
                # Refused at once, while the healthy reply is still being generated.
                threads[name].join(6)
                assert not threads[name].is_alive() and threads['healthy'].is_alive()
            else:
                assert server.gates['gate ' + name][0].wait(6) and got[name]['headers'].wait(6), name
        in_flight = [name for name in order if threads[name].is_alive()]
        assert in_flight == (['healthy'] if mode == 'block' else order), in_flight
        for name in sorted(in_flight, key=lambda name: name != first_done):
            waiting = [other for other in in_flight if other != name and threads[other].is_alive()]
            server.gates['gate ' + name][1].set()
            threads[name].join(6)
            assert not threads[name].is_alive() and all(threads[other].is_alive() for other in waiting), (name, waiting)
        sent = {body['messages'][0]['content']: body['messages'] for _, body in server.calls[before:]}
        healthy, looping = got['healthy'], got['looping']
        assert healthy['status'] == 200 and healthy['loop'] is None and healthy['data'].endswith(b'data: [DONE]\n\n'), healthy
        assert sent['gate healthy'] == bodies['healthy']['messages']
        if mode == 'block':
            assert looping['status'] == 400 and json.loads(looping['data'])['error']['code'] == 'repeated_tool_loop', looping
            assert list(sent) == ['gate healthy'], list(sent)
        else:
            assert looping['status'] == 200 and looping['loop'].startswith('nudge; kind=') and looping['data'].endswith(b'data: [DONE]\n\n'), looping
            note = sent['gate looping'][-1]
            assert sent['gate looping'][:-1] == bodies['looping']['messages'] and note['role'] == 'user', note
            assert note['content'].startswith('<system-reminder>') and 'Do not repeat them' in note['content'], note
        server.gates = {}
    for mode, first_done in [('nudge', 'healthy'), ('nudge', 'looping'), ('block', 'healthy')]:
        together(mode, first_done)


def check_http(port, first, second, loading):
    assert fetch(port, '/health') == {'status': 'ok', 'models': 2}
    listing = fetch(port, '/v1/models')
    assert listing['object'] == 'list'
    rows = sorted(listing['data'], key=lambda row: row['id'])
    rich, plain = (dict(vision=value, thinking=value, tools=value) for value in (True, False))
    assert rows == [dict(first.model, id='fixture-a', roster_name='Writer', roster_status='ready', roster_capabilities=rich),
                    dict(second.model, id='fixture-b', roster_name='fixture-a', roster_status='ready', roster_capabilities=plain),
                    {'id': 'roster/code', 'object': 'model', 'owned_by': 'roster', 'roster_role': 'code',
                     'roster_target': 'fixture-a', 'roster_name': 'Writer', 'roster_status': 'ready',
                     'meta': first.model['meta'], 'roster_capabilities': rich}], rows

    # A public ID wins even when it is the other worker's display alias.
    body = chat('fixture-a', 'réponds', temperature=0.25, max_tokens=32)
    reply = fetch(port, CHAT, body)
    assert reply['choices'][0]['message'] == {'role': 'assistant', 'content': 'Réponse.'}, reply
    assert first.calls == [(CHAT, dict(body, model=first.model['id'], reasoning_budget_tokens=3))], first.calls
    assert not second.calls, second.calls

    body = {'model': 'fixture-b', 'prompt': 'Complete this', 'stop': ['END', '\n'], 'max_tokens': 24}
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

    # Anthropic /v1/messages, OpenAI /v1/responses, /v1/embeddings, role alias, and tool-call JSON repair.
    msg_body = {'model': 'roster/code', 'max_tokens': 64, 'messages': [{'role': 'user', 'content': 'hi'}]}
    msg_reply = fetch(port, MESSAGES, msg_body, extra_headers={'anthropic-version': '2023-06-01'})
    assert msg_reply['content'][0]['text'] == 'Anthropic reply.', msg_reply
    assert first.calls[-1] == (MESSAGES, dict(msg_body, model=first.model['id'])), first.calls[-1]
    assert first.last_headers.get('anthropic-version') == '2023-06-01', first.last_headers
    assert fetch(port, COUNT_TOKENS, {'model': 'roster/code', 'messages': []})['input_tokens'] == 42
    assert fetch(port, RESPONSES, {'model': 'fixture-b', 'input': 'hi'})['output_text'] == 'Codex reply.'
    assert fetch(port, RESPONSES_INPUT, {'model': 'fixture-b', 'input': 'hi'})['input_tokens'] == 17
    assert fetch(port, EMBEDDINGS, {'model': 'fixture-b', 'input': 'hello'})['data'][0]['embedding'] == [0.1, 0.2]
    repaired = fetch(port, CHAT, chat('fixture-a', 'broken tool', tools=[{'type': 'function', 'function': {'name': 'read_file'}}]))
    args = repaired['choices'][0]['message']['tool_calls'][0]['function']['arguments']
    assert json.loads(args) == {'path': 'a.txt'}, args
    # This worker does not implement a llama.cpp reasoning budget. Neither
    # the request budget nor the model's observed speed should be guessed.
    plain = chat('fixture-b', 'broken tool', max_tokens=24)
    fetch(port, CHAT, plain)
    assert second.calls[-1] == (CHAT, dict(plain, model=second.model['id']))
    measured = next(r for r in fetch(port, '/v1/models')['data'] if r['id'] == 'fixture-b')
    assert measured['roster_decode_tps'] == 123.5, measured
    check_tool_loops(port, first, 'roster/code')


def check_lazy_start(port, proc, home, second):
    def command(value):
        proc.stdin.write((value + '\n').encode())
        proc.stdin.flush()

    log = Path(home) / 'start-events'

    def events():
        return log.read_text().splitlines() if log.exists() else []

    def until(predicate):
        deadline = monotonic() + 2
        while not predicate():
            assert monotonic() < deadline, 'Timed out waiting for fixture state'
            sleep(.01)

    command('install')
    until(lambda: any(r['id'] == 'fixture-b' for r in fetch(port, '/v1/models')['data']))
    rows = fetch(port, '/v1/models')['data']
    assert sorted(r['id'] for r in rows) == ['abandoned', 'denied', 'fixture-a', 'fixture-b', 'no-worker', 'roster/code', 'roster/fast']
    catalog = {r['id']: r for r in rows}
    assert catalog['fixture-a']['meta']['n_ctx'] == 16384  # Verified slot wins over a smaller plan.
    assert catalog['fixture-b']['roster_name'] == 'Cold Writer' and catalog['fixture-b']['meta']['n_ctx'] == 4096
    assert catalog['fixture-b']['roster_status'] == 'stopped'
    assert catalog['fixture-b']['roster_start_plan'] == catalog['roster/fast']['roster_start_plan'] == 'start'
    assert catalog['denied']['roster_start_plan'] == 'blocked'
    assert 'roster_start_plan' not in catalog['fixture-a']
    for name in ('fixture-b', 'roster/fast'):
        assert catalog[name]['roster_backend'] == 'splash' and catalog[name]['roster_parallel_slots'] == 1
        assert catalog[name]['roster_capabilities'] == dict(vision=True, thinking=True, tools=True)
    assert fetch(port, '/health')['models'] == 1
    for model in ('unknown', 'Writer'):  # "Writer" names both a cold and a ready installation.
        assert fetch(port, CHAT, chat(model, 'q'), 404)['error']['message']
    assert fetch(port, CHAT, chat('fixture-a', 'already ready'))['model'] == 'wire-a'
    assert not events(), 'Browsing, ambiguous/unknown IDs and ready inference must not start models'

    assert 'Insufficient memory' in fetch(port, CHAT, chat('denied', 'q'), 503)['error']['message']
    assert events() == ['start denied']
    before = len(second.calls)
    model, second.model = second.model, None
    # Send the second request while the first is still waiting for admission.
    # A separate health request must also be served while both are outstanding.
    with ThreadPoolExecutor(max_workers=2) as pool, closing(HTTPConnection(HOST, port, timeout=6)) as other:
        # The assigned cold model advertises vision at launch, but its eventual /props
        # denies it. Only requests that can actually be served should reach the worker.
        image = chat('gpt-5-mini', [{'type': 'image_url', 'image_url': {'url': 'data:image/png;base64,AAAA'}}])
        automatic = pool.submit(fetch, port, CHAT, image, 503)
        until(lambda: 'start fixture-b' in events())
        # A positive max_tokens must not inject a llama.cpp thinking budget into Splash.
        first_body = chat('fixture-b', 'cold chat', max_tokens=128)
        other_body = {'model': 'Cold Writer', 'prompt': 'cold completion'}
        a = pool.submit(fetch, port, CHAT, first_body)
        other.request('POST', COMPLETION, json.dumps(other_body), {'Content-Type': 'application/json'})
        assert fetch(port, '/health')['models'] == 1
        command('release-b')
        assert second.loading_probe.wait(timeout=2)
        assert len(second.calls) == before, 'Never forward using a planned context or guessed wire ID'
        model['meta']['total_slots'] = 2  # what a Splash worker started with two lanes reports
        second.model = model
        assert automatic.result()['error']['code'] == 'no_compatible_local_model'
        assert a.result()['choices'][0]['message']['content'] == 'Réponse.'
        with other.getresponse() as response:
            assert response.status == 200 and json.load(response)['choices'][0]['text'] == 'Worker completion.'
    forwarded = second.calls[before:]
    assert len(forwarded) == 2 and dict(forwarded) == {CHAT: dict(first_body, model='wire-b'),
                                                       COMPLETION: dict(other_body, model='wire-b')}
    assert fetch(port, CHAT, chat('fixture-b', 'now ready'))['model'] == 'wire-b'
    assert events().count('start fixture-b') == 1
    running = {r['id']: r for r in fetch(port, '/v1/models')['data']}
    assert running['fixture-b']['meta']['n_ctx'] == 8192
    # A running Splash model reports its own lane count, and so does a role that points at it.
    assert running['fixture-b']['roster_parallel_slots'] == running['roster/fast']['roster_parallel_slots'] == 2
    for name in ('fixture-b', 'roster/fast'):
        assert running[name]['roster_capabilities'] == dict(vision=False, thinking=False, tools=False)

    abandoned = HTTPConnection(HOST, port, timeout=3)
    try:
        abandoned.request('POST', CHAT, json.dumps(chat('abandoned', 'q')), {'Content-Type': 'application/json'})
        until(lambda: 'start abandoned' in events())
    finally:
        abandoned.close()
    until(lambda: 'cancelled abandoned' in events())
    assert 'Timed out' in fetch(port, CHAT, chat('no-worker', 'q'), 503)['error']['message']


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


def check_adaptive(port, proc, first, second, third, cloud):
    def configure(command, ready):
        proc.stdin.write((command + '\n').encode())
        proc.stdin.flush()
        deadline = monotonic() + 3
        while True:
            rows = fetch(port, '/v1/models')['data']
            if {r['id'] for r in rows if r['roster_status'] == 'ready' and 'roster_role' not in r} == ready:
                return
            assert monotonic() < deadline, (command, rows)
            sleep(.01)

    configure('mode-local-first\nadaptive', {'fixture-a', 'fixture-b', 'fixture-c'})
    auth = {'x-api-key': 'fixture-cloud-key'}
    before = len(cloud.calls)
    # Three ready workers: B decodes fastest, C prefills fastest with the widest slot
    # but failed the tool benchmark, A supports thinking and validated tool calls.
    assert fetch(port, CHAT, chat('gpt-5-mini', 'brief'))['model'] == 'wire-b'
    thinking = chat('gpt-5-mini', 'reason', chat_template_kwargs={'enable_thinking': True})
    assert fetch(port, CHAT, thinking)['model'] == 'wire-a'
    assert first.calls[-1] == (CHAT, dict(thinking, model='wire-a'))
    assert fetch(port, CHAT, chat('gpt-5-mini', 'long' * 3000))['model'] == 'wire-c'
    assert fetch(port, RESPONSES, {'model': 'gpt-5-mini', 'input': 'answer',
                                   'max_output_tokens': 10000})['model'] == 'wire-c'
    assert third.calls[-1][1]['max_output_tokens'] == 10000
    assert fetch(port, CHAT, chat('gpt-5-codex', 'edit'))['model'] == 'wire-a'
    assert fetch(port, MESSAGES, chat('claude-opus-4-6', 'reason'), extra_headers=auth)['model'] == 'wire-a'
    tools = [{'type': 'function', 'function': {'name': 'read_file'}}]
    assert fetch(port, CHAT, chat('gpt-5-mini', 'tool', tools=tools))['model'] == 'wire-a'
    assert fetch(port, CHAT, chat('gpt-5-mini', 'plain', tools=tools, tool_choice='none'))['model'] == 'wire-b'
    assert fetch(port, RESPONSES, {'model': 'gpt-5-mini', 'input': [
        {'type': 'function_call_output', 'call_id': 'abc', 'output': 'done'}]})['model'] == 'wire-a'
    image = [{'type': 'image', 'source': {'type': 'base64', 'media_type': 'image/png', 'data': 'A' * 100000}}]
    assert fetch(port, MESSAGES, chat('claude-haiku-4-5', image), extra_headers=auth)['model'] == 'wire-a'
    # Neither a configured budget nor a fast-tier default rewrites caller-specified controls.
    explicit = chat('gpt-5-mini', 'keep my controls', max_tokens=32, reasoning_budget_tokens=27,
                    temperature=0.31, chat_template_kwargs={'enable_thinking': True}, tools=tools)
    fetch(port, CHAT, explicit)
    assert first.calls[-1] == (CHAT, dict(explicit, model='wire-a'))
    # An explicit ID is never replaced with the faster or better-scoring installation.
    assert fetch(port, CHAT, chat('fixture-c', 'edit', tools=tools))['model'] == 'wire-c'

    configure('text-only', {'fixture-b'})
    previous_calls = len(second.calls)
    for body in (chat('claude-haiku-4-5', image), chat('claude-sonnet-4-6', 'use tools', tools=tools),
                 chat('claude-opus-4-6', [{'type': 'input_audio', 'input_audio': {'data': 'AAAA'}}])):
        error = fetch(port, MESSAGES, body, status=503, extra_headers=auth)
        assert error['error']['code'] == 'no_compatible_local_model', error
    assert len(second.calls) == previous_calls and len(cloud.calls) == before
    configure('mode-local\nreset-adaptive', {'fixture-a', 'fixture-b'})


def check_autopilot(port, proc, first, second, cloud):
    def command(value):
        proc.stdin.write((value + '\n').encode())
        proc.stdin.flush()
        sleep(.05)

    command('assign-fast')
    # 1. Local Only (default air-gap): known tiers map locally, auth headers never leak to local workers.
    command('mode-local')
    cloud_before = len(cloud.calls)
    first_before = len(first.calls)
    second_before = len(second.calls)
    with request(port, MESSAGES, {'model': 'claude-haiku-4-5', 'max_tokens': 32, 'messages': [{'role': 'user', 'content': 'hi'}]},
                 extra_headers={'x-api-key': 'sk-ant-real-secret', 'x-roster-mode': 'shield'}) as raw:
        assert raw.status == 200, raw.status
        assert 'local-only' in (raw.getheader('X-Roster-Route') or ''), raw.getheader('X-Roster-Route')
        assert json.loads(raw.read())['content'][0]['text'] == 'Anthropic reply.'
    assert len(second.calls) == second_before + 1, 'haiku should route to roster/fast (second)'
    assert 'x-api-key' not in {k.lower() for k in second.last_headers}, 'client auth must never leak to local worker'
    assert len(cloud.calls) == cloud_before, 'local-only air-gap must never touch cloud'

    # 2. Shield mode: fast/haiku runs locally (subagent offload), primary sonnet goes to cloud with real auth.
    command('mode-shield')
    second_before = len(second.calls)
    with request(port, MESSAGES, {'model': 'claude-haiku-4-5', 'max_tokens': 32, 'messages': [{'role': 'user', 'content': 'explore'}]},
                 extra_headers={'x-api-key': 'sk-ant-real-secret'}) as raw:
        assert raw.status == 200
        assert 'local-shield' in (raw.getheader('X-Roster-Route') or ''), raw.getheader('X-Roster-Route')
        raw.read()
    assert len(second.calls) == second_before + 1
    assert 'x-api-key' not in {k.lower() for k in second.last_headers}

    with request(port, MESSAGES, {'model': 'claude-sonnet-4-6', 'max_tokens': 64, 'messages': [{'role': 'user', 'content': 'primary'}]},
                 extra_headers={'x-api-key': 'sk-ant-real-secret'}) as raw:
        assert raw.status == 200
        assert 'cloud-primary' in (raw.getheader('X-Roster-Route') or ''), raw.getheader('X-Roster-Route')
        assert json.loads(raw.read())['content'][0]['text'] == 'Anthropic reply.'
    assert len(cloud.calls) == cloud_before + 1
    assert cloud.last_headers.get('x-api-key') == 'sk-ant-real-secret'

    # 3. Local-First mode: normal turn stays local; @frontier escalates to cloud with prefix stripped.
    command('mode-local-first')
    first_before = len(first.calls)
    with request(port, MESSAGES, {'model': 'claude-sonnet-4-6', 'max_tokens': 64, 'messages': [{'role': 'user', 'content': 'normal'}]},
                 extra_headers={'x-api-key': 'sk-ant-real-secret'}) as raw:
        assert raw.status == 200
        assert 'local-primary' in (raw.getheader('X-Roster-Route') or ''), raw.getheader('X-Roster-Route')
        raw.read()
    assert len(first.calls) == first_before + 1

    cloud_before = len(cloud.calls)
    with request(port, MESSAGES, {'model': 'roster/code', 'max_tokens': 64, 'enable_thinking': False,
                                  'messages': [{'role': 'user', 'content': '@frontier Solve deadlock'}]},
                 extra_headers={'x-api-key': 'sk-ant-real-secret'}) as raw:
        assert raw.status == 200
        assert 'cloud-escalated' in (raw.getheader('X-Roster-Route') or ''), raw.getheader('X-Roster-Route')
        raw.read()
    assert len(cloud.calls) == cloud_before + 1
    cloud_body = cloud.calls[-1][1]
    assert cloud_body['messages'][0]['content'] == 'Solve deadlock', cloud_body
    assert 'enable_thinking' not in cloud_body, cloud_body

    # 4. Local-First loop rescue: 12-round repeated tool loop escalates to cloud instead of 400.
    loop_msgs = []
    for i in range(12):
        cid = f'loop_{i}'
        loop_msgs += [
            {'role': 'assistant', 'content': [{'type': 'tool_use', 'id': cid, 'name': 'eval', 'input': {'code': 'inspect'}}]},
            {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': cid, 'content': 'same'}]},
        ]
    cloud_before = len(cloud.calls)
    with request(port, MESSAGES, {'model': 'roster/code', 'max_tokens': 64, 'messages': loop_msgs},
                 extra_headers={'x-api-key': 'sk-ant-real-secret'}) as raw:
        assert raw.status == 200, raw.status
        assert 'cloud-escalated' in (raw.getheader('X-Roster-Route') or ''), raw.getheader('X-Roster-Route')
        raw.read()
    assert len(cloud.calls) == cloud_before + 1

    # 5. Local roster/deep escalation: @frontier routes to local deep model without touching cloud.
    command('assign-deep')
    second_before = len(second.calls)
    cloud_before = len(cloud.calls)
    with request(port, MESSAGES, {'model': 'roster/code', 'max_tokens': 64,
                                  'messages': [{'role': 'user', 'content': '@frontier Deep local check'}]},
                 extra_headers={'x-api-key': 'sk-ant-real-secret'}) as raw:
        assert raw.status == 200, raw.status
        assert 'local-escalated' in (raw.getheader('X-Roster-Route') or ''), raw.getheader('X-Roster-Route')
        raw.read()
    assert len(second.calls) == second_before + 1, 'roster/deep should handle local escalation'
    assert len(cloud.calls) == cloud_before, 'local deep escalation must not touch cloud'

    # A classified deep request respects the pin, not the better reasoning score or cloud auth.
    auth = {'x-api-key': 'fixture-cloud-key'}
    assert fetch(port, MESSAGES, chat('claude-opus-4-6', 'pinned'), extra_headers=auth)['model'] == 'wire-b'
    # The smaller fast pin cannot fit this input. A fits, so no context escalation is needed.
    assert fetch(port, MESSAGES, chat('claude-haiku-4-5', 'text' * 9000), extra_headers=auth)['model'] == 'wire-a'
    # An incompatible Deep assignment is not permission to move a tool payload to the cloud.
    tool_turn = chat('roster/code', '@frontier use tools', tools=[{'name': 'read_file'}])
    assert fetch(port, MESSAGES, tool_turn, 503, extra_headers=auth)['error']['code'] == 'no_compatible_local_model'
    assert len(cloud.calls) == cloud_before

    # Check GET /v1/roster/autopilot telemetry endpoint
    ap = fetch(port, '/v1/roster/autopilot')
    assert ap['mode'] == 'local-first' and ap['uses_cloud'] is True, ap
    assert ap['ledger']['subagents_offloaded'] >= 1 and ap['ledger']['cloud_requests'] >= 3 and ap['ledger']['loops_rescued'] >= 1, ap

    # Restore local-only before remaining lifecycle tests
    command('mode-local')


def exercise(executable, opencode, omp):
    with tempfile.TemporaryDirectory() as home, worker('wire-a', 16384) as first, \
            worker('wire-b', 8192) as second, worker() as loading, worker('cloud-a', 200000) as cloud, \
            worker('wire-c', 32768) as third:
        # sync(enabled:port:) requires a concrete unprivileged port. Let the OS
        # choose one; the Swift host announces readiness only after its own bind.
        with socket.socket() as reservation:
            reservation.bind((HOST, 0))
            port = reservation.getsockname()[1]
        config = Path(home).resolve() / 'ready.json'
        args = [executable, str(port), *(str(w.server_port) for w in (first, second, loading)),
                str(config), str(cloud.server_port), str(third.server_port)]
        env = dict(os.environ, HOME=home, CFFIXED_USER_HOME=home)
        with subprocess.Popen(args, stdin=subprocess.PIPE, env=env) as proc:
            try:
                deadline = monotonic() + 12
                while not config.exists():
                    assert proc.poll() is None, f'Fixture host exited: {proc.returncode}'
                    assert monotonic() < deadline, 'Timed out starting router'
                    sleep(.02)
                check_http(port, first, second, loading)
                check_adaptive(port, proc, first, second, third, cloud)
                check_autopilot(port, proc, first, second, cloud)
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
                assert [r['id'] for r in fetch(port, '/v1/models')['data']] == ['fixture-a', 'roster/code']
                assert fetch(port, CHAT, chat('fixture-b', 'q'), 404)['error']['message']
                # The previously ambiguous display name now resolves to the surviving worker.
                assert fetch(port, CHAT, chat('Twin', 'q'))['choices'][0]['message']['content'] == 'Réponse.'
                assert first.calls[-1] == (CHAT, chat(first.model['id'], 'q'))
                check_lazy_start(port, proc, home, second)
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
