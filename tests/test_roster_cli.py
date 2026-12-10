"""Contract tests for scripts/roster CLI against a local mock router and stub agents."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest


ROOT = Path(__file__).resolve().parents[1]
ROSTER_CLI = ROOT / 'scripts/roster'


class MockRouter(BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def do_GET(self):
        if self.path == '/health':
            data = json.dumps({'status': 'ok', 'models': 1}).encode()
        elif self.path == '/v1/models':
            data = json.dumps({
                'object': 'list',
                'data': [
                    {'id': 'hub-1111', 'roster_name': 'Qwen3', 'roster_status': 'ready', 'meta': {'n_ctx': 65536}},
                    {'id': 'roster/code', 'roster_name': 'Qwen3', 'roster_status': 'ready',
                     'roster_role': 'code', 'roster_target': 'hub-1111', 'meta': {'n_ctx': 65536}},
                ]
            }).encode()
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class RosterCLITests(unittest.TestCase):
    def setUp(self):
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), MockRouter)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.stop_server)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name) / 'home'
        self.home.mkdir()
        self.bin = Path(self.tmp.name) / 'bin'
        self.bin.mkdir()
        for agent in ('claude', 'codex', 'opencode', 'omp'):
            stub = self.bin / agent
            stub.write_text(
                '#!/bin/sh\n'
                'printf "AGENT=%s\\n" "$0"\n'
                'printf "ANTHROPIC_BASE_URL=%s\\n" "${ANTHROPIC_BASE_URL:-}"\n'
                'printf "ANTHROPIC_MODEL=%s\\n" "${ANTHROPIC_MODEL:-}"\n'
                'printf "OPENAI_BASE_URL=%s\\n" "${OPENAI_BASE_URL:-}"\n'
                'printf "OPENAI_API_KEY=%s\\n" "${OPENAI_API_KEY:-}"\n'
                'printf "ARGS=%s\\n" "$*"\n'
            )
            stub.chmod(0o755)
        self.env = {
            'HOME': str(self.home),
            'PATH': f'{self.bin}:/usr/bin:/bin',
            'ROSTER_PORT': str(self.port),
        }

    def stop_server(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def run_cli(self, *args):
        return subprocess.run([str(ROSTER_CLI), *args], env=self.env, capture_output=True, text=True, timeout=10)

    def test_status_lists_models(self):
        res = self.run_cli('status')
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn('hub-1111', res.stdout)
        self.assertIn('roster/code', res.stdout)
        self.assertEqual(list(self.home.iterdir()), [])

    def test_start_claude_defaults_to_code_role(self):
        res = self.run_cli('start', 'claude', '--', '--print')
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn(f'ANTHROPIC_BASE_URL=http://127.0.0.1:{self.port}\n', res.stdout)
        self.assertIn('ANTHROPIC_MODEL=roster/code\n', res.stdout)
        self.assertIn('ARGS=--model roster/code --print\n', res.stdout)
        self.assertEqual(list(self.home.iterdir()), [])

    def test_start_codex_explicit_model(self):
        res = self.run_cli('start', 'codex', '--model', 'hub-1111')
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn(f'OPENAI_BASE_URL=http://127.0.0.1:{self.port}/v1\n', res.stdout)
        self.assertIn('OPENAI_API_KEY=roster-local\n', res.stdout)
        self.assertIn('ARGS=-m hub-1111\n', res.stdout)

    def test_start_opencode_and_omp(self):
        oc = self.run_cli('start', 'opencode')
        self.assertEqual(oc.returncode, 0, oc.stderr)
        self.assertIn(f'OPENAI_BASE_URL=http://127.0.0.1:{self.port}/v1\n', oc.stdout)
        omp = self.run_cli('start', 'omp')
        self.assertEqual(omp.returncode, 0, omp.stderr)
        self.assertIn('ARGS=--model roster/roster/code\n', omp.stdout)

    def test_default_prefers_fastest_measured_or_mlx_when_no_role(self):
        class FastRouter(BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_GET(self):
                if self.path == '/health':
                    body = {'status': 'ok', 'models': 2}
                else:
                    body = {'object': 'list', 'data': [
                        {'id': 'hub-gguf', 'roster_name': 'GGUF', 'roster_status': 'ready', 'meta': {'n_ctx': 8192}},
                        {'id': 'hub-mlx', 'roster_name': 'MLX', 'roster_status': 'ready', 'roster_backend': 'mlx',
                         'roster_decode_tps': 218.9, 'meta': {'n_ctx': 8192}},
                    ]}
                data = json.dumps(body).encode()
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Content-Length', str(len(data)))
                self.end_headers()
                self.wfile.write(data)
        srv = ThreadingHTTPServer(('127.0.0.1', 0), FastRouter)
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            env = dict(self.env, ROSTER_PORT=str(srv.server_address[1]))
            res = subprocess.run([str(ROSTER_CLI), 'start', 'claude'], env=env, capture_output=True, text=True, timeout=10)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn('ANTHROPIC_MODEL=hub-mlx\n', res.stdout)
        finally:
            srv.shutdown()
            srv.server_close()
            t.join()


if __name__ == '__main__':
    unittest.main()
