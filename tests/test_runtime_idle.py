"""Usage: python3 tests/test_runtime_idle.py /path/to/llama-server tiny.gguf"""
import json
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request


def exercise(server, weights, warm):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    root = f'http://127.0.0.1:{port}'

    def request(path, payload=None):
        body = None if payload is None else json.dumps(payload).encode()
        req = urllib.request.Request(root + path, data=body, headers={'Content-Type': 'application/json'})
        with urllib.request.urlopen(req, timeout=5) as response:
            return json.load(response)

    with tempfile.TemporaryFile(mode='w+b') as log:
        args = [server, '-m', weights, '--host', '127.0.0.1', '--port', str(port), '-np', '2',
                '-c', '1024', '-ngl', '0', '--sleep-idle-seconds', '2', '--slots']
        proc = subprocess.Popen(args + (['--warm-slots-on-sleep'] if warm else []), stdout=log, stderr=log)
        try:
            end = time.monotonic() + 30
            while True:
                try:
                    if request('/health').get('status') == 'ok':
                        break
                except (OSError, urllib.error.URLError):
                    pass
                if proc.poll() is not None or time.monotonic() >= end:
                    raise RuntimeError('worker did not start')
                time.sleep(.05)
            payload = {'prompt': 'Once upon a time there was a little cat. ' * 5,
                       'n_predict': 2, 'id_slot': 1, 'cache_prompt': True}
            request('/completion', payload)
            path = '/metrics?roster_slots=1'
            slots = {s['id']: s for s in request(path)}
            assert set(slots) == {0, 1} and not any(s['is_processing'] for s in slots.values()), slots
            assert slots[0]['n_prompt_tokens'] == 0 < slots[1]['n_prompt_tokens'] <= slots[1]['n_ctx'], slots
            end = time.monotonic() + 12
            while request(path):
                assert time.monotonic() < end, 'metrics prevented idle sleep'
                time.sleep(.15)
            assert request(path) == [] and request('/props')['is_sleeping'], 'metrics woke a sleeping model'
            timings = request('/completion', payload)['timings']
            assert (timings['cache_n'] > 0) == warm, timings
        except BaseException:
            log.seek(0)
            print(log.read().decode(errors='replace')[-6000:], file=sys.stderr)
            raise
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


if __name__ == '__main__':
    for enabled in (False, True):
        exercise(*sys.argv[1:], enabled)
    print('Verified two-slot occupancy, passive polling, idle sleep and opt-in KV restoration.')
