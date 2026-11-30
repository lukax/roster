"""Exercise the macOS reporter with isolated registrations and a real loopback listener."""
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer


class Health(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.curlrc_header = self.headers.get('X-Test-Curlrc')
        self.server.requests.append(self.path)
        self.send_response(self.server.health if self.path == '/health' else self.server.props_status if self.path == '/props' else 404)
        self.end_headers()
        if self.path == '/props':
            self.wfile.write(self.server.props)

    def log_message(self, *args):
        pass


class Status(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.script = root / 'controls with spaces'
        self.script.symlink_to(Path(__file__).resolve().parents[1] / 'scripts/models.sh')
        ctl = root / 'launchctl'
        ctl.write_text('''#!/bin/sh
[ "$1" = list ] || exit 90
[ "$SIM" != denied ] || exit 1
if [ "$#" = 1 ]; then
  printf 'PID\\tStatus\\tLabel\\n'
  [ "$SIM" = absent ] || printf '%s\\t%s\\tlocal.doorman-training.%s\\n' "$LISTENER" "${LAST_STATUS:-0}" "$LABEL"
else
  printf '\\t"ProgramArguments" = (\\n'
  if [ "$SIM" = legacy ]; then
    for arg in /bin/sh "$HOME/App/Contents/Resources/scripts/deepseek/run.sh" --worker "$HOME/App/Contents/Helpers/llama-server" "$HOME/Models/DeepSeek-V4-Flash-0731" --capabilities tools; do
      printf '\\t\\t"%s";\\n' "$arg"
    done
  elif [ "$SIM" != malformed ]; then
    printf '\\t\\t"--port";\\n\\t\\t"%s";\\n' "$PORT"
    [ "$SIM" != duplicate ] || printf '\\t\\t"--port";\\n\\t\\t"8089";\\n'
  fi
  printf '\\t);\\n'
fi
''')
        ctl.chmod(0o700)
        self.server = HTTPServer(('127.0.0.1', 0), Health)
        self.server.health = 200
        thread = threading.Thread(target=self.server.serve_forever, kwargs={'poll_interval': 0.01})
        thread.start()
        self.addCleanup(self.server.server_close)
        self.server.props_status = 200
        self.server.props = b'{"is_sleeping":false}'
        self.server.requests = []
        self.addCleanup(thread.join)
        self.addCleanup(self.server.shutdown)
        self.port = self.server.server_port
        self.conflict = f'; Port {self.port} is already in use.'
        # Advertise only this fixture's real listener, not unrelated machine
        # services (e.g. a real DeepSeek registration on legacy port 8088).
        netstat = root / 'netstat'
        netstat.write_text('#!/bin/sh\nprintf "tcp4 0 0 127.0.0.1.%s *.* LISTEN\\n" "$PORT"\n')
        netstat.chmod(0o700)
        self.env = dict(HOME=str(root), PATH=f'{root}:/usr/bin:/bin:/usr/sbin:/sbin', PORT=str(self.port), LISTENER=str(os.getpid()))

    def endpoint(self, sim='', verb='endpoint', model='hub-abcd', **overrides):
        label = 'deepseek-flash' if model == 'deepseek' else model
        r = subprocess.run([self.script, verb, model], env=dict(self.env, SIM=sim, LABEL=label, **overrides), timeout=4, capture_output=True, text=True, check=True)
        self.assertEqual(r.stderr, '')
        return r.stdout.strip()

    def test_actual_submitted_port_and_health(self):
        self.assertEqual(self.endpoint(), f'{self.port} ready')
        self.server.health = 503
        self.assertEqual(self.endpoint(), f'{self.port} queued/loading (see server.log)')
        self.server.health = 302
        self.assertEqual(self.endpoint(), f'{self.port} queued/loading (see server.log)')

    def test_sleep_probes_are_passive_and_fail_closed(self):
        self.server.props = b'{"is_sleeping":true}'
        self.assertEqual(self.endpoint(), f'{self.port} sleeping')
        self.assertEqual(self.server.requests, ['/health', '/props'])
        for body in (b'{}', b'{"is_sleeping":"false"}', b'not JSON'):
            self.server.props = body
            self.assertEqual(self.endpoint(), f'{self.port} checking')
        self.server.props = b'{"is_sleeping":false}'
        self.server.props_status = 302
        self.assertEqual(self.endpoint(), f'{self.port} checking')
        self.server.requests.clear()
        self.assertIn('queued/loading', self.endpoint(LISTENER=str(os.getppid())))
        self.assertEqual(self.server.requests, [])

    def test_every_model_reports_submitted_port_not_preference(self):
        prefs = Path(self.env['HOME']) / 'Models/LocalModels/ports'
        prefs.mkdir(parents=True)
        for model in ('qwen', 'deepseek', 'deepseek41-coder', 'hub-abcd'):
            with self.subTest(model=model):
                (prefs / model).write_text('1024\n')
                self.assertEqual(self.endpoint(model=model), f'{self.port} ready')
                self.assertEqual(self.endpoint(verb='inspect', model=model), f'{os.getpid()} {self.port} ready')
                self.assertEqual(self.endpoint(verb='inspect-port', model=model), f'{os.getpid()} {self.port} 1024 ready')
                for sim in ('malformed', 'duplicate'):
                    self.assertEqual(self.endpoint(sim, model=model), '0 unknown (cannot verify endpoint)')
                self.assertEqual(self.endpoint('absent', model=model), '0 stopped')

    def test_legacy_deepseek_worker_without_port(self):
        self.assertEqual(self.endpoint('legacy', model='deepseek', LISTENER='-'), '8088 not running (check log)')
        self.assertEqual(self.endpoint('legacy', model='qwen', LISTENER='-'), '0 unknown (cannot verify endpoint)')

    def test_health_ignores_user_proxy_and_curl_configuration(self):
        (Path(self.env['HOME']) / '.curlrc').write_text('header = "X-Test-Curlrc: present"\n')
        # If used as a proxy, our listener receives an absolute URL and returns 404.
        proxy = f'http://127.0.0.1:{self.port}'
        self.assertEqual(self.endpoint(http_proxy=proxy, ALL_PROXY=proxy, NO_PROXY='', no_proxy=''), f'{self.port} ready')
        self.assertIsNone(self.server.curlrc_header)

    def test_inspect_identifies_registration_and_unverified_endpoint(self):
        self.assertEqual(self.endpoint(verb='inspect'), f'{os.getpid()} {self.port} ready')
        self.assertEqual(self.endpoint(verb='inspect', LISTENER='-'), f'- {self.port} not running (check log)' + self.conflict)
        self.assertEqual(self.endpoint(verb='inspect', LISTENER='-', LAST_STATUS='78'), f'- {self.port} not running (last exit status 78; check log)' + self.conflict)
        self.assertEqual(self.endpoint(verb='inspect', LISTENER='-', LAST_STATUS='-9'), f'- {self.port} not running (terminated by signal 9; check log)' + self.conflict)
        self.assertEqual(self.endpoint('denied', verb='inspect'), '- 0 unknown (cannot read launchd)')
        self.assertEqual(self.endpoint('malformed', verb='inspect'), '- 0 unknown (cannot verify endpoint)')
        self.assertEqual(self.endpoint('absent', verb='inspect'), '- 0 stopped')
        self.assertEqual(self.endpoint('absent', verb='inspect-port'), '- 0 auto stopped')

    def test_invalid_preference_does_not_override_verified_endpoint(self):
        pref = Path(self.env['HOME']) / 'Models/LocalModels/ports/hub-abcd'
        pref.parent.mkdir(parents=True)
        pref.write_text('65536\n')
        self.assertEqual(self.endpoint(verb='inspect-port'), f'{os.getpid()} {self.port} invalid ready')
        self.assertEqual(self.endpoint('absent', verb='inspect-port'), '- 0 invalid stopped')

    def test_other_process_must_not_count_as_ready(self):
        self.assertEqual(self.endpoint(LISTENER=str(os.getppid())), f'{self.port} queued/loading (see server.log)' + self.conflict)

    def test_stopped_failed_and_unknown(self):
        self.assertEqual(self.endpoint('absent'), '0 stopped')
        self.assertEqual(self.endpoint(LISTENER='-'), f'{self.port} not running (check log)' + self.conflict)
        self.assertEqual(self.endpoint('malformed'), '0 unknown (cannot verify endpoint)')
        self.assertEqual(self.endpoint('denied'), '0 unknown (cannot read launchd)')


if __name__ == '__main__':
    unittest.main()
