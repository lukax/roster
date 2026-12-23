"""Run with the compiled tests/test_model_benchmark.swift; no real worker or weights."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Worker(BaseHTTPRequestHandler):
    def do_POST(self):
        assert self.path == '/v1/chat/completions'
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        text = body['messages'][0]['content']
        run = self.server
        if body['stream']:
            assert body['cache_prompt'] and body['stream_options']['include_usage']
            if run.prompt is not None:
                assert run.prompt == text
            cached = 38 if run.prompt else 0
            run.prompt = text
            run.events.append('stream')
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream')
            self.end_headers()
            for event in [
                {'choices': [{'delta': {'role': 'assistant'}}]},
                {'choices': [{'delta': {'reasoning_content': 'private'}}]},
                {'choices': [{'delta': {'content': 'hi'}}]},
                {'timings': {'cache_n': cached, 'prompt_n': 40 - cached}},
                {'choices': [], 'usage': {'prompt_tokens': 40}},
            ]:
                self.wfile.write(f'data: {json.dumps(event)}\r\n\r\n'.encode())
            self.wfile.write(b'data: [DONE]\r\n\r\n')
            return

        assert not body['cache_prompt']
        message = {'reasoning_content': 'private'}
        reply = {'choices': [{'message': message}]}
        if 'tools' in body:
            run.events.append('tool')
            if run.slots == 1:
                self.send_error(422)
                return
            message['content'] = '<tool_call>{"name":"get_line_count","arguments":{"path":"README.md"}}</tool_call>'
        elif 'def double' in text:
            run.events.append('edit')
            message['content'] = 'def double(n): return n * 2'
        elif 'valid JSON' in text:
            run.events.append('json')
            message['content'] = '{"ok":true,"count":3}'
        elif body.get('enable_thinking'):
            run.events.append('thinking')
            reply['usage'] = {'completion_tokens': 10, 'completion_tokens_details': {'reasoning_tokens': 7}}
        elif body['max_tokens'] == 32:
            run.events.append('throughput')
            run.trials.append(text)
            # Only the second pair may overlap. Neither can finish until both arrive.
            if len(run.trials) > 2:
                run.barrier.wait(timeout=3)
            reply['usage'] = {'completion_tokens': 12}
        else:
            run.events.append('speed')
            reply['timings'] = {'prompt_n': 40, 'predicted_n': 20,
                                'prompt_per_second': 1000, 'predicted_per_second': 120}
            if run.slots == 2:
                reply['timings'].update(draft_n=16, draft_n_accepted=12)
        payload = json.dumps(reply).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *args):
        pass


def check(executable, slots):
    with tempfile.TemporaryDirectory() as folder, ThreadingHTTPServer(('127.0.0.1', 0), Worker) as server:
        root = Path(folder).resolve()
        (root / 'scripts').mkdir()
        script = root / 'scripts' / 'models.sh'
        script.write_text('''#!/bin/sh
[ "$1" = inspect ] && [ "$2" = local ] && [ ! -f "$TEST_ROOT/changed" ] || exit 1
echo "$PPID $TEST_PORT ready"
''')
        script.chmod(0o700)
        # Run the Swift fixture itself with worker argv so production inspection,
        # process generation tracking and RSS sampling all exercise a real PID.
        runner = root / 'llama-server'
        shutil.copy2(executable, runner)
        model = root / 'local.gguf'
        model.write_bytes(b'fixture')
        port = str(server.server_port)
        server.slots, server.prompt = slots, None
        server.events, server.trials = [], []
        server.barrier = threading.Barrier(2)
        thread = threading.Thread(target=server.serve_forever, kwargs={'poll_interval': .02})
        thread.start()
        try:
            subprocess.run([runner, '--model', model, '--port', port, '--ctx-size', '8192',
                            '--parallel', str(slots), '--gpu-layers', 'all', '--temp', '0.60',
                            '--top-p', '0.95', '--min-p', '0.01', '--repeat-penalty', '1.00',
                            '--reasoning-budget', '0' if slots == 1 else '4096'],
                           env=dict(os.environ, TEST_ROOT=str(root), TEST_PORT=port), check=True, timeout=15)
        finally:
            server.shutdown()
            thread.join()
        suite = ['speed', 'tool', 'edit', 'json']
        extra = ['throughput'] * 4 + ['thinking'] if slots == 2 else []
        assert server.events == ['speed'] + suite + ['stream', 'stream'] + extra + suite, server.events
        assert sorted(server.trials[:2]) == sorted(server.trials[2:])


if __name__ == '__main__':
    for count in (1, 2):
        check(sys.argv[1], count)
    print('Benchmark attribution, optimization probes and telemetry passed.')
