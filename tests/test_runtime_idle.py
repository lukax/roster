"""Usage: python3 tests/test_runtime_idle.py /path/to/llama-server tiny.gguf"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import http.client
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import uuid


def exercise(server, weights, warm):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    token = str(uuid.uuid4())

    @contextmanager
    def response(path, body=None, headers=None):
        conn = http.client.HTTPConnection('127.0.0.1', port, timeout=10)
        try:
            conn.request('GET' if body is None else 'POST', path, body, headers or {})
            with conn.getresponse() as res:
                yield res
        finally:
            conn.close()

    def request(path, payload=None):
        with response(path, None if payload is None else json.dumps(payload),
                      {'Content-Type': 'application/json'}) as res:
            assert res.status == 200, (path, res.status, res.read())
            return json.load(res)

    def gate(key=token, body=b''):
        headers = {} if key is None else {'X-Roster-Idle-Token': key}
        with response('/roster/shutdown-if-sleeping', body, headers) as res:
            return res.status

    path = '/metrics?roster_slots=1'

    def wait_sleeping():
        end = time.monotonic() + 12
        while request(path):
            assert time.monotonic() < end, 'metrics prevented idle sleep'
            time.sleep(.15)
        assert request('/props')['is_sleeping'], 'metrics woke a sleeping model'

    def race_from_sleep(payload):
        body = json.dumps(payload).encode()
        headers = {'Content-Type': 'application/json'}
        # Keep an upload in the HTTP pool, but not yet admitted to inference. This
        # makes the post-commit rejection observable *before* the process exits.
        pending = http.client.HTTPConnection('127.0.0.1', port, timeout=10)
        try:
            pending.request('POST', '/completion', headers=dict(headers, Expect='100-continue',
                            **{'Content-Length': str(len(body))}))
            with pending.sock.makefile('rb') as interim:
                assert interim.readline().split()[:2] == [b'HTTP/1.1', b'100']
                while (line := interim.readline()) != b'\r\n':
                    assert line, 'unexpected EOF before upload'

            start = threading.Barrier(2, timeout=5)

            def direct_wake():
                start.wait()
                try:
                    with response('/completion', body, headers) as res:
                        if res.status == 200:
                            assert json.load(res)['tokens_predicted'] == payload['n_predict']
                        return res.status
                except (ConnectionRefusedError, ConnectionResetError, BrokenPipeError, http.client.RemoteDisconnected):
                    return None  # listener already closed; inference was not accepted

            with ThreadPoolExecutor(max_workers=1) as pool:
                wake = pool.submit(direct_wake)
                start.wait()
                committed = gate()
                status = wake.result()
            if committed == 200:
                assert status in (None, 503), ('shutdown raced past accepted inference', status)
            else:
                assert (committed, status) == (409, 200), (committed, status)
                wait_sleeping()
                assert gate() == 200
            pending.send(body)
            with pending.getresponse() as rejected:
                assert rejected.status == 503, ('new inference while stopping', rejected.status)
        finally:
            pending.close()

    with tempfile.TemporaryFile(mode='w+b') as log:
        args = [server, '-m', weights, '--host', '127.0.0.1', '--port', str(port), '-np', '2',
                '-c', '1024', '-ngl', '0', '--sleep-idle-seconds', '2', '--slots']
        env = os.environ.copy()
        if warm:
            args.append('--warm-slots-on-sleep')
            env['ROSTER_IDLE_SWITCH_TOKEN'] = token
        else:
            env.pop('ROSTER_IDLE_SWITCH_TOKEN', None)
        launched = time.monotonic()
        proc = subprocess.Popen(args, env=env, stdout=log, stderr=log)
        try:
            # On hosted runners a freshly built server has stayed silent for more than 30 s after its
            # first launch. Only startup gets this allowance; an exit still fails at once.
            end = launched + 180
            while True:
                try:
                    with response('/health') as res:
                        if res.status == 200 and json.load(res).get('status') == 'ok':
                            break
                except (ConnectionRefusedError, ConnectionResetError, http.client.RemoteDisconnected):
                    pass
                if proc.poll() is not None:
                    raise RuntimeError(f'worker exited with {proc.returncode} before becoming healthy')
                if time.monotonic() >= end:
                    raise RuntimeError('worker was not healthy within 180 s')
                time.sleep(.05)
            print(f'Worker healthy {time.monotonic() - launched:.1f} s after launch.')
            assert gate() == (409 if warm else 404), 'awake or untracked worker accepted shutdown'
            payload = {'prompt': 'Once upon a time there was a little cat. ' * 5,
                       'n_predict': 2, 'id_slot': 1, 'cache_prompt': True, 'ignore_eos': True}
            request('/completion', payload)
            slots = {s['id']: s for s in request(path)}
            assert set(slots) == {0, 1} and not any(s['is_processing'] for s in slots.values()), slots
            assert slots[0]['n_prompt_tokens'] == 0 < slots[1]['n_prompt_tokens'] <= slots[1]['n_ctx'], slots
            wait_sleeping()
            if not warm:
                assert gate() == 404 and request('/props')['is_sleeping']
                assert request('/completion', payload)['timings']['cache_n'] == 0
                return

            assert gate(None) == gate(str(uuid.uuid4())) == 403
            assert gate(body=b'x') == 400 and request('/props')['is_sleeping']
            # Direct streaming inference wins admission and runs to completion.
            stream = dict(payload, stream=True, n_predict=64)
            with response('/completion', json.dumps(stream), {'Content-Type': 'application/json'}) as res:
                assert res.status == 200
                events = (json.loads(line[6:]) for line in res if line.startswith(b'data: '))
                assert not next(events)['stop']
                assert gate() == 409
                final = next(event for event in events if event['stop'])
                assert final['tokens_predicted'] == 64 and final['timings']['cache_n'] > 0, final
            wait_sleeping()
            race_from_sleep(payload)
            assert proc.wait(timeout=10) == 0, 'committed shutdown must exit autonomously and cleanly'
        except BaseException:
            log.seek(0)
            print(log.read().decode(errors='replace')[-6000:], file=sys.stderr)
            raise
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()


if __name__ == '__main__':
    for enabled in (False, True):
        exercise(*sys.argv[1:], enabled)
    print('Verified passive polling, slot restoration, authenticated idle shutdown and direct inference races.')
