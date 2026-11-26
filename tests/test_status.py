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
        self.send_response(self.server.health if self.path == '/health' else 404)
        self.end_headers()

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
  [ "$SIM" = absent ] || printf '%s\\t0\\tlocal.doorman-training.hub-abcd\\n' "$LISTENER"
else
  printf '\\t"ProgramArguments" = (\\n'
  [ "$SIM" = malformed ] || printf '\\t\\t"--port";\\n\\t\\t"%s";\\n' "$PORT"
  printf '\\t);\\n'
fi
''')
        ctl.chmod(0o700)
        self.server = HTTPServer(('127.0.0.1', 0), Health)
        self.server.health = 200
        thread = threading.Thread(target=self.server.serve_forever, kwargs={'poll_interval': 0.01})
        thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(self.server.shutdown)
        self.port = self.server.server_port
        self.env = dict(os.environ, HOME=str(root), PATH=f'{root}:/usr/bin:/bin:/usr/sbin:/sbin', PORT=str(self.port), LISTENER=str(os.getpid()))

    def endpoint(self, sim='', **overrides):
        r = subprocess.run([self.script, 'endpoint', 'hub-abcd'], env=dict(self.env, SIM=sim, **overrides), timeout=4, capture_output=True, text=True, check=True)
        self.assertEqual(r.stderr, '')
        return r.stdout.strip()

    def test_actual_submitted_port_and_health(self):
        self.assertEqual(self.endpoint(), f'{self.port} ready')
        self.server.health = 503
        self.assertEqual(self.endpoint(), f'{self.port} queued/loading (see server.log)')

    def test_other_process_must_not_count_as_ready(self):
        self.assertEqual(self.endpoint(LISTENER=str(os.getppid())), f'{self.port} queued/loading (see server.log)')

    def test_stopped_failed_and_unknown(self):
        self.assertEqual(self.endpoint('absent'), f'{8091 + 0xabcd % 20000} stopped')
        self.assertEqual(self.endpoint(LISTENER='-'), f'{self.port} not running (check log)')
        self.assertEqual(self.endpoint('malformed'), '0 unknown (cannot verify endpoint)')
        self.assertEqual(self.endpoint('denied'), '0 unknown (cannot read launchd)')


if __name__ == '__main__':
    unittest.main()
