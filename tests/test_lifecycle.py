"""Drive the real controller against private launchd, admission and port fixtures."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import errno
import fcntl
import hashlib
from http.server import BaseHTTPRequestHandler
import json
import multiprocessing
import os
from pathlib import Path
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import uuid


PREFIX = 'local.roster.'
A, B = 'hub-abcd1', 'hub-bcde2'
SCRIPT = Path(__file__).resolve().parents[1] / 'scripts/models.sh'


def splash_reservation_mib(ctx, lanes):
    # Resident base, the window's KV, side-prefix room, runtime margin, 320 MiB a lane past the first
    # and 512 MiB outside the engine's cap, in whole GiB (SplashContextPreference.reservationMiB).
    states = 32 if lanes == 8 else lanes
    return (23234 + (ctx * 165 + 8191) // 8192 + 825 + 512 + (states - 1) * 320 + 512 + 1023) // 1024 * 1024


# With the two lanes used for low-memory starts.
SPLASH_RESERVATION_MIB = {4096: 25600, 8192: 25600, 16384: 26624, 32768: 26624, 65536: 27648,
                          131072: 28672, 262144: 30720, 524288: 36864}
assert all(splash_reservation_mib(ctx, 2) == charge for ctx, charge in SPLASH_RESERVATION_MIB.items())


def executable(path, program):
    path.write_text('#!/bin/sh\n' + program + '\n')
    path.chmod(0o700)


def source_list(target):
    return subprocess.check_output(['/bin/sh', '-c', f'. ./scripts/sources.sh; {target}'],
                                   cwd=SCRIPT.parent.parent, text=True).splitlines()


def compile_admission(output, *flags):
    subprocess.run(['/usr/bin/xcrun', 'swiftc', *source_list('admission_sources'), *flags, '-o', output],
                   cwd=SCRIPT.parent.parent, check=True)


def profile_gguf(architecture, heads=1, token=b'x', context_length=131072, expert_count=None, expert_used_count=None, extra_uint32=None):
    def string(data):
        return struct.pack('<Q', len(data)) + data

    fields = {'general.architecture': struct.pack('<I', 8) + string(architecture.encode())}
    if architecture != 'clip':
        for key, value in [('block_count', 8), ('attention.head_count', heads), ('embedding_length', heads * 128),
                           ('context_length', context_length)]:
            fields[architecture + '.' + key] = struct.pack('<II', 4, value)
        if expert_count is not None:
            fields[architecture + '.expert_count'] = struct.pack('<II', 4, expert_count)
        if expert_used_count is not None:
            fields[architecture + '.expert_used_count'] = struct.pack('<II', 4, expert_used_count)
        if extra_uint32:
            for key, value in extra_uint32.items():
                fields[architecture + '.' + key] = struct.pack('<II', 4, value)
        fields['tokenizer.ggml.model'] = struct.pack('<I', 8) + string(b'gpt2')
        fields['tokenizer.ggml.tokens'] = struct.pack('<IIQ', 9, 8, 1) + string(token)
    return (struct.pack('<4sIQQ', b'GGUF', 3, 1, len(fields))
            + b''.join(string(k.encode()) + v for k, v in fields.items()) + bytes(128))


def sleeping_http_peer(listener, token, gate):
    """Accept only the authenticated empty POST; the test picks the result at commit time."""
    class Request(BaseHTTPRequestHandler):
        def do_POST(self):
            if (self.path != '/roster/shutdown-if-sleeping' or
                    self.headers.get('X-Roster-Idle-Token') != token or self.headers.get('Content-Length') != '0'):
                self.send_error(403)
                return
            gate.send('sleep gate')
            self.result = gate.recv()
            self.send_response_only(self.result)
            self.send_header('Content-Length', '0')
            self.end_headers()

    with listener, gate:
        gate.send('listening')
        while True:
            connection, address = listener.accept()
            with connection:
                request = Request(connection, address, None)
            if getattr(request, 'result', None) == 200:
                return


class Lifecycle(unittest.TestCase):
    @classmethod
    def production_helper(cls):
        if not hasattr(cls, '_admission'):
            tmp = tempfile.TemporaryDirectory(dir=Path.home())
            cls.addClassCleanup(tmp.cleanup)
            cls._admission = Path(tmp.name) / 'model-admission'
            compile_admission(cls._admission)
        return cls._admission

    def setUp(self):
        # Real folder grants do not follow symlinks (including the /var alias).
        tmp = tempfile.TemporaryDirectory(dir=Path.home())
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.control = self.home / 'Models/LocalModels'
        self.registry = self.control / 'installed'
        self.registry.mkdir(parents=True)
        self.jobs = self.home / 'jobs'
        self.jobs.mkdir()
        (self.home / 'job-argv').mkdir()
        self.events = self.home / 'events'
        self.events.touch()
        self.drain = self.control / 'stopping.pid'
        self.helpers = self.home / 'Applications/Roster.app/Contents/Helpers'
        self.helpers.mkdir(parents=True)
        bindir = self.home / 'bin'
        bindir.mkdir()
        self.env = dict(HOME=str(self.home), PATH=f'{bindir}:/usr/bin:/bin:/usr/sbin:/sbin')
        executable(bindir / 'defaults', '''
[ "$*" = 'read local.roster.model-controls modelIdleMinutes' ] && [ -n "$IDLE_MINUTES" ] || exit 1
echo "$IDLE_MINUTES"''')
        executable(self.helpers / 'llama-server', '[ "$1" = --help ]')
        executable(self.helpers / 'model-admission', '''
case "$1" in
 --profile|--preflight|--sampling-defaults|--speculation-options) [ -z "$FILE_ADMISSION" ] || exec "$FILE_ADMISSION" "$@";;
esac
case "$1" in
 --sampling-defaults) echo "${PUBLISHER:-default}";;
 --profile|--preflight)
   if [ "$1" = --preflight ]; then
     echo "check $2" >> "$HOME/events"
     printf '%s\\n' "$@" > "$HOME/last-preflight"
     if [ -n "$REQUIRED_MEMBER" ] && [ ! -s "$REQUIRED_MEMBER" ]; then echo 'blocked missing shard'; exit 1; fi
   fi
   weights="$HOME/Models/$2.gguf"
   case "$2" in hub-*)
     record="$HOME/Models/LocalModels/installed/${2#hub-}.json"
     [ -f "$record" ] && [ ! -L "$record" ] || exit 1
     weights=$(/usr/bin/plutil -extract path raw "$record") || exit 1;;
   esac
   printf '5120 metal 65536 1 f16 none none\\n%s\\n-\\n-\\n' "$weights";;
 --admit) echo "admit $2" >> "$HOME/events"
    printf '%s\\n' "$@" > "$HOME/last-admission"
    if [ -n "$CHANGE_AFTER_ADMIT" ]; then
      rm -f "$HOME/Models/LocalModels/draft/$2" "$HOME/Models/LocalModels/parallel/$2" "$HOME/Models/LocalModels/ctx/$2"
    fi
    if [ -n "$SETTLE_AFTER" ]; then
      n=$(($(cat "$HOME/settle" 2>/dev/null || echo 0) + 1)); echo "$n" > "$HOME/settle"
      live="${SETTLE_LIVE:-$n}0.0"
      if [ "$n" -le "$SETTLE_AFTER" ]; then echo "start-anyway needs about 88.0 GiB, only $live GiB live after headroom; registered 0.0 GiB; model budget 96.0 GiB (Metal 96.0 GiB); live $live GiB before 0.0 GiB headroom."
      else echo 'start fits'; fi
    elif [ -n "$DECISION" ]; then echo "$DECISION"
    elif [ "$#" = 4 ]; then sleep .1; echo "${ALONE_DECISION:-start fits}"
    else echo 'switch one model fits'; fi;;
esac''')
        executable(bindir / 'netstat', '''
if [ -n "$REAL_NETSTAT" ]; then exec /usr/sbin/netstat "$@"; fi
[ -z "$BAD_NETSTAT" ] || exit 1
[ -z "$EMPTY_NETSTAT" ] || exit 0
echo 'Proto Recv-Q Send-Q Local Address Foreign Address (state)'
if [ -f "$HOME/stolen" ]; then OCCUPIED="$OCCUPIED $(cat "$HOME/stolen")"; fi
for port in $OCCUPIED; do printf 'tcp4 0 0 127.0.0.1.%s *.* LISTEN\\n' "$port"; done''')
        executable(bindir / 'launchctl', '''
case "$1" in
 list)
   if [ "$#" = 2 ]; then
     [ -z "$BAD_PORT" ] || exit 1
     # Like launchd, answer for a registration from one read: it is either there or gone.
     pid=$(cat "$HOME/jobs/$2" 2>/dev/null) || exit 1
     case "$pid" in ''|*[!0-9]*) ;; *) printf '\\t"PID" = %s;\\n' "$pid";; esac
     printf '"ProgramArguments" = (\\n'
     if [ -f "$HOME/job-argv/$2" ]; then
       while IFS= read -r arg; do printf '"%s";\\n' "$arg"; done < "$HOME/job-argv/$2"
     else
       # Seeded registrations carry normal reservations unless a test supplies legacy argv explicitly.
       printf '"/usr/bin/env";\\n"ROSTER_RESERVATION_MIB=5120";\\n"ROSTER_DRAFT_ID=none";\\n'
       case "$2" in
         *.qwen) port=8089;;
         *.deepseek41-coder) port=8087;;
         *.hub-*) key=${2##*hub-}; hex=${key%"${key#????}"}; port=$((8091 + 0x$hex % 20000));;
         *) exit 1;;
       esac
       printf '"--port";\\n"%s";\\n' "$port"
     fi
     printf ');\\n'
   else
     [ -z "$BAD_LIST" ] || exit 0
     printf 'PID\\tStatus\\tLabel\\n'
     for job in "$HOME"/jobs/*; do
       pid=$(cat "$job" 2>/dev/null) || continue
       printf '%s\\t0\\t%s\\n' "$pid" "${job##*/}"
     done
   fi;;
 submit)
   echo "submit $3" >> "$HOME/events"
   printf '%s\\n' "$@" > "$HOME/argv"
   label=$3
   while [ "$1" != -- ]; do shift; done; shift
   printf '%s\\n' "$@" > "$HOME/job-argv/$label"
   case "$STEAL_ON_SUBMIT" in
     each) awk '/^--port$/ { getline; print; exit }' "$HOME/job-argv/$label" >> "$HOME/stolen";;
     '') ;;
     *) echo "$STEAL_ON_SUBMIT" > "$HOME/stolen";;
   esac
   echo '-' > "$HOME/jobs/$label";;
 remove)
   echo "remove $2" >> "$HOME/events"
   [ -z "$FAIL_REMOVE" ] || exit 1
   rm "$HOME/jobs/$2" || exit 1
   rm -f "$HOME/job-argv/$2"
   [ -z "$NOTIFY_REMOVE" ] || echo unregistered
   if [ -n "$INTERRUPT" ]; then echo unregistered; exec /bin/sleep 30; fi;;
 *) exit 90;;
esac''')
        hub = self.home / 'Models/Hub'
        hub.mkdir()
        for model in (A, B):
            weights = hub / (model + '.gguf')
            weights.write_bytes(b'controller fixture')
            self.record(model).write_text(json.dumps({'path': str(weights)}))

    def record(self, model):
        return self.registry / (model.removeprefix('hub-') + '.json')

    def job(self, model):
        return self.jobs / (PREFIX + model)

    def run_ctl(self, *args, **env):
        return subprocess.run([SCRIPT, *args], env={**self.env, **env}, text=True, capture_output=True, timeout=5)

    def assert_command(self, *args, code=0, **env):
        result = self.run_ctl(*args, **env)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        return result.stdout.strip()

    def test_delete_requires_reviewed_worker_and_keeps_inherited_lock(self):
        path = self.control / 'lifecycle.lock'
        with path.open('a+b') as lock, path.open('r+b') as competing:
            fcntl.flock(lock, fcntl.LOCK_EX)

            def drain(expected, code, **env):
                result = subprocess.run([SCRIPT, 'delete-drain', A, expected], stdin=lock,
                                        env={**self.env, **env}, text=True, capture_output=True, timeout=5)
                self.assertEqual(result.returncode, code, result.stdout + result.stderr)
                with self.assertRaises(BlockingIOError):
                    fcntl.flock(competing, fcntl.LOCK_EX | fcntl.LOCK_NB)

            self.job(A).write_text(str(os.getpid()))
            drain('stopped', 1)
            drain('-', 1)
            token = self.assert_command('delete-identity', A)
            pid, port, birth = map(int, token.split(':'))
            self.assertEqual(pid, os.getpid())
            drain(f'{pid + 1}:{port}:{birth}', 1)
            drain(f'{pid}:{port + 1}:{birth}', 1)
            drain(f'{pid}:{port}:{birth + 1}', 1)
            drain(token, 1, BAD_LIST='1')
            self.assertEqual(self.events.read_text(), '')
            self.job(A).write_text('-')
            self.assert_command('delete-identity', A, code=1)
            drain('-', 1)
            self.assertTrue(self.job(A).exists())
            self.job(A).unlink()
            self.assert_command('delete-drain', A, 'stopped', code=1)  # No inherited fd.
            self.job(B).write_text('-')
            argv = self.home / 'job-argv' / (PREFIX + B)
            argv.write_text('/usr/bin/env\nROSTER_RESERVATION_MIB=128\nROSTER_DRAFT_ID=' + A +
                            '\n/server\n--model-draft\n/path/to/model.gguf\n')
            drain('stopped', 1)
            argv.write_text('/legacy/server\n--model-draft\n/path/to/model.gguf\n')
            drain('stopped', 1)
            self.assertEqual(self.events.read_text(), '')
            argv.write_text('/server\n--port\n8093\n')
            with subprocess.Popen(['/bin/sleep', '30']) as worker:
                self.job(A).write_text(str(worker.pid))
                token = self.assert_command('delete-identity', A)
                with subprocess.Popen([SCRIPT, 'delete-drain', A, token], stdin=lock,
                                      env={**self.env, 'NOTIFY_REMOVE': '1'}, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as ctl:
                    try:
                        self.assertTrue(select.select([ctl.stderr], [], [], 4)[0], 'reviewed worker was not stopped')
                        self.assertEqual(ctl.stderr.readline(), b'unregistered\n')
                        self.assertIsNone(ctl.poll(), 'controller returned before reviewed worker exited')
                    finally:
                        worker.terminate()
                        worker.wait(timeout=2)
                    out, err = ctl.communicate(timeout=4)
                    self.assertEqual(ctl.returncode, 0, (out, err))
            self.assertEqual(self.assert_command('delete-identity', A), 'stopped')
            drain('stopped', 0)
            self.assertTrue(self.job(B).exists())
            self.drain.write_text('cannot verify previous process\n')
            drain('stopped', 1)

    def submitted_port(self, model):
        args = (self.home / 'job-argv' / (PREFIX + model)).read_text().splitlines()
        self.assertEqual(args.count('--port'), 1)
        port = args[args.index('--port') + 1]
        self.assertTrue(1024 <= int(port) <= 65535)
        self.assertEqual(self.assert_command('inspect', model), f'- {port} not running (check log)')
        self.assertEqual(self.assert_command('endpoint', model), f'{port} not running (check log)')
        return port

    def test_idle_preference_applies_on_launch(self):
        tokens = set()
        for action, minutes, seconds in [('start', '', '900'), ('restart', '2', '120'), ('restart', '0', '-1')]:
            with self.subTest(minutes=minutes):
                self.assert_command(action, A, IDLE_MINUTES=minutes)
                args = (self.home / 'job-argv' / (PREFIX + A)).read_text().splitlines()
                self.assertEqual(args.count('--sleep-idle-seconds'), 1)
                self.assertEqual(args[args.index('--sleep-idle-seconds') + 1], seconds)
                token = uuid.UUID(args[3].removeprefix('ROSTER_IDLE_SWITCH_TOKEN='))
                self.assertNotIn(token, tokens)
                tokens.add(token)

    def test_empty_listener_fallback_allows_start_but_errors_block(self):
        lsof = self.home / 'bin/lsof'
        executable(lsof, 'echo "inspection failed" >&2; exit 1')
        self.assertIn('Cannot inspect listening ports', self.assert_command('start', A, code=1, EMPTY_NETSTAT='1'))
        self.assertFalse(self.job(A).exists())
        executable(lsof, 'exit 1')
        self.assert_command('start', A, EMPTY_NETSTAT='1')
        self.assertTrue(self.job(A).exists())

    def test_overlapping_start_and_confirmed_switch(self):
        with ThreadPoolExecutor(2) as pool:
            results = list(pool.map(lambda model: self.run_ctl('start', model), (A, B)))
        self.assertEqual(sorted(r.returncode for r in results), [0, 1], [(r.stdout, r.stderr) for r in results])
        winner, loser = (A, B) if results[0].returncode == 0 else (B, A)
        self.assertIn('switch ', next(r.stdout for r in results if r.returncode))
        self.assertEqual(list(self.jobs.iterdir()), [self.job(winner)])
        self.assert_command('switch', loser)
        self.assertEqual(list(self.jobs.iterdir()), [self.job(loser)])
        self.assert_command('stop', loser)
        self.assertEqual(list(self.jobs.iterdir()), [])

    def test_routed_switch_stops_only_reviewed_worker(self):
        with subprocess.Popen(['/bin/sleep', '30']) as worker:
            try:
                self.job(B).write_text(str(worker.pid))
                token = self.assert_command('delete-identity', B)
                pid, port, birth = map(int, token.split(':'))
                for consent in ('', f'qwen {token}', f'{B} {pid}:{port}:{birth + 1}'):
                    self.assert_command('switch', A, consent, code=1)
                    self.assertTrue(self.job(B).exists())
                    self.assertFalse(self.job(A).exists())
                self.assertNotIn('remove ', self.events.read_text())
                with subprocess.Popen([SCRIPT, 'switch', A, f'{B} {token}'], env={**self.env, 'NOTIFY_REMOVE': '1'},
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE) as ctl:
                    try:
                        self.assertTrue(select.select([ctl.stderr], [], [], 4)[0], 'reviewed peer was not stopped')
                        self.assertEqual(ctl.stderr.readline(), b'unregistered\n')
                    finally:
                        worker.terminate()
                        worker.wait(timeout=2)
                    out, err = ctl.communicate(timeout=4)
                    self.assertEqual(ctl.returncode, 0, (out, err))
                self.assertEqual(list(self.jobs.iterdir()), [self.job(A)])
            finally:
                if worker.poll() is None:
                    worker.terminate()

    @contextmanager
    def tracked_http_peer(self):
        # Own our socket before submitting the fixture registration. Picking
        # the first free automatic port makes reuse of the retired route observable.
        with socket.socket() as listener:
            for port in range(8091, 65536):
                try:
                    listener.bind(('127.0.0.1', port))
                    break
                except OSError as error:
                    if error.errno != errno.EADDRINUSE:
                        raise
            else:
                self.fail('No private test port available')
            listener.listen()
            self.assert_command('set-port', B, str(port))
            self.assert_command('start', B)
            args = (self.home / 'job-argv' / (PREFIX + B)).read_text().splitlines()
            token = next(arg.split('=', 1)[1] for arg in args if arg.startswith('ROSTER_IDLE_SWITCH_TOKEN='))
            self.env['OCCUPIED'] = ' '.join(map(str, range(8091, port)))
            (self.home / 'stolen').write_text(str(port))
            spawn = multiprocessing.get_context('spawn')
            controller, gate = spawn.Pipe()
            worker = spawn.Process(target=sleeping_http_peer, args=(listener, token, gate))
            worker.start()
            gate.close()
            listener.close()
            self.job(B).write_text(str(worker.pid))
            try:
                self.assertTrue(controller.poll(3), 'Private HTTP worker did not start')
                self.assertEqual(controller.recv(), 'listening')
                yield worker, controller, port
            finally:
                controller.close()
                if worker.is_alive():
                    worker.terminate()
                worker.join(2)
                worker.close()

    def test_sleeping_switch_requires_supported_still_sleeping_worker(self):
        with self.tracked_http_peer() as (worker, gate, port), ThreadPoolExecutor(1) as pool:
            for status in (404, 409):
                with self.subTest(http_status=status):
                    result = pool.submit(self.assert_command, 'switch-sleeping', A, code=1)
                    self.assertTrue(gate.poll(4), 'Authenticated POST did not reach the tracked peer')
                    self.assertEqual(gate.recv(), 'sleep gate')
                    gate.send(status)
                    self.assertTrue(result.result().startswith('switch '))
                    self.assertEqual(self.job(B).read_text(), str(worker.pid))
                    self.assertFalse(self.job(A).exists())
                    self.assertTrue(worker.is_alive())
            self.assertNotIn('remove ', self.events.read_text())

    def test_sleeping_switch_never_probes_unverified_or_multiple_peers(self):
        with self.tracked_http_peer() as (worker, gate, port):
            pref = self.control / 'ports' / A
            pref.write_text(f'{port}\n')
            self.assertIn(f'Port {port} is already in use', self.assert_command('switch-sleeping', A, code=1))
            pref.unlink()
            self.job('qwen').write_text('-')
            self.assertTrue(self.assert_command('switch-sleeping', A, code=1).startswith('switch '))
            self.job('qwen').unlink()
            self.job(B).write_text(str(os.getpid()))  # Same endpoint but owned by a different process.
            self.assertTrue(self.assert_command('switch-sleeping', A, code=1).startswith('switch '))
            self.job(B).write_text(str(worker.pid))
            argv = self.home / 'job-argv' / (PREFIX + B)
            argv.write_text('\n'.join(arg for arg in argv.read_text().splitlines()
                                      if not arg.startswith('ROSTER_IDLE_SWITCH_TOKEN=')) + '\n')
            self.assertTrue(self.assert_command('switch-sleeping', A, code=1).startswith('switch '))
            self.assertFalse(gate.poll())
            self.assertEqual(self.job(B).read_text(), str(worker.pid))
            self.assertFalse(self.job(A).exists())
            self.assertNotIn('remove ', self.events.read_text())

    def test_sleeping_switch_preserves_replaced_registration(self):
        with self.tracked_http_peer() as (worker, gate, port), ThreadPoolExecutor(1) as pool:
            result = pool.submit(self.assert_command, 'switch-sleeping', A, code=1)
            self.assertTrue(gate.poll(4))
            gate.recv()
            # The old generation can reply 200, but a new PID-less registration
            # at the same port must not be removed under that authority.
            argv = self.home / 'job-argv' / (PREFIX + B)
            argv.write_text('\n'.join(f'ROSTER_IDLE_SWITCH_TOKEN={uuid.uuid4()}' if arg.startswith('ROSTER_IDLE_SWITCH_TOKEN=')
                                      else arg for arg in argv.read_text().splitlines()) + '\n')
            self.job(B).write_text('-')
            gate.send(200)
            worker.join(2)
            self.assertTrue(result.result().startswith('switch '))
            self.assertEqual(self.job(B).read_text(), '-')
            self.assertNotIn('remove ', self.events.read_text())
            self.assertFalse(self.job(A).exists())

    def test_sleeping_switch_drains_then_readmits_without_reusing_route(self):
        with self.tracked_http_peer() as (worker, gate, port), ThreadPoolExecutor(1) as pool:
            self.events.write_text('')
            result = pool.submit(self.assert_command, 'switch-sleeping', A)
            self.assertTrue(gate.poll(4))
            gate.recv()
            # Release the port in the fixture's listener table, just as a
            # committed worker does. The target must still avoid that address.
            self.home.joinpath('stolen').write_text('')
            gate.send(200)
            worker.join(2)
            self.assertEqual(worker.exitcode, 0)
            self.job(B).write_text('-')
            self.assertIn('submitted', result.result())
            self.assertEqual(list(self.jobs.iterdir()), [self.job(A)])
            self.assertEqual(self.submitted_port(A), str(port + 1))
            self.assertEqual(self.events.read_text().splitlines(), [
                f'admit {A}', 'remove ' + PREFIX + B, f'admit {A}', 'submit ' + PREFIX + A])

    def test_sleeping_switch_respects_post_shutdown_memory_warning(self):
        with self.tracked_http_peer() as (worker, gate, port), ThreadPoolExecutor(1) as pool:
            warning = 'start-anyway live memory decreased'
            result = pool.submit(self.assert_command, 'switch-sleeping', A, code=1, ALONE_DECISION=warning)
            self.assertTrue(gate.poll(4))
            gate.recv()
            gate.send(200)
            worker.join(2)
            self.assertEqual(worker.exitcode, 0)
            self.job(B).unlink()  # launchd already discarded this one-shot registration.
            output = result.result()
            self.assertTrue(output.startswith(warning), output)
            self.assertFalse(self.job(A).exists())
            self.assertNotIn('remove ', self.events.read_text())

    def test_sleeping_switch_starts_without_eviction_when_both_fit(self):
        with self.tracked_http_peer() as (worker, gate, port):
            self.assertIn('submitted', self.assert_command('switch-sleeping', A, DECISION='start fits together'))
            self.assertFalse(gate.poll())
            self.assertTrue(self.job(A).exists())
            self.assertEqual(self.job(B).read_text(), str(worker.pid))
            self.assertNotIn('remove ', self.events.read_text())

    def test_admission_gets_each_peer_reservation_with_the_process_launchd_reports(self):
        self.job(B).write_text(str(os.getpid()))
        self.assert_command('plan', A)
        admitted = self.home / 'last-admission'
        self.assertEqual(admitted.read_text().splitlines(), ['--admit', A, 'metal', '5120', f'5120:{os.getpid()}'])
        # The budget-only restart preflight never names a process.
        self.job(A).write_text('-')
        self.assertIn('submitted', self.assert_command('restart', A, DECISION='start fits together'))
        self.assertEqual((self.home / 'last-preflight').read_text().splitlines(), ['--preflight', A, '5120'])
        self.assertEqual(admitted.read_text().splitlines()[-1], f'5120:{os.getpid()}')
        # A registration without a process has nothing to credit.
        self.job(A).unlink()
        self.job(B).write_text('-')
        self.assert_command('plan', A)
        self.assertEqual(admitted.read_text().splitlines(), ['--admit', A, 'metal', '5120', '5120'])

    def test_start_anyway_consent_is_one_launch_only(self):
        self.job(B).write_text(str(os.getpid()))
        warning = 'start-anyway needs more live memory'
        self.assertEqual(self.assert_command('plan', A, DECISION=warning), warning)
        for verb in ('start', 'switch', 'switch-sleeping'):
            self.assertIn(warning, self.assert_command(verb, A, code=1, DECISION=warning))
        self.assertFalse(self.job(A).exists())
        self.assert_command('start-anyway', A, DECISION=warning)
        self.assertTrue(self.job(A).exists())
        self.assert_command('stop', A)
        self.assertIn(warning, self.assert_command('start', A, code=1, DECISION=warning))
        self.assertFalse(self.job(A).exists())
        self.assertEqual(self.job(B).read_text(), str(os.getpid()))
        self.assertNotIn('remove ' + PREFIX + B, self.events.read_text())

    def test_start_anyway_rechecks_and_never_converts_to_switch_or_trial(self):
        self.job(B).write_text(str(os.getpid()))
        self.assertTrue(self.assert_command('plan', A, DECISION='start-anyway low live memory').startswith('start-anyway '))
        for decision in ('blocked exceeds budget', 'switch stop other models'):
            with self.subTest(decision=decision):
                self.assertIn(decision, self.assert_command('start-anyway', A, code=1, DECISION=decision))
        self.assertEqual(list(self.jobs.iterdir()), [self.job(B)])
        self.assertNotIn('remove ', self.events.read_text())
        self.assertNotIn('submit ', self.events.read_text())
        self.job(B).unlink()
        coder = 'deepseek41-coder'
        self.assertIn('trial ', self.assert_command('start-anyway', coder, code=1, DECISION='trial separate consent'))
        self.assertFalse(self.job(coder).exists())

    def test_restart_serializes_with_start(self):
        self.job(A).write_text('-')
        with ThreadPoolExecutor(2) as pool:
            restart = pool.submit(self.run_ctl, 'restart', A)
            other = pool.submit(self.run_ctl, 'start', B)
            r, s = restart.result(), other.result()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(s.returncode, 1, s.stdout + s.stderr)
        self.assertIn('switch ', s.stdout)
        self.assertEqual(list(self.jobs.iterdir()), [self.job(A)])
        events = [line for line in self.events.read_text().splitlines() if not line.startswith('admit ' + B)]
        self.assertEqual(events, [f'check {A}', 'remove ' + PREFIX + A, 'admit ' + A, 'submit ' + PREFIX + A])

    def test_restart_waits_for_released_memory_but_start_does_not(self):
        self.job(A).write_text('-')
        self.assertIn('submitted', self.assert_command('restart', A, SETTLE_AFTER='2'))
        events = self.events.read_text().splitlines()
        self.assertEqual(events[-5:], ['remove ' + PREFIX + A, 'admit ' + A, 'admit ' + A, 'admit ' + A, 'submit ' + PREFIX + A])
        self.assert_command('stop', A)
        (self.home / 'settle').unlink()
        self.assertIn('start-anyway', self.assert_command('start', A, code=1, SETTLE_AFTER='2'))
        self.assertEqual((self.home / 'settle').read_text(), '1\n')
        self.assertFalse(self.job(A).exists())
        self.job(A).write_text('-')
        (self.home / 'settle').unlink()
        self.assertIn('start-anyway', self.assert_command('restart', A, code=1, SETTLE_AFTER='99', SETTLE_LIVE='5'))
        self.assertEqual((self.home / 'settle').read_text(), '4\n')  # Three checks without progress.

    def test_restart_never_converts_to_switch_or_trial(self):
        self.job(A).write_text('-')
        self.job(B).write_text('-')
        self.assertIn('switch ', self.assert_command('restart', A, code=1))
        self.assertEqual(list(self.jobs.iterdir()), [self.job(B)])
        self.assertNotIn('remove ' + PREFIX + B, self.events.read_text())
        self.assert_command('stop', B)
        coder = 'deepseek41-coder'
        self.job(coder).write_text('-')
        self.assertIn('trial ', self.assert_command('restart', coder, code=1, DECISION='trial explicit consent'))
        self.assertFalse(self.job(coder).exists())
        self.assertNotIn('submit', self.events.read_text())

    def test_restart_preflight_preserves_registered_job(self):
        self.job(A).write_text(str(os.getpid()))
        self.assertIn('missing shard', self.assert_command('restart', A, code=1, REQUIRED_MEMBER=str(self.home / 'missing.gguf')))
        self.record(A).unlink()
        self.assertIn('record', self.assert_command('restart', A, code=1))
        os.mkfifo(self.record(A))
        self.assertIn('record', self.assert_command('restart', A, code=1))
        executable(self.helpers / 'llama-server', 'exit 1')
        self.job(B).write_text(str(os.getpid()))
        self.assertIn('could not load', self.assert_command('restart', B, code=1))
        self.assertEqual(self.job(B).read_text(), str(os.getpid()))
        (self.helpers / 'llama-server').unlink()
        self.assertIn('runtime', self.assert_command('restart', A, code=1))
        self.assertEqual(self.job(A).read_text(), str(os.getpid()))
        self.assertNotIn('remove', self.events.read_text())

    def test_orphan_discovery_stop_and_snapshot_failure(self):
        self.record(A).unlink()
        self.job(A).write_text('-')
        self.job(B).write_text(str(os.getpid()))
        self.job('qwen').write_text('-')
        self.assertEqual(set(self.assert_command('registered').splitlines()), {A, B})
        self.assertEqual(self.assert_command('endpoint', A, BAD_PORT='1'), '0 unknown (cannot verify endpoint)')
        self.assert_command('stop', A, BAD_PORT='1')
        self.assertEqual(self.assert_command('registered'), B)
        self.assert_command('registered', code=1, BAD_LIST='1')
        self.assertIn('Cannot inspect', self.assert_command('stop', B, code=1, BAD_LIST='1'))
        self.assertTrue(self.job(B).is_file())

    def test_dead_registration_relaunch_and_foreign_listener(self):
        self.job(A).write_text('-')
        self.assert_command('start', A)
        self.assertEqual(self.events.read_text().splitlines(), [
            'admit ' + A, 'remove ' + PREFIX + A, 'admit ' + A, 'submit ' + PREFIX + A])
        default = self.submitted_port(A)
        self.assertEqual(default, '8091')
        self.assert_command('restart', A, OCCUPIED=default)
        fallback = self.submitted_port(A)
        self.assertEqual(fallback, '8092')
        self.assert_command('stop', A)
        self.assert_command('start', A)
        self.assertEqual(self.submitted_port(A), default)
        self.assert_command('restart', A, OCCUPIED=f'{default} {fallback}')
        self.assertEqual(self.submitted_port(A), '8093')
        self.assertFalse((self.control / 'ports' / A).exists())

    def test_confirmed_restart_port_and_automatic_recovery(self):
        pref = self.control / 'ports' / A
        self.assertNotEqual(self.run_ctl('restart-port', A, '43210').returncode, 0)
        self.assertFalse(pref.exists())
        self.assert_command('set-port', A, '43210')
        self.assertEqual(pref.read_bytes(), b'43210\n')
        conflict = self.assert_command('start', A, code=1, OCCUPIED='43210')
        self.assertIn('Port 43210 is already in use', conflict)
        self.assertFalse(self.job(A).exists())
        self.assertEqual(pref.read_bytes(), b'43210\n')
        self.assert_command('start', A)
        self.assertEqual(self.submitted_port(A), '43210')
        self.assertNotEqual(self.run_ctl('set-port', A, '43211').returncode, 0)
        self.assertEqual(pref.read_bytes(), b'43210\n')
        for invalid in ('65536', 'not-a-port'):
            self.assertNotEqual(self.run_ctl('restart-port', A, invalid).returncode, 0)
        self.assertNotIn('remove ', self.events.read_text())
        self.assert_command('restart-port', A, '43211')
        self.assertEqual(self.submitted_port(A), '43211')
        self.assertEqual(pref.read_bytes(), b'43211\n')
        self.assert_command('restart-port', A, 'auto', OCCUPIED='43211')
        self.assertNotEqual(self.submitted_port(A), '43211')
        self.assertFalse(pref.exists())

    def test_port_preflight_preserves_job_and_unrelated_listener(self):
        self.assert_command('start', A)
        old_port = self.submitted_port(A)
        events = self.events.read_text()
        # A different PID, not a job managed by our private launchctl.
        with socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            listener.listen()
            port = str(listener.getsockname()[1])
            with subprocess.Popen([sys.executable, '-c',
                                   'import socket,sys; s=socket.socket(fileno=int(sys.argv[1])); '
                                   'c,_=s.accept(); c.sendall(b"alive"); c.close()', str(listener.fileno())],
                                  pass_fds=(listener.fileno(),)) as owner:
                listener.close()
                try:
                    for verb, model in [('restart-port', A), ('set-port', B)]:
                        probe = {'EMPTY_NETSTAT': '1'} if verb == 'set-port' else {'REAL_NETSTAT': '1'}
                        result = self.run_ctl(verb, model, port, **probe)
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn(f'Port {port} is already in use', result.stdout)
                        self.assertFalse((self.control / 'ports' / model).exists())
                    with socket.create_connection(('127.0.0.1', int(port)), timeout=2) as client:
                        self.assertEqual(client.makefile('rb').read(), b'alive')
                finally:
                    owner.terminate()
        self.assertEqual(self.submitted_port(A), old_port)
        self.assertNotIn('remove ', self.events.read_text()[len(events):])

    def test_invalid_custom_port_and_unverifiable_availability(self):
        pref = self.control / 'ports' / A
        for valid in ('1024', '65535'):
            self.assert_command('set-port', A, valid)
            self.assertEqual(pref.read_text(), valid + '\n')
        for invalid in ('', '0', '1023', '65536', '-1', '+1234', '1e4', '10 24', '9' * 40):
            with self.subTest(invalid=invalid):
                self.assertNotEqual(self.run_ctl('set-port', A, invalid).returncode, 0)
                self.assertEqual(pref.read_text(), '65535\n')
        self.assertNotEqual(self.run_ctl('set-port', A, '1234', BAD_NETSTAT='1').returncode, 0)
        self.assertEqual(pref.read_text(), '65535\n')
        self.assert_command('set-port', A, 'auto')
        self.assertFalse(pref.exists())

    def test_registered_loading_job_reserves_its_custom_port(self):
        self.assert_command('set-port', B, '23456')
        self.assert_command('start', B)
        self.assertEqual(self.submitted_port(B), '23456')
        self.assertIn('Port 23456 is already in use', self.assert_command('set-port', A, '23456', code=1))
        self.assertFalse((self.control / 'ports' / A).exists())
        self.assertEqual(list(self.jobs.iterdir()), [self.job(B)])

    def test_unmeasured_legacy_registration_blocks_without_eviction(self):
        self.job(B).write_text('-')
        (self.home / 'job-argv' / (PREFIX + B)).write_text('/old/llama-server\n--port\n9000\n')
        for verb in ('start', 'switch', 'switch-sleeping', 'start-anyway'):
            self.assertIn('Cannot verify the memory reserved', self.assert_command(verb, A, code=1))
        self.assertTrue(self.job(B).exists())
        self.assertFalse(self.job(A).exists())

    def test_model_settings_preview_and_sampling_defaults(self):
        weights = self.home / 'Models/Hub/Qwen4-Q4_K_M.gguf'
        self.record(A).write_text(json.dumps({'path': str(weights)}))
        manifest = self.assert_command('next-profile', A).splitlines()
        self.assertEqual(manifest, ['5120 metal 65536 1 f16 none none', str(weights), '-', '-'])
        self.assertFalse(self.job(A).exists())
        self.assert_command('start', A)
        argv = self.home / 'job-argv' / (PREFIX + A)
        self.assertNotIn('--temp', argv.read_text().splitlines())
        publisher = '0.48 0.85 0.01 1.02'
        self.assert_command('restart', A, PUBLISHER=publisher)
        args = argv.read_text().splitlines()
        self.assertEqual([args[args.index(flag) + 1] for flag in ('--temp', '--top-p', '--min-p', '--repeat-penalty')], publisher.split())
        sampler = self.control / 'sampling' / A
        sampler.parent.mkdir()
        sampler.write_text('default\n')
        self.assert_command('restart', A, PUBLISHER=publisher)
        self.assertNotIn('--temp', argv.read_text().splitlines())
        sampler.write_text('0.75 0.90 0.02 1.15 custom\n')
        self.assert_command('restart', A, PUBLISHER=publisher)
        args = argv.read_text().splitlines()
        for flag, value in [('--temp', '0.75'), ('--top-p', '0.90'), ('--min-p', '0.02'), ('--repeat-penalty', '1.15')]:
            self.assertEqual(args[args.index(flag) + 1], value)

    def splash_runtime(self):
        # This private launchctl records argv without registering or executing a worker.
        weights = self.home / 'Models/Hub/Qwen4-35B-A3B-Uncensored-AD-IQ4_XS-00001-of-00002.gguf'
        worker = self.helpers / 'splash-worker'
        executable(worker, '[ "$#" = 1 ] && [ "$1" = --version ]')
        executable(self.helpers / 'model-admission', '''
case "$1" in
  --profile|--preflight)
    printf '%s splash %s %s\\n%s\\n%s\\n%s\\n%s\\n' "${CHARGE:-25600}" "${CTX:-4096}" "${FIELDS:-2 bf16 none none}" \
        "$WEIGHTS" "${DRAFT:--}" "${PROJECTOR:--}" "${PACKAGE:-$WEIGHTS.splash}";;
  --verify-splash-runtime) [ -z "$DAMAGED" ] || { echo 'blocked untrusted helper'; exit 1; }; echo ok;;
  --admit)
    printf '%s\\n' "$@" > "$HOME/last-admission"
    if [ "$3" = splash-rotation ]; then echo "${ROTATION:-start fits}"
    elif [ -n "$LIVE_MIB" ] && [ "$4" -gt "$LIVE_MIB" ]; then echo 'start-anyway insufficient'
    else echo "${COMPACT:-start fits}"; fi;;
  *) exit 1;;
esac''')
        self.env.update(WEIGHTS=str(weights), IDLE_MINUTES='5')
        return weights, worker

    def test_splash_rotation_admission_and_compact_restart(self):
        self.splash_runtime()
        profile = dict(CTX='65536', CHARGE='36864', FIELDS='8 bf16 none none')
        self.assertIn('slots=8', self.assert_command('plan-library-kv', A, **profile).splitlines())
        self.assertIn('slots=2', self.assert_command('plan-library-kv', A, ROTATION='compact', **profile).splitlines())
        # No switch or swap consent for the optional larger profile. A shortage
        # even after falling back still requires the ordinary confirmation.
        self.assertIn('start-anyway', self.assert_command('start', A, code=1, ROTATION='compact',
                                                         COMPACT='start-anyway insufficient', **profile))
        self.assertFalse(self.job(A).exists())
        self.assert_command('start', A, **profile)
        submitted = self.home / 'job-argv' / (PREFIX + A)
        for slots, mib in [(8, 36864), (2, 27648)]:
            if slots == 2:
                self.assert_command('restart', A, ROTATION='compact', **profile)
            args = submitted.read_text().splitlines()
            self.assertEqual(args[1], f'ROSTER_RESERVATION_MIB={mib}')
            self.assertEqual(args[args.index('--parallel') + 1], str(slots))
            self.assertEqual(self.assert_command('inspect-library', A).split(maxsplit=6)[3:5], ['65536', 'splash'])
            mode = 'splash-rotation' if slots == 8 else 'splash'
            self.assertEqual((self.home / 'last-admission').read_text().splitlines(), ['--admit', A, mode, str(mib)])

    def test_splash_vision_requires_packaged_projector_and_capacity(self):
        weights, _ = self.splash_runtime()
        projector = str(weights) + '.splash/vision/mmproj.gguf'
        profile = dict(CTX='65536', FIELDS='8 bf16 none none')
        charge = str(splash_reservation_mib(65536, 8) + 3072)
        self.assert_command('start', A, code=1, CHARGE=charge, PROJECTOR=str(weights), **profile)
        self.assert_command('start', A, code=1, CHARGE=str(int(charge) - 1), PROJECTOR=projector, **profile)
        self.assertFalse(self.job(A).exists())
        self.assertIn('vision=1', self.assert_command('plan-library-kv', A, CHARGE=charge, PROJECTOR=projector, **profile))
        self.assert_command('start', A, ROTATION='compact', CHARGE=charge, PROJECTOR=projector, **profile)
        args = (self.home / 'job-argv' / (PREFIX + A)).read_text().splitlines()
        self.assertEqual(args[1], f'ROSTER_RESERVATION_MIB={splash_reservation_mib(65536, 2) + 3072}')
        self.assertEqual(args[args.index('--mmproj') + 1], projector)
        self.assertIn('vision=1', self.assert_command('inspect-library-kv', A))
        self.assert_command('stop', A)
        text_mib = splash_reservation_mib(65536, 2)
        for path, live in [('off', 65536), (projector, text_mib)]:
            self.assert_command('start', A, ROTATION='compact', CHARGE=str(int(charge) - (3072 if path == 'off' else 0)),
                                PROJECTOR=path, LIVE_MIB=str(live), **profile)
            args = (self.home / 'job-argv' / (PREFIX + A)).read_text().splitlines()
            self.assertEqual(args[1], f'ROSTER_RESERVATION_MIB={text_mib}')
            self.assertNotIn('--mmproj', args)
            self.assertIn('vision=0', self.assert_command('inspect-library-kv', A))
            self.assert_command('stop', A)
        self.assertIn('start-anyway', self.assert_command('start', A, code=1, ROTATION='compact', CHARGE=charge,
                                                         PROJECTOR=projector, LIVE_MIB=str(text_mib - 1), **profile))
        self.assertIn('vision=1', self.assert_command('plan-library-kv', A, CHARGE=charge, PROJECTOR=projector, **profile))

    def test_splash_admits_only_supported_windows_and_applies_only_sampling(self):
        weights, worker = self.splash_runtime()
        for directory, value in [('parallel', '4'), ('ctx', '32768 q4'), ('spec', 'off'), ('draft', B),
                                 ('reasoning', '4096'), ('sampling', '0.6 0.9 0.0 1.0'), ('caps', 'vision')]:
            (self.control / directory).mkdir()
            (self.control / directory / A).write_text(value + '\n')
        for ctx, charge in SPLASH_RESERVATION_MIB.items():
            with self.subTest(ctx=ctx):
                profile = dict(CTX=str(ctx), CHARGE=str(charge))
                self.assertEqual(self.assert_command('plan-library', A, **profile), f'{ctx} splash start fits')
                self.assertEqual((self.home / 'last-admission').read_text().splitlines(), ['--admit', A, 'splash', str(charge)])
                self.assertEqual(self.assert_command('next-profile', A, **profile).splitlines(),
                                 [f'{charge} splash {ctx} 2 bf16 none none', str(weights), '-', '-', str(weights) + '.splash'])
                self.assertIn('Invalid response', self.assert_command('start', A, code=1, CTX=str(ctx), CHARGE=str(charge - 1)))
                # Each lane is charged: one lane may reserve less, four must reserve more.
                for lanes in (1, 4, 8):
                    fields = dict(CTX=str(ctx), FIELDS=f'{lanes} bf16 none none')
                    exact = splash_reservation_mib(ctx, lanes)
                    self.assertEqual(self.assert_command('plan-library', A, CHARGE=str(exact), **fields), f'{ctx} splash start fits')
                    self.assertIn('Invalid response', self.assert_command('start', A, code=1, CHARGE=str(exact - 1), **fields))
        unsafe_profiles = [dict(CTX=ctx, CHARGE='100000') for ctx in ('2048', '08192', '12288', '1048576')]
        unsafe_profiles += [dict(PACKAGE=str(self.home / 'foreign')), dict(FIELDS='3 bf16 none none'),
                            dict(FIELDS='1 q8 none none'), dict(FIELDS='1 bf16 none none mtp'),
                            dict(FIELDS='1 bf16 none 2:4096'), dict(PROJECTOR=str(weights)),
                            dict(FIELDS=f'1 bf16 {B} none draft-simple', DRAFT=str(weights)), dict(DAMAGED='1')]
        for unsafe in unsafe_profiles:
            with self.subTest(profile=unsafe):
                self.assert_command('start', A, code=1, **unsafe)
        self.assertFalse(self.job(A).exists())
        self.assert_command('start', A, CTX='524288', CHARGE='36864')
        submitted = self.home / 'job-argv' / (PREFIX + A)
        argv = submitted.read_text().splitlines()
        self.assertEqual(argv[:3], ['/usr/bin/env', 'ROSTER_RESERVATION_MIB=36864', 'ROSTER_DRAFT_ID=none'])
        self.assertEqual(argv[4:], [str(worker), '--model', str(weights), '--package', str(weights) + '.splash',
                                    '--alias', 'Qwen4-35B-A3B-Uncensored-AD', '--host', '127.0.0.1',
                                    '--port', '8091', '--ctx-size', '524288', '--parallel', '2', '--sleep-idle-seconds', '300',
                                    '--temp', '0.6', '--top-p', '0.9', '--min-p', '0.0', '--repeat-penalty', '1.0'])
        # The next profile is back to 4K, but discovery must report the submitted profile until restart.
        self.assertEqual(self.assert_command('inspect-library', A).split(maxsplit=6)[3:6], ['524288', 'splash', '-'])
        self.assertIn('Invalid response', self.assert_command('restart', A, code=1, CTX='524288', CHARGE='36863'))
        # A job registered before lanes existed has no --parallel; it keeps reading as its whole window.
        submitted.write_text(submitted.read_text().replace('--parallel\n2\n', ''))
        self.assertEqual(self.assert_command('inspect-library', A).split(maxsplit=6)[3:6], ['524288', 'splash', '-'])
        self.assertIn('untrusted helper', self.assert_command('restart', A, code=1, DAMAGED='1'))
        self.assertTrue(self.job(A).exists())
        self.assertNotIn('remove ', self.events.read_text())

    def test_queued_mlx_reports_submitted_window_without_llama_controls(self):
        weights = self.home / 'Models/Hub/Model-4bit'
        weights.mkdir()
        executable(self.helpers / 'mlx-worker', 'exit 1')
        executable(self.helpers / 'model-admission', '''
case "$1" in
  --profile|--preflight) printf '5120 mlx 32768 1 q8 none none\\n%s\\n-\\n-\\n' "$WEIGHTS";;
  --admit) echo 'start fits';;
  *) exit 1;;
esac''')
        marker = self.helpers.parent / 'Resources/llama-capabilities'
        marker.parent.mkdir()
        marker.touch()
        for directory, value in [('reasoning', 'off'), ('caps', 'tools'), ('sampling', '0.7 0.9 0.1 1.1')]:
            (self.control / directory).mkdir()
            (self.control / directory / A).write_text(value + '\n')
        self.assert_command('start', A, WEIGHTS=str(weights))
        argv = self.home / 'job-argv' / (PREFIX + A)
        args = argv.read_text().splitlines()
        self.assertNotIn('--reasoning-budget', args)
        self.assertNotIn('--capabilities', args)
        self.assertEqual(args[args.index('--temp') + 1], '0.7')
        # Older MLX registrations accepted these llama flags but ignored them.
        with argv.open('a') as stream:
            stream.write('--reasoning-budget\n0\n--parallel\n4\n')
        self.job(A).write_text(str(os.getpid()))
        self.assertEqual(self.assert_command('inspect-library', A).split(maxsplit=6)[3:],
                         ['32768', 'mlx', '-', 'queued/loading (see server.log)'])

    def test_forged_splash_preference_never_falls_back_to_llama(self):
        helper = self.production_helper()
        folder = self.home / 'Models/Hub'
        path = folder / 'Qwen4-35B-A3B-Uncensored-AD-IQ4_XS.gguf'
        path.write_bytes(profile_gguf('qwen4exp'))
        self.record(A).write_text(json.dumps(dict(path=str(path), sizes=[path.stat().st_size])))
        (self.control / 'backend').mkdir()
        (self.control / 'backend' / A).write_text('splash\n')
        env = dict(self.env, CFFIXED_USER_HOME=str(self.home))
        for verb in ['--profile', '--splash-available']:
            result = subprocess.run([helper, verb, A], capture_output=True, text=True, env=env, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue(result.stdout.startswith('blocked '), result.stdout)

    def test_admitted_pool_draft_projector_and_registered_reservation(self):
        helper = self.production_helper()
        self.env.update(CFFIXED_USER_HOME=str(self.home), FILE_ADMISSION=str(helper))
        folder = self.home / 'Models/Hub'
        weights, draft, projector = [folder / name for name in ('Tiny model-Q4.gguf', 'draft.gguf', 'mmproj-Tiny model-F16.gguf')]
        weights.write_bytes(profile_gguf('qwen', 2))
        draft.write_bytes(profile_gguf('qwen', 1))
        projector.write_bytes(profile_gguf('clip'))
        target = 'hub-' + hashlib.sha256(os.fsencode(weights)).hexdigest()
        receipt = {'path': str(weights), 'sizes': [weights.stat().st_size]}

        def write_record():
            self.record(target).write_text(json.dumps(receipt))

        def setting(name, value):
            (self.control / name).mkdir(exist_ok=True)
            (self.control / name / target).write_text(value + '\n')

        def charge():
            result = subprocess.check_output([helper, '--profile', target], env=self.env, text=True)
            return int(result.split()[0])

        self.record(B).write_text(json.dumps(dict(path=str(draft), sizes=[draft.stat().st_size])))
        write_record()
        text_charge = charge()
        receipt.update(mmprojPath=str(projector), mmprojBytes=projector.stat().st_size)
        write_record()
        self.assertGreater(charge(), text_charge)
        setting('vision', 'off')
        self.assertEqual(charge(), text_charge)
        self.assertIn('vision=0', self.assert_command('plan-library-kv', target).splitlines())
        self.assertEqual(self.assert_command('next-profile', target).splitlines()[3], 'off')
        self.assert_command('start', target)
        self.assertNotIn('--mmproj', (self.home / 'job-argv' / (PREFIX + target)).read_text().splitlines())
        self.assert_command('stop', target)
        self.events.write_text('')
        (self.control / 'vision' / target).unlink()
        self.assertIn('vision=1', self.assert_command('plan-library-kv', target).splitlines())
        setting('draft', B)
        setting('ctx', '65536 q8')
        setting('parallel', '1')
        first_slot = charge()
        setting('parallel', '4')
        reserved = charge()
        # Additional 3 x 64K contexts: Q8 target and F16 draft. MiB rounding may differ by one.
        expected = 3 * 65536 * (8192 * 0.55 + 4096) / 2 ** 20
        self.assertAlmostEqual(reserved - first_slot, expected, delta=1)
        self.assertEqual(self.assert_command('plan-slot', target), '65536 start fits')
        self.assertEqual(self.assert_command('plan-slot', target, DECISION='blocked memory limit'), '65536 blocked memory limit')
        self.assertFalse(self.job(target).exists(), 'catalog discovery submitted a worker')
        self.assert_command('start', target, CHANGE_AFTER_ADMIT='1')
        self.assertIn('vision=1', self.assert_command('inspect-library-kv', target).splitlines())
        argv = (self.home / 'job-argv' / (PREFIX + target)).read_text().splitlines()
        for flag, value in [('--model', weights), ('--mmproj', projector), ('--model-draft', draft),
                            ('--spec-type', 'draft-simple'), ('--cache-type-v', 'q8_0'),
                            ('--ctx-size', 262144), ('--parallel', 4)]:
            self.assertEqual(argv[argv.index(flag) + 1], str(value))
        self.assertNotIn('--rope-scaling', argv)
        # The saved preferences changed during submission; the running slot
        # must still describe the actual 4-slot pool, not the new defaults.
        self.assertEqual(self.assert_command('inspect-library', target).split(maxsplit=4)[3], '65536')
        self.assert_command('plan', B)
        self.assertEqual((self.home / 'last-admission').read_text().splitlines()[-1], str(reserved))

        # All restart preflight failures must preserve the existing registration.
        setting('draft', B)
        original = draft.read_bytes()
        draft.write_bytes(original[:-1])
        self.assert_command('restart', target, code=1)

        draft.write_bytes(profile_gguf('qwen', 1, token=b'y'))
        self.assertIn('tokenizers', self.assert_command('restart', target, code=1))
        draft.write_bytes(original)
        setting('draft', 'qwen')  # A partial pinned starter cannot serve as a draft either.
        partial = self.home / 'Models/Qwen3.6-35B-A3B/Qwen3.6-35B-A3B-UD-Q4_K_M.gguf'
        partial.parent.mkdir()
        partial.write_bytes(original)
        self.assert_command('restart', target, code=1)

        (self.control / 'draft' / target).unlink()
        for rogue in (folder / 'mmproj-Other-F16.gguf', self.home / projector.name):
            rogue.write_bytes(projector.read_bytes())
            receipt['mmprojPath'] = str(rogue)
            write_record()
            self.assert_command('restart', target, code=1)

        receipt['mmprojPath'] = str(projector)
        write_record()
        linked = folder / 'other-link'
        os.link(projector, linked)
        self.assert_command('restart', target, code=1)

        self.assertTrue(self.job(target).exists())
        self.assertNotIn('remove ', self.events.read_text())

    def test_specialized_draft_architectures_emit_matching_spec_type(self):
        helper = self.production_helper()
        self.env.update(CFFIXED_USER_HOME=str(self.home), FILE_ADMISSION=str(helper))
        folder = self.home / 'Models/Hub'
        target_path = folder / 'Target-Q8.gguf'
        draft_path = folder / 'Renamed.gguf'
        target_path.write_bytes(profile_gguf('qwen4exp', 2, extra_uint32={
            'nextn_predict_layers': 1,
            'ssm.inner_size': 4096, 'ssm.state_size': 128, 'ssm.group_count': 16,
            'ssm.time_step_rank': 32, 'full_attention_interval': 4, 'hyper_connection.count': 4,
        }))
        target = 'hub-' + hashlib.sha256(os.fsencode(target_path)).hexdigest()
        draft_id = 'hub-' + hashlib.sha256(os.fsencode(draft_path)).hexdigest()
        self.record(target).write_text(json.dumps({'path': str(target_path), 'sizes': [target_path.stat().st_size]}))
        (self.control / 'draft').mkdir(exist_ok=True)
        (self.control / 'draft' / target).write_text(draft_id + '\n')

        def write_draft(data):
            draft_path.write_bytes(data)
            self.record(draft_id).write_text(json.dumps({'path': str(draft_path), 'sizes': [draft_path.stat().st_size]}))

        write_draft(profile_gguf('dflash', 1, extra_uint32={
            'conv_kernel_size': 2, 'selector_rank': 256, 'block_size': 8, 'conv_group_size': 16, 'selector_top_k': 8,
        }))
        plan = self.assert_command('plan-library-kv', draft_id)
        self.assertIn('draft=1', plan.splitlines())
        self.assertIn('plan=blocked ', plan)
        self.assertIn('draft=0', self.assert_command('plan-library-kv', target).splitlines())
        options = json.loads(self.assert_command('speculation-options', target, draft_id))
        self.assertIn(draft_id, options['drafts'])
        self.assert_command('start', target)
        argv = (self.home / 'job-argv' / (PREFIX + target)).read_text().splitlines()
        self.assertEqual(argv[argv.index('--spec-type') + 1], 'ngram-simple,draft-dflash2')
        self.assertEqual(argv[argv.index('--spec-draft-p-min') + 1], '0.4')
        self.assertEqual(argv[argv.index('--model-draft') + 1], str(draft_path))
        self.assertNotIn('--spec-draft-n-max', argv)
        m5_max = subprocess.check_output(['/usr/sbin/sysctl', '-n', 'machdep.cpu.brand_string'], text=True).strip() == 'Apple M5 Max'
        self.assertEqual('GGML_METAL_K512_MIN_ROWS=2' in argv, m5_max)
        self.assert_command('stop', target)

        (self.control / 'draft' / target).unlink()
        self.assert_command('start', target)
        argv = (self.home / 'job-argv' / (PREFIX + target)).read_text().splitlines()
        self.assertEqual(argv[argv.index('--spec-type') + 1], 'draft-mtp,ngram-simple')
        self.assertEqual(argv[argv.index('--spec-draft-n-max') + 1], '2')
        self.assertEqual('GGML_METAL_K512_MIN_ROWS=2' in argv, m5_max)
        self.assert_command('stop', target)
        (self.control / 'draft' / target).write_text(draft_id + '\n')

        (self.control / 'spec').mkdir(exist_ok=True)
        (self.control / 'spec' / target).write_text('dflash2-code\n')
        self.assert_command('start', target)
        argv = (self.home / 'job-argv' / (PREFIX + target)).read_text().splitlines()
        self.assertEqual(argv[argv.index('--spec-draft-n-max') + 1], '7')
        self.assertEqual(argv[argv.index('--spec-draft-p-min') + 1], '0.4')
        self.assertEqual('GGML_METAL_K512_MIN_ROWS=2' in argv, m5_max)
        self.assertEqual(argv[argv.index('--model-draft') + 1], str(draft_path))
        self.assert_command('stop', target)

        (self.control / 'spec' / target).write_text('dflash2-prob\n')
        self.assert_command('start', target)
        argv = (self.home / 'job-argv' / (PREFIX + target)).read_text().splitlines()
        self.assertEqual(argv[argv.index('--spec-type') + 1], 'ngram-simple,draft-dflash2')
        self.assertEqual(argv[argv.index('--spec-draft-sampling') + 1], 'probabilistic')
        self.assertNotIn('GGML_METAL_K512_MIN_ROWS=2', argv)
        self.assert_command('stop', target)

        (self.control / 'spec' / target).write_text('off\n')
        self.assert_command('start', target)
        argv = (self.home / 'job-argv' / (PREFIX + target)).read_text().splitlines()
        self.assertEqual(argv[argv.index('--spec-type') + 1], 'none')
        self.assert_command('stop', target)
        (self.control / 'spec' / target).unlink()

        write_draft(profile_gguf('dflash', 1))
        self.assert_command('start', target)
        argv = (self.home / 'job-argv' / (PREFIX + target)).read_text().splitlines()
        self.assertEqual(argv[argv.index('--spec-type') + 1], 'draft-dflash')
        self.assert_command('stop', target)

        write_draft(profile_gguf('dflash', 1, token=b'y', extra_uint32={'conv_kernel_size': 2}))
        self.assertIn('tokenizers', self.assert_command('start', target, code=1))

        write_draft(profile_gguf('clip'))
        self.assert_command('start', target, code=1)

    def test_extended_context_enables_yarn_rope_scaling(self):
        helper = self.production_helper()
        self.env.update(CFFIXED_USER_HOME=str(self.home), FILE_ADMISSION=str(helper))
        folder = self.home / 'Models/Hub'
        weights = folder / 'Long-Q4.gguf'
        weights.write_bytes(profile_gguf('qwen', 1, context_length=262144))
        target = 'hub-' + hashlib.sha256(os.fsencode(weights)).hexdigest()
        self.record(target).write_text(json.dumps({'path': str(weights), 'sizes': [weights.stat().st_size]}))

        def set_ctx(value):
            (self.control / 'ctx').mkdir(exist_ok=True)
            (self.control / 'ctx' / target).write_text(value + '\n')

        def start_and_argv():
            self.assert_command('start', target)
            argv = (self.home / 'job-argv' / (PREFIX + target)).read_text().splitlines()
            self.assert_command('stop', target)
            return argv

        set_ctx('262144')
        argv = start_and_argv()
        self.assertEqual(argv[argv.index('--ctx-size') + 1], '262144')
        self.assertEqual(argv[argv.index('--cache-reuse') + 1], '256')
        self.assertNotIn('--rope-scaling', argv)

        set_ctx('524288 q8')
        argv = start_and_argv()
        for flag, value in [('--ctx-size', '524288'), ('--cache-type-k', 'q8_0'), ('--cache-type-v', 'q8_0'),
                            ('--rope-scaling', 'yarn'), ('--rope-scale', '2'), ('--yarn-orig-ctx', '262144')]:
            self.assertEqual(argv[argv.index(flag) + 1], value)

        set_ctx('524288 q4')
        argv = start_and_argv()
        for flag, value in [('--ctx-size', '524288'), ('--cache-type-k', 'q4_0'), ('--cache-type-v', 'q4_0'),
                            ('--rope-scaling', 'yarn'), ('--rope-scale', '2'), ('--yarn-orig-ctx', '262144')]:
            self.assertEqual(argv[argv.index(flag) + 1], value)

        set_ctx('1048576 q8')
        argv = start_and_argv()
        for flag, value in [('--ctx-size', '1048576'), ('--rope-scaling', 'yarn'),
                            ('--rope-scale', '4'), ('--yarn-orig-ctx', '262144')]:
            self.assertEqual(argv[argv.index(flag) + 1], value)

        short_weights = folder / 'Short-Q4.gguf'
        short_weights.write_bytes(profile_gguf('qwen', 1, context_length=131072))
        short_id = 'hub-' + hashlib.sha256(os.fsencode(short_weights)).hexdigest()
        self.record(short_id).write_text(json.dumps({'path': str(short_weights), 'sizes': [short_weights.stat().st_size]}))
        (self.control / 'ctx' / short_id).write_text('1048576 q8\n')
        self.assert_command('start', short_id)
        argv = (self.home / 'job-argv' / (PREFIX + short_id)).read_text().splitlines()
        for flag, value in [('--ctx-size', '524288'), ('--rope-scaling', 'yarn'),
                            ('--rope-scale', '4'), ('--yarn-orig-ctx', '131072')]:
            self.assertEqual(argv[argv.index(flag) + 1], value)

    def test_automatic_skips_reserved_port_before_worker_binds(self):
        default = '8091'
        self.assert_command('set-port', B, default)
        self.assert_command('start', B)
        self.assert_command('start', A, DECISION='start both fit')
        self.assertEqual(self.submitted_port(A), '8092')
        self.assertEqual(self.submitted_port(B), default)
        self.assertNotIn('remove ', self.events.read_text())

    def test_late_port_theft_retries_only_in_automatic_mode(self):
        default = '8091'
        self.assert_command('start', A, STEAL_ON_SUBMIT=default)
        self.assertNotEqual(self.submitted_port(A), default)
        events = self.events.read_text().splitlines()
        self.assertEqual(events.count('submit ' + PREFIX + A), 2)
        self.assertEqual(events.count('remove ' + PREFIX + A), 1)
        self.assert_command('stop', A)

        self.assert_command('set-port', B, '23456')
        error = self.assert_command('start', B, code=1, STEAL_ON_SUBMIT='23456')
        self.assertIn('Port 23456 is already in use', error)
        self.assertFalse(self.job(B).exists())
        self.assertEqual(self.events.read_text().splitlines().count('submit ' + PREFIX + B), 1)
        self.assertEqual((self.control / 'ports' / B).read_text(), '23456\n')

    def test_automatic_late_conflict_retries_are_bounded(self):
        result = self.run_ctl('start', A, STEAL_ON_SUBMIT='each')
        self.assertNotEqual(result.returncode, 0)
        attempts = (self.home / 'stolen').read_text().splitlines()
        self.assertEqual(len(attempts), 3)
        self.assertEqual(len(set(attempts)), len(attempts))
        self.assertIn(f'Port {attempts[-1]} is already in use', result.stdout)
        self.assertFalse(self.job(A).exists())

    def test_rejected_remove_rolls_back_its_own_intent(self):
        self.job(A).write_text(str(os.getpid()))
        self.assert_command('stop', A, code=1, FAIL_REMOVE='1')
        self.assertFalse(self.drain.exists())
        self.assertIn('Already registered', self.assert_command('start', A))

    def test_reused_pid_and_unverifiable_journal(self):
        pid = os.getpid()  # Current test process, deliberately never signalled.
        self.drain.write_text(f'{pid} 1 {PREFIX}{B}\n')
        self.assertTrue(self.assert_command('plan', A).startswith('start '))
        self.drain.write_text(f'{pid}\n')
        os.utime(self.drain, (1, 1))  # Legacy journal predating this process.
        self.assertTrue(self.assert_command('plan', A).startswith('start '))
        self.drain.write_text(f'{pid}\n')
        self.assertIn('still stopping', self.assert_command('start', A, code=1))
        self.drain.write_text('invalid\n')
        self.assertIn('Cannot verify', self.assert_command('start', A, code=1))
        self.assertEqual(self.drain.read_text(), 'invalid\n')
        self.assertEqual(list(self.jobs.iterdir()), [])

    def test_restart_waits_for_live_worker_exit_before_admission(self):
        with subprocess.Popen(['/bin/sleep', '30']) as worker:
            self.job(A).write_text(str(worker.pid))
            with subprocess.Popen([SCRIPT, 'restart', A], env={**self.env, 'NOTIFY_REMOVE': '1'},
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as controller:
                try:
                    self.assertTrue(select.select([controller.stderr], [], [], 4)[0], 'remove was not reached')
                    self.assertEqual(controller.stderr.readline(), b'unregistered\n')
                    self.assertEqual(self.events.read_text().splitlines(), ['check ' + A, 'remove ' + PREFIX + A])
                finally:
                    worker.terminate()
                    worker.wait(timeout=2)
                out, err = controller.communicate(timeout=4)
                self.assertEqual(controller.returncode, 0, (out, err))
        self.assertEqual(self.events.read_text().splitlines()[-2:], ['admit ' + A, 'submit ' + PREFIX + A])

    def test_deepseek_direct_entry_and_managed_worker(self):
        worker = SCRIPT.parent / 'deepseek/run.sh'
        direct = subprocess.run([worker], env={**self.env, 'DECISION': 'blocked not installed'},
                                capture_output=True, text=True, timeout=4)
        self.assertEqual(direct.returncode, 1)
        self.assertIn('blocked not installed', direct.stdout)
        capfile = self.control / 'caps/deepseek'
        capfile.parent.mkdir()
        capfile.write_text('tools')
        marker = self.helpers.parent / 'Resources/llama-capabilities'
        marker.parent.mkdir()
        marker.touch()
        self.assert_command('set-port', 'deepseek', '42345')
        self.assert_command('start', 'deepseek', IDLE_MINUTES='3')
        args = (self.home / 'argv').read_text().splitlines()
        self.assertEqual(args[args.index('--port') + 1], '42345')
        self.assertEqual(self.assert_command('endpoint', 'deepseek'), '42345 not running (check log)')
        args = args[args.index('--') + 1:]
        worker_index = args.index('/bin/sh')
        self.assertEqual(args[worker_index + 1:worker_index + 3], [str(worker), '--worker'])
        self.assertEqual(args[-2:], ['--capabilities', 'tools'])
        runner = self.helpers / 'llama-server'
        executable(runner, 'printf "%s\\n" "$@" > "$HOME/deepseek-argv"')
        self.job('deepseek-flash').unlink()
        lost = subprocess.run(args, env=self.env, timeout=3, capture_output=True)
        self.assertNotEqual(lost.returncode, 0)
        self.assertFalse(self.job('deepseek-flash').exists())
        # Register only the worker about to exec, never a real launchd job.
        registered = ['/bin/sh', '-c', 'echo $$ > "$HOME/jobs/local.roster.deepseek-flash"; exec "$@"', '_', *args]
        missing = subprocess.run(registered, env=self.env, timeout=3, capture_output=True)
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn(b'Missing DeepSeek shard', missing.stderr)
        shards = self.home / 'Models/DeepSeek-V4-Flash-0731/UD-IQ2_M'
        shards.mkdir(parents=True)
        for number in range(1, 4):
            (shards / f'DeepSeek-V4-Flash-0731-UD-IQ2_M-{number:05d}-of-00003.gguf').write_bytes(b'x')
        subprocess.run(registered, env=self.env, timeout=3, capture_output=True, check=True)
        server_args = (self.home / 'deepseek-argv').read_text().splitlines()
        self.assertEqual(server_args[-2:], ['--capabilities', 'tools'])
        self.assertEqual(server_args.count('--sleep-idle-seconds'), 1)
        self.assertEqual(server_args[server_args.index('--sleep-idle-seconds') + 1], '180')
        self.assertEqual(server_args.count('--port'), 1)
        self.assertEqual(server_args[server_args.index('--port') + 1], '42345')

    def test_interruption_after_unregister_retains_exact_worker_reservation(self):
        worker = subprocess.Popen(['/bin/sleep', '30'])
        try:
            self.job(A).write_text(str(worker.pid))
            with subprocess.Popen([SCRIPT, 'stop', A], env={**self.env, 'INTERRUPT': '1'},
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True) as controller:
                try:
                    self.assertTrue(select.select([controller.stderr], [], [], 4)[0], 'remove was not reached')
                    self.assertEqual(controller.stderr.readline(), b'unregistered\n')
                    self.assertEqual(self.drain.read_text().split()[::2], [str(worker.pid), PREFIX + A])
                finally:
                    # Only our private controller/fixture group, never a launchd job.
                    if controller.poll() is None:
                        os.killpg(controller.pid, signal.SIGKILL)
                    controller.wait(timeout=2)
            self.assert_command('start', B, code=1)
            self.assertIsNone(worker.poll())
        finally:
            worker.terminate()
            worker.wait(timeout=2)
        self.assert_command('restart', A)
        self.assertFalse(self.drain.exists())
        self.assertEqual(list(self.jobs.iterdir()), [self.job(A)])

    def test_capabilities_require_matching_bundled_runtime_marker(self):
        capfile = self.control / 'caps' / A
        capfile.parent.mkdir()
        capfile.write_text('tools')
        self.assert_command('start', A)
        argv = self.home / 'argv'
        self.assertNotIn('--capabilities', argv.read_text().splitlines())
        marker = self.helpers.parent / 'Resources/llama-capabilities'
        marker.parent.mkdir()
        marker.touch()
        self.assert_command('restart', A)
        self.assertEqual(argv.read_text().splitlines()[-2:], ['--capabilities', 'tools'])

    def test_reasoning_budget_and_q8_kv_flags(self):
        rdir = self.control / 'reasoning'
        rdir.mkdir()
        rfile = rdir / A
        rfile.write_text('4096\n')
        capfile = self.control / 'caps' / A
        capfile.parent.mkdir()
        capfile.write_text('tools')
        marker = self.helpers.parent / 'Resources/llama-capabilities'
        marker.parent.mkdir()
        marker.touch()
        self.assert_command('start', A)
        args = (self.home / 'argv').read_text().splitlines()
        self.assertIn('--reasoning-budget', args)
        self.assertEqual(args[args.index('--reasoning-budget') + 1], '4096')
        self.assertEqual(args[-2:], ['--capabilities', 'tools'])

        rfile.write_text('off\n')
        self.assertEqual(self.assert_command('inspect-library', A).split(maxsplit=6)[5], '4096')
        self.assert_command('restart', A)
        args = (self.home / 'argv').read_text().splitlines()
        self.assertEqual(args[args.index('--reasoning-budget') + 1], '0')

        rfile.write_text('unlimited\n')
        self.assertEqual(self.assert_command('inspect-library', A).split(maxsplit=6)[5], '0')
        self.assert_command('restart', A)
        args = (self.home / 'argv').read_text().splitlines()
        self.assertEqual(args[args.index('--reasoning-budget') + 1], '-1')
        rfile.unlink()
        self.assertEqual(self.assert_command('inspect-library', A).split(maxsplit=6)[5], '-1')

        # Symlinked reasoning file must be ignored
        decoy = self.home / 'decoy-reasoning'
        decoy.write_text('off\n')
        rfile.symlink_to(decoy)
        self.assert_command('restart', A)
        args = (self.home / 'argv').read_text().splitlines()
        self.assertNotIn('--reasoning-budget', args)
        self.assertEqual(self.assert_command('inspect-library', A).split(maxsplit=6)[5], 'default')

        # Never enable a manual slot-file API or pass an unsupported runtime flag.
        scdir = self.control / 'slotcache'
        scdir.mkdir()
        (scdir / A).write_text('on\n')
        self.assert_command('restart', A)
        self.assertNotIn('--warm-slots-on-sleep', (self.home / 'argv').read_text().splitlines())
        (marker.parent / 'llama-idle-cache').touch()
        self.assert_command('restart', A)
        args = (self.home / 'argv').read_text().splitlines()
        self.assertIn('--warm-slots-on-sleep', args)
        self.assertNotIn('--slot-save-path', args)
        self.assertEqual(args[-2:], ['--capabilities', 'tools'])

    def test_library_kv_contracts(self):
        def parse_kv(text):
            return dict(line.split('=', 1) for line in text.splitlines() if '=' in line)

        stopped = parse_kv(self.assert_command('inspect-library-kv', A))
        self.assertEqual(stopped['port'], '0')
        self.assertEqual(stopped['mode'], 'auto')
        self.assertEqual(stopped['state'], 'stopped')

        planned = parse_kv(self.assert_command('plan-library-kv', A))
        self.assertEqual(planned['backend'], 'metal')
        self.assertEqual(planned['plan'], 'start fits')

        self.assert_command('start', A)
        legacy = self.assert_command('inspect-library', A).split(maxsplit=6)
        running = parse_kv(self.assert_command('inspect-library-kv', A))
        self.assertEqual(running['worker'], legacy[0])
        self.assertEqual(running['port'], legacy[1])
        self.assertEqual(running['mode'], legacy[2])
        self.assertEqual(running['context'], legacy[3])
        self.assertEqual(running['backend'], legacy[4])
        self.assertEqual(running['budget'], legacy[5])
        self.assertEqual(running['state'], legacy[6])

    def test_persistent_folder_scan_and_launch(self):
        # Only memory policy and launchd are simulated. Use the production app
        # index and helper for every receipt, grant and weight preflight.
        helper = self.production_helper()
        repo = SCRIPT.parent.parent
        driver = self.home / 'folder-driver'
        subprocess.run(['/usr/bin/xcrun', 'swiftc', *source_list('app_library_sources'),
                        'tests/test_local_import.swift', '-o', driver], check=True, cwd=repo)
        self.env.update(CFFIXED_USER_HOME=str(self.home), FILE_ADMISSION=str(helper))
        (self.home / '.folder-test-home').touch()

        def fixture(*args):
            subprocess.run([driver, *args], env=self.env, check=True, timeout=5)

        def scan():
            fixture('--folders', 'scan')

        def model_id(path):
            return 'hub-' + hashlib.sha256(os.fsencode(path)).hexdigest()

        def preflight(model, expected):
            result = subprocess.run([helper, '--profile', model], env=self.env, capture_output=True, text=True, timeout=3)
            if expected is None:
                self.assertNotEqual(result.returncode, 0, (model, result.stdout))
            else:
                self.assertEqual(result.returncode, 0, (result.stdout, result.stderr))
                self.assertEqual(result.stdout.splitlines()[1], str(expected))

        def receipts():
            return {f.stem: f.read_bytes() for f in self.registry.glob('*.json')}

        def managed_weights():
            return {f for f in (self.home / 'Models').rglob('*') if f.suffix.lower() == '.gguf'}

        original_receipts, original_weights = receipts(), managed_weights()
        folder = self.home / 'Offline Models'
        nested = folder / 'two parts'
        nested.mkdir(parents=True)
        single = folder / "Small model's-Q4_K_M.GGUF"
        one, two = [nested / f'pair-{n:05d}-of-00002.gguf' for n in (1, 2)]
        fixture('--write-fixture', single)
        fixture('--write-fixture', one, '0')
        fixture('--write-fixture', two, '1')
        data, part2 = single.read_bytes(), two.read_bytes()
        sibling = self.home / 'Offline Models Other'
        sibling.mkdir()
        outside = sibling / 'outside.gguf'
        outside.write_bytes(data)
        (folder / 'linked.gguf').symlink_to(outside)
        (folder / 'linked directory').symlink_to(sibling, target_is_directory=True)
        os.link(outside, folder / 'hardlinked.gguf')
        (folder / 'mmproj-small.gguf').write_bytes(data)
        paired_projector = nested / 'mmproj-pair-F16.gguf'
        paired_projector.write_bytes(profile_gguf('clip'))
        os.mkfifo(folder / 'blocked.gguf')
        fixture('--folders', 'add', folder)
        scan()
        solo, pair = model_id(single), model_id(one)
        indexed = receipts()
        self.assertEqual(indexed.keys() - original_receipts.keys(), {solo[4:], pair[4:]})
        for model, entry, sizes in [(solo, single, [len(data)]), (pair, one, [one.stat().st_size, len(part2)])]:
            record = json.loads(indexed[model[4:]])
            self.assertEqual((record['path'], record['sourceRoot'], record['sizes']), (str(entry), str(folder), sizes))
            preflight(model, entry)
        self.assertEqual(json.loads(indexed[pair[4:]])['mmprojPath'], str(paired_projector))
        self.assertEqual(subprocess.check_output([helper, '--profile', pair], env=self.env, text=True).splitlines()[-1], str(paired_projector))
        extra_link = sibling / 'projector'
        os.link(paired_projector, extra_link)
        preflight(pair, None)
        extra_link.unlink()
        # Independent invocation: no reselection, extra rows or copied weights.
        scan()
        self.assertEqual(receipts(), indexed)
        self.assertEqual(managed_weights(), original_weights)
        self.assert_command('start', solo)
        argv = (self.home / 'argv').read_text().splitlines()
        self.assertEqual(argv[argv.index('--model') + 1], str(single))
        self.assertEqual(argv[argv.index('--port') + 1], '8091')
        self.assertEqual(argv[argv.index('--alias') + 1], "Small model's")
        self.assertNotIn('--mmproj', argv)  # An unrelated projector in a shared folder is never attached.

        # A receipt neither grants a folder nor selects an arbitrary path in it.
        # Test a sibling prefix after releasing its hard link so containment is
        # the only reason to reject this otherwise valid GGUF.
        (folder / 'hardlinked.gguf').unlink()
        for key, entry, root in [(model_id(outside), outside, str(folder)),
                                 (model_id(outside), outside, str(sibling)),
                                 (model_id(outside), outside, None),
                                 ('hub-feed1234', single, str(folder))]:
            record = dict(path=str(entry), sizes=[len(data)])
            if root is not None:
                record['sourceRoot'] = root
            self.record(key).write_text(json.dumps(record))
            preflight(key, None)
            self.record(key).unlink()

        # Replacing a granted root at the same path does not transfer its grant.
        moved = self.home / 'moved'
        folder.rename(moved)
        folder.mkdir()
        single.write_bytes(data)
        preflight(solo, None)
        single.unlink()
        folder.rmdir()
        folder.symlink_to(moved, target_is_directory=True)
        preflight(solo, None)
        folder.unlink()
        moved.rename(folder)
        preflight(solo, single)

        # A running job is not evicted for a stale file. Even same-size invalid
        # model metadata or a linked non-entry shard must fail before submission.
        self.assertIn(b'llama', data)
        single.write_bytes(data.replace(b'llama', b'llava'))
        preflight(solo, None)
        self.assert_command('restart', solo, code=1)
        self.assertTrue(self.job(solo).exists())
        self.assertNotIn('remove ', self.events.read_text())
        two.unlink()
        two.symlink_to(outside)
        preflight(pair, None)
        two.unlink()
        two.write_bytes(part2)
        os.link(two, sibling / 'also-part-two')
        preflight(pair, None)
        two.unlink()
        scan()
        self.assertEqual(receipts(), original_receipts)
        self.assert_command('stop', solo)

        # A valid replacement with a different size is re-indexed in place.
        single.write_bytes(data)
        later = nested / 'new.gguf'
        later.write_bytes(data)
        scan()
        preflight(solo, single)
        preflight(model_id(later), later)
        single.write_bytes(data + bytes(32))
        preflight(solo, None)
        scan()
        preflight(solo, single)
        saved = self.record(solo).read_bytes()
        fixture('--folders', 'remove', folder)
        self.assertEqual(receipts(), original_receipts)
        self.assertEqual((single.read_bytes(), later.read_bytes()), (data + bytes(32), data))
        self.record(solo).write_bytes(saved)  # Revocation also blocks a replayed receipt.
        preflight(solo, None)
        self.assert_command('start', solo, code=1)
        self.assertFalse(self.job(solo).exists())
        self.assertEqual(managed_weights(), original_weights)


class AdmissionContext(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory(dir=Path.home())
        cls.addClassCleanup(tmp.cleanup)
        cls.directory = Path(tmp.name).resolve()
        cls.helper = cls.directory / 'admission'
        compile_admission(cls.helper, '-DADMISSION_TEST')

    def profile(self, *, mask=None, kv=2, interval=None, heads=16, explicit_width=True):
        def string(value):
            encoded = value.encode()
            return struct.pack('<Q', len(encoded)) + encoded

        def uint(value):
            return struct.pack('<II', 4, value)

        def array(kind, values):
            return struct.pack('<IIQ', 9, kind, len(values)) + values

        fields = {
            'general.architecture': struct.pack('<I', 8) + string('qwen4exp'),
            'qwen4exp.block_count': uint(41),
            'qwen4exp.context_length': uint(65536),
            'qwen4exp.attention.head_count': uint(heads) if isinstance(heads, int) else array(0, heads),
            'qwen4exp.attention.head_count_kv': uint(kv) if isinstance(kv, int) else array(0, kv),
            'qwen4exp.attention.key_length': uint(256),
            'qwen4exp.attention.value_length': uint(256),
        }
        if not explicit_width:
            del fields['qwen4exp.attention.key_length'], fields['qwen4exp.attention.value_length']
            fields['qwen4exp.embedding_length'] = uint(4096)
        if mask is not None:
            fields['qwen4exp.attention.recurrent_layers'] = array(*mask)
        if interval is not None:
            fields['qwen4exp.full_attention_interval'] = uint(interval)
        path = self.directory / 'hybrid.gguf'
        path.write_bytes(struct.pack('<4sIQQ', b'GGUF', 3, 0, len(fields)) +
                         b''.join(string(key) + payload for key, payload in fields.items()))
        tokens, extra = subprocess.check_output([self.helper, '--context', path], text=True, timeout=3).split()
        return int(tokens), float(extra)

    def test_layerwise_heads_use_declared_or_unambiguous_cache_widths(self):
        mixed = bytes([16, 8] * 20 + [16])
        self.assertEqual(self.profile(heads=mixed), self.profile())
        self.assertEqual(self.profile(heads=bytes([16] * 41), explicit_width=False), self.profile())
        self.assertEqual(self.profile(heads=mixed, explicit_width=False), (8192, 0))

    def test_live_shortfall_respects_combined_budget_and_switch_precedence(self):
        def plan(live, candidate, active):
            return subprocess.check_output([self.helper, '128', '96', str(live), str(candidate), str(active)],
                                           text=True, timeout=3).strip()

        warning = plan(58.84, 69.3, 0)  # 48.6 GiB after the 10.24 GiB reserve.
        self.assertEqual(warning.split()[0], 'start-anyway')
        for estimate in ('69.3 GiB', '48.6 GiB', '96.0 GiB'):
            self.assertIn(estimate, warning)
        for live, candidate, active, verdict in [
            (100, 69.3, 0, 'start'),
            (58.84, 80, 16, 'start-anyway'),  # Exactly at the combined budget.
            (58.84, 80, 17, 'blocked'),
            (128, 97, 0, 'blocked'),
            (58.84, 60, 16, 'switch'),  # Both fit the budget, but release may help.
        ]:
            with self.subTest(live=live, candidate=candidate, active=active):
                self.assertEqual(plan(live, candidate, active).split()[0], verdict)

    def test_rotation_preserves_headroom_and_never_evicts_a_peer(self):
        for live, peer, pressure, expected in [
            (46.24, '0', [], 'start'), (46.23, '0', [], 'compact'),
            (110, '0', ['pressure'], 'compact'), (110, '61:61', [], 'compact'),
            (50, '16:15', [], 'start'), (50, '16:8', [], 'compact'),
        ]:
            with self.subTest(live=live, peer=peer, pressure=pressure):
                verdict = subprocess.check_output([self.helper, '128', '96', str(live), '36', peer,
                                                   'rotation', *pressure], text=True, timeout=3)
                self.assertEqual(verdict.split()[0], expected)

    def test_splash_borrows_headroom_only_for_a_lone_normal_pressure_launch(self):
        for live, need, active, pressure, expected in [
            (88.4, 88, 0, ['normal-splash'], 'start'),
            (88, 88, 0, ['normal-splash'], 'start'),
            (87.9, 88, 0, ['normal-splash'], 'start-anyway'),
            (88.4, 88, 0, [], 'start-anyway'),
            (90, 88, 1, ['normal-splash'], 'start-anyway'),
            (110, 97, 0, ['normal-splash'], 'blocked'),
        ]:
            with self.subTest(live=live, need=need, active=active, pressure=pressure):
                verdict = subprocess.check_output([self.helper, '128', '96', str(live), str(need),
                                                   str(active), *pressure], text=True, timeout=3)
                self.assertEqual(verdict.split()[0], expected)

    def test_registered_jobs_are_credited_only_the_memory_they_hold_wired(self):
        def plan(live, candidate, *jobs):
            return subprocess.check_output([self.helper, '128', '96', str(live), str(candidate), *jobs],
                                           text=True, timeout=3).strip()

        facts = '; model budget 96.0 GiB (Metal 96.0 GiB); live 76.4 GiB before 10.2 GiB headroom.'
        # Observed: a 36 GiB Splash job holding 22 GiB, 76.4 GiB live (66.2 after the reserve).
        self.assertEqual(plan(76.4, 36, '36:22'), 'start needs about 36.0 GiB; registered 36.0 GiB (22.0 GiB wired)' + facts)
        unknown = 'switch stopping other models may make room; needs about 36.0 GiB; registered 36.0 GiB' + facts
        self.assertEqual(plan(76.4, 36, '36'), unknown)
        self.assertEqual(plan(76.4, 36, '36:22', 'pressure'), unknown)
        for live, candidate, jobs, verdict in [
            (76.4, 36, ['36:0'], 'switch'),  # Admitted a moment ago: nothing allocated yet.
            (76.4, 36, ['36:0.3'], 'switch'),  # Asleep: it takes the reservation back on wake.
            (60.3, 36, ['36:22'], 'start'),  # 36 + 14 outstanding against 50.06 GiB.
            (60.2, 36, ['36:22'], 'switch'),
            (46.3, 36, ['36:99'], 'start'),  # Holding more than it reserved credits the reservation.
            (40, 36, ['36:99'], 'switch'),
            (72.1, 20, ['20:18', '20:0.2', '20'], 'start'),  # 20 + 2 + 19.8 + 20 against 61.86 GiB.
            (72, 20, ['20:18', '20:0.2', '20'], 'switch'),
            (72.1, 20, ['20:18', '20:0.2', '20', 'pressure'], 'switch'),
            (72.1, 20, ['20', '20', '20'], 'switch'),
            (90.3, 20, ['20', '20', '20'], 'start'),
            (120, 36, ['36:36', '36:36'], 'switch'),  # 108 GiB of reservations exceed the budget.
            (10, 80, ['36:36'], 'blocked'),
            (58.84, 80, ['16:16'], 'start-anyway'),  # Within the budget, but the candidate alone is short.
            (88, 88, ['1:1', 'normal-splash'], 'start-anyway'),  # A peer still ends the lone-Splash margin.
        ]:
            with self.subTest(live=live, candidate=candidate, jobs=jobs):
                self.assertEqual(plan(live, candidate, *jobs).split()[0], verdict)

    def test_job_reader_trusts_only_a_launchd_child_launched_with_the_reservation(self):
        # A stand-in job, not a model: an orphan adopted by launchd whose environment carries a
        # reservation, holding 32 MiB wired, with a child holding 16 MiB (as a Splash engine does).
        holder = '''
import ctypes, mmap, os, time
def hold(mib):
    size = mib << 20
    area = (ctypes.c_char * size).from_buffer(mmap.mmap(-1, size))
    if ctypes.CDLL(None).mlock(ctypes.byref(area), ctypes.c_size_t(size)): os._exit(1)
    return area
if os.fork(): os._exit(0)
reader, writer = os.pipe()
child = os.fork()
if not child:
    kept = hold(16); os.write(writer, b'x'); time.sleep(60); os._exit(0)
kept = hold(32); os.read(reader, 1)
while os.getppid() != 1: time.sleep(0.01)
print(os.getpid(), child, flush=True)
time.sleep(60)
'''
        launcher = subprocess.Popen([sys.executable, '-c', holder], stdout=subprocess.PIPE, text=True,
                                    env=dict(os.environ, ROSTER_RESERVATION_MIB='64'))
        self.addCleanup(launcher.stdout.close)
        job, child = map(int, launcher.stdout.readline().split())
        for pid in (job, child):
            self.addCleanup(lambda pid=pid: subprocess.run(['/bin/kill', '-9', str(pid)], capture_output=True))
        launcher.wait(5)

        def read(claim):
            rows = subprocess.check_output([self.helper, '--job-memory', claim], text=True, timeout=3).splitlines()
            return {int(pid): int(wired) for pid, footprint, wired in map(str.split, rows)}

        wired = read(f'64:{job}')
        self.assertEqual(list(wired), [job, child])
        for pid, mib in ((job, 32), (child, 16)):
            self.assertTrue(mib << 20 <= wired[pid] < mib + 8 << 20, wired)
        self.assertEqual(read(f'65:{job}'), {})  # Another registration's reservation.
        self.assertEqual(read(f'64:{child}'), {})  # Not the process launchd started.
        self.assertEqual(read(f'64:{os.getpid()}'), {})
        subprocess.run(['/bin/kill', '-9', str(job), str(child)], check=True)
        deadline = time.monotonic() + 5
        while read(f'64:{job}') and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertEqual(read(f'64:{job}'), {})  # The process is gone.

    def test_recurrent_mask_charges_only_full_attention_heads(self):
        mask = (7, bytes([1, 1, 1, 0] * 10 + [1]))
        # Default Q8 KV charges 0.55 * 64K - 8K tokens per head above the base estimate.
        self.assertEqual(self.profile(mask=mask, interval=2), (65536, 0.53125))  # 10 * 2 heads
        kv = bytes([1, 2, 3, 4] * 10 + [1])
        self.assertEqual(self.profile(mask=mask, kv=kv), (65536, 1.0625))  # 10 * 4 heads

    def test_no_mask_preserves_legacy_cache_accounting(self):
        self.assertEqual(self.profile(), (65536, 2.178125))  # all 41 blocks
        self.assertEqual(self.profile(interval=4), (65536, 0.53125))
        self.assertEqual(self.profile(kv=bytes([0, 0, 0, 3] * 10 + [0])), (65536, 0.796875))

    def test_invalid_recurrent_mask_keeps_base_context(self):
        for mask in [(7, bytes(40)), (7, bytes(40) + b'\x02'), (0, bytes(41))]:
            with self.subTest(mask=mask):
                self.assertEqual(self.profile(mask=mask), (8192, 0))


class InstalledFilePreflight(unittest.TestCase):
    """Exercise the production file reader, not the memory/launchd fixtures."""
    @classmethod
    def setUpClass(cls):
        # Darwin canonicalizes /private/var to /var. Keep the synthetic model
        # home on an ordinary path, like the production ~/Models directory.
        tmp = tempfile.TemporaryDirectory(dir=Path.home())
        cls.addClassCleanup(tmp.cleanup)
        cls.home = Path(tmp.name).resolve()  # No /var alias in registered GGUF paths.
        cls.helper = cls.home / 'admission'
        compile_admission(cls.helper)

    def test_mlx_profile_uses_validated_config_and_shards(self):
        home = self.home / 'mlx-home'
        model = home / 'Models/Hub/local-mlx'
        model.mkdir(parents=True)
        record = home / 'Models/LocalModels/installed/abcd1.json'
        record.parent.mkdir(parents=True)
        record.write_text(json.dumps({'path': str(model), 'backend': 'mlx', 'sizes': [17, 23]}))
        second = model / 'b.SAFETENSORS'
        second.write_bytes(bytes(23))
        (model / 'a.safetensors').write_bytes(bytes(17))
        config = {'model_type': 'test', 'text_config': {'max_position_embeddings': 16384,
                  'num_hidden_layers': 32, 'num_attention_heads': 16, 'num_key_value_heads': 4, 'hidden_size': 2048}}
        path = model / 'config.json'
        path.write_text(json.dumps(config))

        def profile():
            return subprocess.run([self.helper, '--profile', A], capture_output=True, text=True, timeout=3,
                                  env={**os.environ, 'CFFIXED_USER_HOME': str(home), 'HOME': str(home)})

        result = profile()
        self.assertEqual(result.returncode, 0, result.stdout)
        fields = result.stdout.splitlines()[0].split()
        self.assertEqual(fields[1:4], ['mlx', '16384', '1'])
        self.assertIn(fields[4], ['f16', 'q8'])
        dense_res = int(fields[0])

        ctx_dir = home / 'Models/LocalModels/ctx'
        ctx_dir.mkdir(parents=True, exist_ok=True)
        (ctx_dir / A).write_text('16384 q4\n')
        q4_fields = profile().stdout.splitlines()[0].split()
        self.assertEqual(q4_fields[1:5], ['mlx', '16384', '1', 'q4'])
        self.assertLessEqual(int(q4_fields[0]), dense_res)
        (ctx_dir / A).unlink()

        moe_config = {**config, 'text_config': {**config['text_config'], 'num_experts': 128, 'num_experts_per_tok': 8}}
        path.write_text(json.dumps(moe_config))
        moe_res = int(profile().stdout.splitlines()[0].split()[0])
        self.assertLess(moe_res, dense_res)
        path.write_text(json.dumps(config))

        gguf_dense = home / 'Models/Hub/dense-Q4.gguf'
        gguf_moe = home / 'Models/Hub/moe-Q4.gguf'
        gguf_dense.write_bytes(profile_gguf('qwen3moe', 2))
        gguf_moe.write_bytes(profile_gguf('qwen3moe', 2, expert_count=128, expert_used_count=8))
        for key, file in (('dense1', gguf_dense), ('moe1', gguf_moe)):
            (home / f'Models/LocalModels/installed/{key}.json').write_text(
                json.dumps({'path': str(file), 'sizes': [file.stat().st_size]}))
        d_res = int(subprocess.check_output([self.helper, '--profile', 'hub-dense1'], text=True,
                                            env={**os.environ, 'CFFIXED_USER_HOME': str(home), 'HOME': str(home)}).split()[0])
        m_res = int(subprocess.check_output([self.helper, '--profile', 'hub-moe1'], text=True,
                                            env={**os.environ, 'CFFIXED_USER_HOME': str(home), 'HOME': str(home)}).split()[0])
        self.assertLess(m_res, d_res)
        for bad in (True, 1.5, 1 << 65):
            with self.subTest(invalid_layer_count=bad):
                path.write_text(json.dumps({**config, 'text_config': {**config['text_config'], 'num_hidden_layers': bad}}))
                self.assertNotEqual(profile().returncode, 0)
        path.write_text(json.dumps(config))
        second.write_bytes(bytes(17))
        self.assertNotEqual(profile().returncode, 0)
        second.write_bytes(bytes(23))
        os.link(second, home / 'linked-weight')
        self.assertNotEqual(profile().returncode, 0)

    def test_split_and_damaged_records_without_machine_or_network(self):
        hub = self.home / 'Models/Hub'
        hub.mkdir(parents=True)
        record = self.home / 'Models/LocalModels/installed/abcd1.json'
        record.parent.mkdir(parents=True)
        first, second = [hub / f'm-{i:05d}-of-00002.gguf' for i in (1, 2)]
        data = struct.pack('<4sIQQ', b'GGUF', 3, 1, 0) + bytes(40)
        for member in (first, second):
            member.write_bytes(data)
        record.write_text(json.dumps({'path': str(first), 'sizes': [len(data)] * 2}))

        def check(*args):
            return subprocess.run([self.helper, *args], capture_output=True, text=True, timeout=3,
                                  env={**os.environ, 'CFFIXED_USER_HOME': str(self.home), 'HOME': str(self.home)})

        self.assertEqual(check('--profile', A).stdout.splitlines()[1], str(first))
        second.write_bytes(data[:-1])
        self.assertNotEqual(check('--profile', A).returncode, 0)
        second.unlink()
        self.assertNotEqual(check('--profile', A).returncode, 0)
        record.unlink()
        os.mkfifo(record)
        self.assertNotEqual(check('--profile', A).returncode, 0)


if __name__ == '__main__':
    unittest.main()
