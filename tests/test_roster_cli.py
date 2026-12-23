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


def row(model, context=65536, status='ready', **extra):
    return {'id': model, 'roster_name': model, 'roster_status': status, 'meta': {'n_ctx': context}, **extra}


class MockRouter(BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def do_GET(self):
        self.server.requests.append(('GET', self.path))
        if self.path == '/health':
            data = json.dumps({'status': 'ok', 'models': len(self.server.rows)}).encode()
        elif self.path == '/v1/models':
            data = json.dumps({'object': 'list', 'data': self.server.rows}).encode()
        elif self.path == '/v1/roster/autopilot':
            data = json.dumps({
                'mode': 'shield',
                'uses_cloud': True,
                'roles': {'roster/code': 'hub-1111'},
                'ledger': {
                    'local_requests': 12,
                    'cloud_requests': 3,
                    'local_share_percent': 80,
                    'subagents_offloaded': 9,
                    'loops_rescued': 1,
                    'estimated_saved_usd': 4.25,
                },
            }).encode()
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        self.server.requests.append(('POST', self.path))
        self.send_error(405)


class RosterCLITests(unittest.TestCase):
    def setUp(self):
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), MockRouter)
        self.server.rows = [
            row('hub-1111', 4096, 'stopped'),
            row('roster/code', 4096, 'stopped', roster_role='code', roster_target='hub-1111'),
            row('hub-long'),
        ]
        self.server.requests = []
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, args=(0.02,), daemon=True)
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
        self.assertEqual(self.server.requests, [('GET', '/health'), ('GET', '/v1/models')])

    def test_start_codex_explicit_model(self):
        res = self.run_cli('start', 'codex', '--model', 'hub-1111')
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn(f'OPENAI_BASE_URL=http://127.0.0.1:{self.port}/v1\n', res.stdout)
        self.assertIn('OPENAI_API_KEY=roster-local\n', res.stdout)
        self.assertIn('ARGS=-m hub-1111\n', res.stdout)
        self.assertEqual(self.server.requests, [('GET', '/health')])

    def test_opencode_uses_reviewed_physical_model(self):
        oc = self.run_cli('start', 'opencode', '--', '--agent', 'plan')
        self.assertEqual(oc.returncode, 0, oc.stderr)
        self.assertIn('ARGS=--model roster/hub-1111 --agent plan\n', oc.stdout)
        self.assertEqual(self.server.requests, [('GET', '/health'), ('GET', '/v1/models')])
        self.assertEqual(list(self.home.iterdir()), [])

    def test_opencode_explicit_and_passthrough_models(self):
        for args, expected in [
            (['--model', 'hub-long', '--', 'run', 'hello world'], 'run --model roster/hub-long hello world'),
            (['--', 'run', '-m', 'roster/hub-long', 'hello'], 'run -m roster/hub-long hello'),
            (['--', '--model=roster/hub-long'], '--model=roster/hub-long'),
        ]:
            with self.subTest(args=args):
                self.server.requests.clear()
                oc = self.run_cli('start', 'opencode', *args)
                self.assertEqual(oc.returncode, 0, oc.stderr)
                self.assertIn(f'ARGS={expected}\n', oc.stdout)
                self.assertEqual(self.server.requests, [('GET', '/health')])

    def test_opencode_rejects_remote_or_conflicting_model_options(self):
        for args in [
            ['--', 'run', '--model', 'remote/chat'],
            ['--model', 'hub-long', '--', '-m', 'roster/hub-1111'],
        ]:
            with self.subTest(args=args):
                oc = self.run_cli('start', 'opencode', *args)
                self.assertEqual(oc.returncode, 2)
                self.assertNotIn('AGENT=', oc.stdout)

    def test_opencode_does_not_substitute_for_missing_explicit_role(self):
        oc = self.run_cli('start', 'opencode', '--model', 'roster/vision')
        self.assertNotEqual(oc.returncode, 0)
        self.assertNotIn('AGENT=', oc.stdout)

    def test_omp_default_role(self):
        omp = self.run_cli('start', 'omp')
        self.assertEqual(omp.returncode, 0, omp.stderr)
        self.assertIn('ARGS=--model roster/roster/code\n', omp.stdout)

    def assert_default(self, rows, expected):
        self.server.rows = rows
        result = self.run_cli('start', 'claude')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'ANTHROPIC_MODEL={expected}\n', result.stdout)
        self.assertEqual(self.server.requests, [('GET', '/health'), ('GET', '/v1/models')])

    def test_coding_context_beats_fast_chat_and_unrelated_role(self):
        self.assert_default([
            row('hub-chat', 4096, roster_decode_tps=221),
            row('roster/fast', roster_role='fast', roster_target='hub-code', roster_decode_tps=999),
            row('hub-code', roster_decode_tps=40),
        ], 'hub-code')

    def test_coding_prefers_a_tool_capable_worker_over_a_faster_text_template(self):
        self.assert_default([
            row('hub-fast', roster_capabilities={'tools': False}, roster_decode_tps=180),
            row('hub-other', roster_capabilities={'tools': True}, roster_decode_tps=40),
        ], 'hub-other')

    def test_sleeping_coding_model_beats_cold_start(self):
        self.assert_default([
            row('hub-cold', 131072, 'stopped', roster_decode_tps=200),
            row('hub-sleep', 32768, 'sleep'),
        ], 'hub-sleep')

    def test_measured_speed_breaks_ties_not_backend_name(self):
        self.assert_default([
            row('hub-mlx', roster_backend='mlx'), row('hub-slower', roster_decode_tps=32),
            row('hub-faster', roster_decode_tps=51),
        ], 'hub-faster')

    def test_automatic_choice_skips_larger_profiles_requiring_review(self):
        self.assert_default([
            row('hub-blocked', 65536, 'stopped', roster_start_plan='blocked'),
            row('hub-switch', 65536, 'stopped', roster_start_plan='switch'),
            row('hub-pressure', 65536, 'stopped', roster_start_plan='start-anyway'),
            row('hub-trial', 65536, 'stopped', roster_start_plan='trial'),
            row('hub-ordinary', 4096, 'stopped', roster_start_plan='start'),
        ], 'hub-ordinary')

    def test_short_only_is_usable(self):
        self.assert_default([None, row('', 65536), row('hub-small', 4096, 'stopped')], 'hub-small')

    def test_no_viable_rows_does_not_launch(self):
        self.server.rows = [
            None, {}, row(42), row(' '), row('bad-status', status='error'), row('no-context', 0),
            row('roster/code', roster_role='code', roster_target='not-installed'),
            row('roster/vision', roster_role='vision', roster_target='bad-status'),
        ]
        result = self.run_cli('start', 'claude')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('No usable local model', result.stderr)
        self.assertNotIn('AGENT=', result.stdout)
        self.assertEqual(self.server.requests, [('GET', '/health'), ('GET', '/v1/models')])

    def test_autopilot_status_command(self):
        res = self.run_cli('autopilot')
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn('shield (cloud armed)', res.stdout)
        self.assertIn('80% share', res.stdout)
        self.assertIn('$4.25 saved', res.stdout)
        self.assertIn('9 subagents local', res.stdout)

    def test_start_claude_shield_preserves_auth_and_model(self):
        env = dict(self.env, ANTHROPIC_API_KEY='sk-ant-user-real')
        res = subprocess.run([str(ROSTER_CLI), 'start', 'claude', '--shield', '--', '--print'],
                             env=env, capture_output=True, text=True, timeout=10)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn(f'ANTHROPIC_BASE_URL=http://127.0.0.1:{self.port}\n', res.stdout)
        self.assertIn('ANTHROPIC_MODEL=\n', res.stdout)
        self.assertIn('ARGS=--print\n', res.stdout)

    def test_start_codex_shield_preserves_key(self):
        env = dict(self.env, OPENAI_API_KEY='sk-openai-user-real')
        res = subprocess.run([str(ROSTER_CLI), 'start', 'codex', '--shield'],
                             env=env, capture_output=True, text=True, timeout=10)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn(f'OPENAI_BASE_URL=http://127.0.0.1:{self.port}/v1\n', res.stdout)
        self.assertIn('OPENAI_API_KEY=sk-openai-user-real\n', res.stdout)
        self.assertIn('ARGS=\n', res.stdout)


if __name__ == '__main__':
    unittest.main()
