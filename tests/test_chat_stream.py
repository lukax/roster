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
        if self.path != '/v1/models': return self.send_error(404)
        self.send_response(200); self.end_headers()
        self.wfile.write(b'{"data":[{"id":"fixture"}]}')

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        assert self.path == '/v1/chat/completions' and payload['stream'] is True
        messages = payload['messages']
        if messages[-1].get('content') == 'tool':
            assert all(m.get('content') != 'cancel' for m in messages), 'canceled turn entered chat history'
        question = next(m['content'] for m in reversed(messages) if m['role'] == 'user')
        self.send_response(200); self.send_header('Content-Type', 'text/event-stream'); self.end_headers()

        def event(delta, reason=None):
            body = {'choices': [{'index': 0, 'delta': delta, 'finish_reason': reason}]}
            self.wfile.write(('data: ' + json.dumps(body) + '\r\n\r\n').encode()); self.wfile.flush()

        def finish(reason='stop'):
            event({}, reason); self.wfile.write(b'data: [DONE]\n\n'); self.wfile.flush()

        def release():
            from time import monotonic, sleep
            limit = monotonic() + 4
            while not (self.server.home / question).exists():
                if monotonic() > limit: raise TimeoutError('UI never observed the provisional answer')
                sleep(.005)

        if question in ('stream', 'cancel'):
            event({'reasoning_content': 'private reasoning'}); event({'content': 'First '}); release()
            try: event({'content': 'second.'}); finish()
            except (BrokenPipeError, ConnectionResetError): pass  # Cancel legitimately closes the socket.
        elif question == 'tool' and messages[-1]['role'] == 'user':
            event({'tool_calls': [{'index': 0, 'id': 'call1', 'type': 'function', 'function': {'name': 'read_file', 'arguments': '{"pa'}}]})
            event({'tool_calls': [{'index': 0, 'function': {'arguments': 'th":"note.txt"}'}}]}); finish('tool_calls')
        elif question == 'tool':
            assert messages[-1]['role'] == 'tool' and messages[-1]['tool_call_id'] == 'call1' and 'fixture note' in messages[-1]['content']
            event({'content': 'Read the note.'}); finish()
        elif question == 'truncated':
            event({'tool_calls': [{'index': 0, 'id': 'unfinished', 'type': 'function', 'function': {'name': 'read_file', 'arguments': '{"path":"note.txt"}'}}]})
            # No finish_reason and no [DONE]. A syntactically complete argument is not authorization to run.
        else: raise AssertionError(question)


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(dir=Path.home() / 'Library/Caches') as tmp, ThreadingHTTPServer(('127.0.0.1', 0), Stream) as server:
        server.home = Path(tmp)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try: subprocess.run([sys.argv[1], str(server.server_port)], env=dict(os.environ, CFFIXED_USER_HOME=tmp), timeout=22, check=True)
        finally: server.shutdown()
