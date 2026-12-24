"""Run with the compiled test_chat_stream.swift executable. No external model or network."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Stream(BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def do_GET(self):
        if self.path == '/props':
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps({'modalities': {'vision': not (self.server.home / 'text-only').exists()}}).encode())
            return
        if self.path != '/v1/models': return self.send_error(404)
        self.send_response(200); self.end_headers()
        self.wfile.write(b'{"data":[{"id":"fixture","capabilities":["chat","tools"]}]}')

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        assert self.path == '/v1/chat/completions' and payload['stream'] is True
        messages = payload['messages']
        if messages[-1].get('content') == 'tool':
            assert all(m.get('content') != 'cancel' for m in messages), 'canceled turn entered chat history'
        question = next(m['content'] for m in reversed(messages) if m['role'] == 'user')
        if isinstance(question, list):
            question = question[0]['text']
        elif question.startswith('Image text (OCR):') and question.endswith('Describe the attached files.'):
            question = 'attachments-ocr'
        self.server.requests.append((question, payload))
        self.send_response(200); self.send_header('Content-Type', 'text/event-stream'); self.end_headers()

        def event(delta, reason=None, timings=None):
            body = {'choices': [{'index': 0, 'delta': delta, 'finish_reason': reason}]}
            if timings is not None: body['timings'] = timings
            self.wfile.write(('data: ' + json.dumps(body) + '\r\n\r\n').encode()); self.wfile.flush()

        def finish(reason='stop'):
            event({}, reason); self.wfile.write(b'data: [DONE]\n\n'); self.wfile.flush()

        def release(label=None):
            from time import monotonic, sleep
            limit = monotonic() + 4
            while not (self.server.home / (label or question)).exists():
                if monotonic() > limit: raise TimeoutError('UI never observed the provisional answer')
                sleep(.005)

        if question.startswith('adaptive:'):
            event({'reasoning': 'private reasoning', 'reasoning_content': 'private reasoning'})
            event({'content': '<thi'})
            event({'content': 'nk>private reasoning</th'})
            event({'content': 'ink>Visible answer.'})
            finish()
            return
        if question == 'template-without-tools':
            event({'content': 'No tools offered.'}); finish(); return
        if question.startswith('access-'):
            # Send real, valid calls even when not advertised. Loopback is denied
            # locally by FetchGate if the disabled fetch ever reaches it.
            read = ('read_file', {'path': 'shared.txt'})
            create = ('create_text_file', {'path': 'access.md', 'content': 'For review'})
            calls = {
                'access-fetch-off': [('fetch_url', {'url': 'https://127.0.0.1/'}), read],
                'access-review': [create],
                'access-peer': [read],
                'access-read-off': [('list_directory', {'path': '.'}), read, create],
                'access-restored': [read],
            }.get(question)
            if calls and messages[-1]['role'] == 'user':
                event({'tool_calls': [{'index': i, 'id': name, 'type': 'function',
                                       'function': {'name': name, 'arguments': json.dumps(args)}}
                                      for i, (name, args) in enumerate(calls)]})
                finish('tool_calls')
            else:
                event({'content': 'Answered ' + question}); finish()
            return

        if question.startswith('Attached document: Selected text'):
            event({'content': 'Quick result.'}); finish()
            return
        if question.startswith('automation-'):
            if question == 'automation-tool':
                event({'tool_calls': [{'index': 0, 'id': 'unsafe', 'type': 'function', 'function': {'name': 'fetch_url', 'arguments': '{}'}}]})
                finish('tool_calls')
            elif question == 'automation-incomplete':
                event({'content': 'partial'})
            else:
                event({'reasoning_content': 'hidden'})
                event({'content': '<thi'})
                event({'content': 'nk>hidden</think>'})
                if question != 'automation-empty':
                    event({'content': 'Visible '}); event({'content': 'answer.'})
                finish()
            return

        if question.startswith('Window data:'):
            event({'reasoning_content': 'hidden'}, timings={'predicted_n': 17, 'predicted_per_second': 32.0})
            if question.endswith('computer-guide'):
                release('computer-timing')
            if question.endswith('computer-cancel-image'):
                release('computer-cancel-image')
                return  # The client revoked access and canceled the stream.
            if isinstance(messages[-1]['content'], list) and not question.endswith('computer-guide'):
                event({'content': 'The search box is visible.'})
            else:
                plan = '{"guidance":"Find the search field.","action":"fill","target":1,"text":"Café"}'
                event({'content': '```json\n' + plan + '\n```' if question.endswith('computer-text-worker') else plan})
            finish()
            return

        if 'chat-parallel-' in question:
            tag = next((f'chat-parallel-{case}' for case in ('success', 'failure')
                        if f'chat-parallel-{case}' in question), None)
            name = parallel_assignment(payload)
            if not tag or not name:
                event({'content': 'Unexpected parallel request.'}); finish()
                return
            if name == 'squared':
                release(tag + '-first-waiting')
                event({'content': 'def squared(n: int) -> int:\n    return n * n'}); finish()
                (self.server.home / (tag + '-second-done')).touch()
            else:
                (self.server.home / (tag + '-first-waiting')).touch()
                release(tag + '-release-first')
                event({'content': 'def doubled(n: int) -> int:\n    return n * 2'})
                if tag.endswith('success'): finish()
                # Otherwise close mid-completion: even the finished sibling is private.
            return

        if question == 'history-stream':
            event({'content': 'First '}); release()
            event({'content': 'second.'}); finish()
            return
        if question.startswith('history-'):
            event({'content': f'**{question}**'}); finish()
            return
        if question.startswith('attachments-'):
            event({'content': 'Media fixture reply.'}); finish()
            return
        if question in ('stream', 'cancel', 'general-stream', 'general-cancel'):
            if question == 'general-stream':
                assert payload['timings_per_token']
                event({'reasoning_content': 'private reasoning'}, timings={'predicted_n': 37, 'predicted_per_second': 58.25})
                release('observed-timings')
            else:
                event({'reasoning_content': 'private reasoning'})
            event({'content': 'First '}); release()
            try: event({'content': 'second.'}); finish()
            except (BrokenPipeError, ConnectionResetError): pass  # Cancel legitimately closes the socket.
        elif question == 'tool' and messages[-1]['role'] == 'user':
            event({'tool_calls': [{'index': 0, 'id': 'call1', 'type': 'function', 'function': {'name': 'read_file', 'arguments': '{"pa'}}]})
            event({'tool_calls': [{'index': 0, 'function': {'arguments': 'th":"Example.swift"}'}}]}); finish('tool_calls')
        elif question == 'tool':
            assert messages[-1]['role'] == 'tool' and messages[-1]['tool_call_id'] == 'call1' and messages[-1]['content'] == 'let greeting = "Café"'
            event({'content': 'Read the Swift source.'}); finish()
        elif question.startswith('write-'):
            if messages[-1]['role'] == 'user':
                calls = []
                for index, ext in enumerate(('.txt', '.md')):
                    args = json.dumps({'path': question + ext, 'content': ('Exact café text.\nSecond line.\n', '# Notes\n')[index]})
                    calls.append({'index': index, 'id': f'draft{index}', 'type': 'function',
                                  'function': {'name': 'create_text_file', 'arguments': args}})
                event({'tool_calls': calls}); finish('tool_calls')
            elif question == 'write-approve' and messages[-1].get('tool_call_id') == 'draft1':
                assert messages[-2]['content'].startswith('Created') and messages[-1]['content'].startswith('Created')
                calls = []
                for index, name in enumerate((question + '.txt', 'later.md')):
                    args = json.dumps({'path': name, 'content': 'Changed proposal'})
                    calls.append({'index': index, 'id': f'later{index}', 'type': 'function',
                                  'function': {'name': 'create_text_file', 'arguments': args}})
                event({'tool_calls': calls}); finish('tool_calls')
            else:
                if question == 'write-approve':
                    assert messages[-2]['tool_call_id'] == 'later0' and messages[-2]['content'].startswith('Failed')
                    assert messages[-1]['tool_call_id'] == 'later1' and messages[-1]['content'].startswith('Created')
                event({'content': 'Reviewed.'}); finish()
        elif question == 'general-tool':
            # Request an existing source file so absence cannot mask unauthorized access.
            if messages[-1]['role'] == 'user':
                calls = [{'index': i, 'id': f'call{i}', 'type': 'function',
                          'function': {'name': name, 'arguments': json.dumps({'path': path})}}
                         for i, (name, path) in enumerate([('list_directory', '.'), ('read_file', 'Example.swift')])]
                try: event({'tool_calls': calls}); finish('tool_calls')
                except (BrokenPipeError, ConnectionResetError): pass  # Early protocol rejection is also valid.
            else:
                event({'content': 'Unexpected tool result.'}); finish()
        elif question == 'research widgets':
            # Candidate URLs are untrusted model output: only well-formed public
            # https strings may reach the gate, and these two are denied locally.
            event({'content': 'Widget docs: https://127.0.0.1/a, https://user:pw@127.0.0.1/b https://127.0.0.1/a#frag and https://169.254.169.254/latest'})
            finish()
        elif question.startswith('Question:\nresearch widgets'):
            event({'content': 'No source was reachable. [1]'}); finish()
        elif question == 'general-followup':
            event({'content': 'Still here.'}); finish()
        elif question == 'truncated':
            event({'tool_calls': [{'index': 0, 'id': 'unfinished', 'type': 'function', 'function': {'name': 'read_file', 'arguments': '{"path":"Example.swift"}'}}]})
            # No finish_reason and no [DONE]. A syntactically complete argument is not authorization to run.
        else: raise AssertionError(question)


def parallel_assignment(payload):
    prompt = payload['messages'][0]['content']
    return next((name for name in ('doubled', 'squared') if f'Implement only {name}' in prompt), None)


def is_research(payload):
    first = payload['messages'][0]
    return first.get('role') == 'system' and first['content'].startswith(
        ('Plan source lookups', 'Answer the question using only'))


def check_requests(requests):
    for _, payload in requests:
        assert not {'temperature', 'top_p', 'top_k', 'min_p', 'repeat_penalty', 'reasoning_effort'} & payload.keys()
        assert payload['max_tokens'] > 0 and payload['stream'] and payload['timings_per_token']
        assert 'private reasoning' not in json.dumps(payload['messages'])

    def thinking(payload, enabled):
        assert payload['enable_thinking'] is enabled and payload['chat_template_kwargs']['enable_thinking'] is enabled
        if enabled:
            assert 0 < payload['reasoning_budget_tokens'] <= payload['max_tokens'] // 2
        else:
            assert payload['reasoning_budget_tokens'] == 0

    adaptive = {q.split()[0].split(':')[1]: p for q, p in requests if q.startswith('adaptive:')}
    for case in ('unknown', 'unsupported'):
        assert not {'enable_thinking', 'chat_template_kwargs', 'reasoning_budget_tokens'} & adaptive[case].keys()
    assert adaptive['unknown']['max_tokens'] <= 2048
    ordinary = adaptive['ordinary']['max_tokens']
    thinking(adaptive['ordinary'], False)
    for case in ('development', 'reason', 'small'):
        thinking(adaptive[case], True)
    coding = adaptive['development']
    assert ordinary < coding['max_tokens'] <= 32768 // 2
    assert adaptive['reason']['reasoning_budget_tokens'] > coding['reasoning_budget_tokens']
    # Per-slot context must not be divided by the slot count a second time.
    assert 1024 // 4 < adaptive['small']['max_tokens'] <= 1024 // 2
    switch = adaptive['switch']
    assert switch['chat_template_kwargs']['enable_thinking'] and switch['enable_thinking']
    assert 'reasoning_budget_tokens' not in switch and switch['max_tokens'] <= 4096 // 2
    thinking(adaptive['disabled'], False)
    manual = adaptive['manual']
    assert manual['enable_thinking'] and manual['reasoning_budget_tokens'] == 3072 < manual['max_tokens']
    assert adaptive['unlimited']['enable_thinking'] and adaptive['unlimited']['reasoning_budget_tokens'] == -1
    requests = [(q, p) for q, p in requests if not q.startswith('adaptive:')]

    plain = [p for q, p in requests if q == 'template-without-tools']
    assert len(plain) == 1 and 'tools' not in plain[0] and 'No external tools' in plain[0]['messages'][0]['content']
    requests = [(q, p) for q, p in requests if q != 'template-without-tools']
    # Assert on the main thread: an HTTP handler assertion must not masquerade as
    # the expected client-side protocol error.
    folder = {'read_file', 'list_directory'}
    expected = {
        'access-general': set(),
        'access-fetch-off': folder,
        'access-review': folder | {'create_text_file'},
        'access-neither': set(),
        'access-peer': folder | {'fetch_url'},
        'access-read-off': {'fetch_url'},
        'access-restored': folder | {'fetch_url'},
    }
    access = [(q, p) for q, p in requests if q.startswith('access-')]
    assert {q for q, _ in access} == expected.keys()  # No planner call for disabled /research.
    results = {}
    for q, payload in access:
        assert {t['function']['name'] for t in payload.get('tools', [])} == expected[q], (q, payload)
        if not expected[q]:
            assert 'tools' not in payload and 'tool_choice' not in payload
        messages = payload['messages']
        if messages[-1]['role'] == 'tool':
            results[q] = {m['tool_call_id']: m['content'] for m in messages if m['role'] == 'tool'}
    for q in ('access-fetch-off', 'access-peer', 'access-restored'):
        assert results[q]['read_file'] == 'for both models', (q, results[q])
    blocked = results['access-fetch-off']['fetch_url']
    assert blocked.startswith('Error:') and '127.0.0.1' not in blocked, blocked
    denied = results['access-read-off']
    assert all(denied[name].startswith('Error:') for name in folder), denied
    assert denied['create_text_file'].startswith('Rejected'), denied
    requests = [(q, p) for q, p in requests if not q.startswith('access-')]

    quick = [(q, p) for q, p in requests if q.startswith(('Attached document: Selected text', 'automation-'))]
    assert len(quick) == 6 and quick[0][0].startswith('Attached document: Selected text\n\n/research https://example.com\n  Café \n\nExplain')
    assert [q for q, _ in quick[1:]] == ['automation-ask', 'automation-summary', 'automation-tool', 'automation-empty', 'automation-incomplete']
    for question, payload in quick:
        thinking(payload, False)
        assert payload['max_tokens'] < ordinary
        assert 'tools' not in payload and 'tool_choice' not in payload and payload['model'] == 'fixture'
        assert [m['role'] for m in payload['messages']] == ['system', 'user']
        assert 'unsent private' not in json.dumps(payload)
        if question.startswith('automation-'):
            assert ('summarize' in payload['messages'][0]['content'].lower()) == (question == 'automation-summary')
    requests = [(q, p) for q, p in requests if not q.startswith(('Attached document: Selected text', 'automation-'))]
    computer = [(q, p) for q, p in requests if q.startswith('Window data:')]
    assert [q.split('User request: ')[-1] for q, _ in computer] == [
        'computer-guide', 'computer-image', 'computer-image', 'computer-cancel-image',
        'computer-decline', 'computer-fill', 'computer-revoke', 'computer-close', 'computer-text-worker']
    for q, p in computer:
        thinking(p, False)
        assert p['max_tokens'] < ordinary
        assert 'tools' not in p and 'tool_choice' not in p and p['model'] == 'fixture'
        assert [m['role'] for m in p['messages']] == ['system', 'user']
        assert 'unsent private' not in json.dumps(p)
        content = p['messages'][-1]['content']
        context = json.loads(q.split('\nUser request: ')[0].removeprefix('Window data: '))
        if isinstance(content, list):
            assert len(content) == 2 and content[1]['image_url']['url'].startswith('data:image/jpeg;base64,/9j/')
            assert 'response_format' not in p
            if q.endswith('computer-guide'):
                assert context['controls'][0]['action'] == 'none'
            else:
                assert 'controls' not in context
        else:
            assert 'data:image' not in content and 'Search albums' in q
            assert context['controls'][0]['action'] == 'fill'
            if q.endswith('computer-image'):
                assert context['observations'] == 'The search box is visible.'
            else:
                assert 'observations' not in context
            if q.endswith('computer-text-worker'):
                assert 'response_format' not in p and '16K' in q
            else:
                fmt = p['response_format']
                assert fmt['type'] == 'json_schema' and fmt['json_schema']['strict']
                cases = fmt['json_schema']['schema']['anyOf']
                assert all(not c['additionalProperties'] and set(c['required']) == set(c['properties']) for c in cases)
                assert {tuple(sorted(c['properties'])) for c in cases} == {
                    ('guidance',), ('action', 'guidance', 'target'), ('action', 'guidance', 'target', 'text')}
                targets = {c['properties']['action']['const']: c['properties']['target']['enum']
                           for c in cases if 'target' in c['properties']}
                assert targets == {'fill': [1], 'press': [4]}
                assert [c['action'] for c in context['controls']] == ['fill', 'none', 'none', 'press']
    requests = [(q, p) for q, p in requests if not q.startswith('Window data:')]
    parallel = [(q, p) for q, p in requests if 'chat-parallel-' in q]
    assert len(parallel) == 4, [q for q, _ in parallel]  # No calls for invalid or general.
    for case in ('success', 'failure'):
        tag = 'chat-parallel-' + case
        contract = ('Use integer arithmetic.\n\n'
                    f'def doubled(n: int) -> int: # {tag}: return twice the input.\n'
                    'def squared(n: int) -> int: # Return the square.')
        workers = [p for q, p in parallel if q == contract]
        assert len(workers) == 2 and {parallel_assignment(p) for p in workers} == {'doubled', 'squared'}, workers
        for p in workers:
            thinking(p, True)
            assert ordinary < p['max_tokens'] < coding['max_tokens']
            assert [m['role'] for m in p['messages']] == ['system', 'user']
            assert 'tools' not in p and 'tool_choice' not in p
    requests = [(q, p) for q, p in requests if 'chat-parallel-' not in q]

    media = {q: p for q, p in requests if q.startswith('attachments-')}
    assert set(media) == {'attachments-browser-before-send', 'attachments-vision', 'attachments-followup', 'attachments-restored', 'attachments-ocr'}
    before = media['attachments-browser-before-send']['messages']
    assert all(isinstance(m['content'], str) and 'diagram.png' not in m['content'] for m in before)
    assert media['attachments-vision']['max_tokens'] > media['attachments-browser-before-send']['max_tokens']
    parts = media['attachments-vision']['messages'][-1]['content']
    assert any('invoice.pdf' in p.get('text', '') and '47' in p['text'] for p in parts)
    from base64 import b64decode
    url, = [p['image_url']['url'] for p in parts if p['type'] == 'image_url']
    assert url.startswith('data:image/jpeg;base64,') and b64decode(url.split(',', 1)[1]).startswith(b'\xff\xd8')
    assert any(m['content'] == parts for m in media['attachments-followup']['messages'])
    restored = [m['content'] for m in media['attachments-restored']['messages']]
    assert all(isinstance(value, str) and 'data:image' not in value and 'Invoice total' not in value for value in restored)
    assert any('Attachment: invoice.pdf' in value and 'Attachment: diagram.png' in value for value in restored)
    ocr = media['attachments-ocr']['messages'][-1]['content']
    assert isinstance(ocr, str) and 'Image text (OCR): diagram.png' in ocr and '47' in ocr
    requests = [(q, p) for q, p in requests if not q.startswith('attachments-')]
    bounded = next(p for q, p in requests if q == 'history-11')
    questions = [m['content'] for m in bounded['messages'] if m['role'] == 'user']
    assert questions == [f'history-{i}' for i in range(1, 12)], questions
    requests = [(q, p) for q, p in requests if not q.startswith('history-')]
    research = [p for _, p in requests if is_research(p)]
    workspace = [p for q, p in requests if not q.startswith('general-') and not is_research(p)]
    prompts = {m['content'] for p in workspace for m in p['messages'] if m['role'] == 'system'}
    assert prompts
    for q, p in requests:
        if q == 'tool':
            thinking(p, True)
            assert p['max_tokens'] == coding['max_tokens']
    for payload in workspace:
        q = next(m['content'] for m in reversed(payload['messages']) if m['role'] == 'user')
        tools = {'list_directory', 'read_file', 'fetch_url'}
        if q.startswith('write-') and q != 'write-off': tools.add('create_text_file')
        assert {t['function']['name'] for t in payload['tools']} == tools
        assert not any(m.get('content', '').startswith('general-') for m in payload['messages'])

    general = [(q, p) for q, p in requests if q.startswith('general-') and not is_research(p)]
    # General chat gets only fetch_url; file-tool calls are rejected per call,
    # which produces one extra tool round for 'general-tool'.
    assert [q for q, _ in general] == ['general-stream', 'general-cancel', 'general-tool', 'general-tool', 'general-followup'], [q for q, _ in general]
    for question, payload in general:
        assert 'tool_choice' not in payload
        assert {t['function']['name'] for t in payload['tools']} == {'fetch_url'}, payload['tools']
        messages = payload['messages']
        assert not any(prompt in m['content'] for m in messages if m['role'] == 'system' for prompt in prompts)
    tool_msgs = [m for q, p in general if q == 'general-tool' for m in p['messages'] if m['role'] == 'tool']
    assert len(tool_msgs) == 2 and all('Error:' in t['content'] and 'no workspace' in t['content'] for t in tool_msgs), tool_msgs

    # /research is app-driven: a plan completion and an answer completion, both
    # tool-free. Only the two well-formed public-https candidates survive parsing;
    # credentials, fragments and duplicates never reach the gate, and the answer
    # prompt reports each denied address as unavailable.
    assert len(research) == 2, [p['messages'][-1]['content'] for p in research]
    thinking(research[0], False)
    thinking(research[1], True)
    assert research[0]['max_tokens'] < ordinary < research[1]['max_tokens']
    for payload in research:
        assert 'tools' not in payload and 'tool_choice' not in payload
    answer = research[1]['messages'][-1]['content']
    assert answer.startswith('Question:\nresearch widgets'), answer
    assert answer.count('Unavailable: this fetch failed.') == 2, answer
    assert 'https://127.0.0.1/a' in answer and 'https://169.254.169.254/latest' in answer
    assert 'user:pw@' not in answer and '#frag' not in answer


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(dir=Path.home() / 'Library/Caches') as tmp, ThreadingHTTPServer(('127.0.0.1', 0), Stream) as server:
        server.home = Path(tmp)
        server.requests = []
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            command = [sys.argv[1], str(server.server_port)]
            env = dict(os.environ, HOME=tmp, CFFIXED_USER_HOME=tmp)
            for phase in ('blocked', 'screen', 'pending', 'save', 'restore'):
                subprocess.run([*command, '--preferences-' + phase], env=env, timeout=10, check=True)
            subprocess.run(command, env=env, timeout=45, check=True)
            check_requests(server.requests)
        finally: server.shutdown()
