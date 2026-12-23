"""macOS live smoke: python3 tests/test_cold_start_app.py /path/to/Roster.app tiny.gguf.

Run with spare memory. Uses a private HOME and unique launchd label; never approves
switches or stops any other model. The app bundle must already be built.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

from test_lifecycle import profile_gguf


def exercise(app, weights, denied_reason=None):
    with tempfile.TemporaryDirectory(prefix='roster-cold-', dir=Path.home()) as tmp:
        home = Path(tmp)
        registry = home / 'Models/LocalModels/installed'
        registry.mkdir(parents=True)
        model = home / 'Models/Hub' / weights.name
        model.parent.mkdir()
        shutil.copyfile(weights, model)
        key = hashlib.sha256(os.fsencode(model)).hexdigest()
        mid = 'hub-' + key
        label = 'local.roster.' + mid
        (registry / (key + '.json')).write_text(json.dumps({'name': model.stem, 'path': str(model), 'sizes': [model.stat().st_size]}))
        # Even an installed, cheap GGUF sidecar is not a default for coding clients.
        draft = model.with_name('renamed-helper.gguf')
        draft.write_bytes(profile_gguf('dflash2'))
        draft_key = hashlib.sha256(os.fsencode(draft)).hexdigest()
        (registry / (draft_key + '.json')).write_text(json.dumps({'path': str(draft), 'sizes': [draft.stat().st_size]}))
        with socket.socket() as reservation:
            reservation.bind(('127.0.0.1', 0))
            port = reservation.getsockname()[1]
        base = f'http://127.0.0.1:{port}/v1'
        # Do not supply an enabled flag: this verifies the default for a fresh profile.
        env = dict(os.environ, HOME=tmp, CFFIXED_USER_HOME=tmp, XDG_CONFIG_HOME=str(home / '.config'))
        binary = app / 'Contents/MacOS/LocalModels'
        proc = subprocess.Popen([binary, '-unifiedRouterPort', str(port), '-automaticallyCheckUpdates', 'NO',
                                 '-didCheckStarterModels', 'YES', '--after-update'], env=env)
        try:
            deadline = time.monotonic() + 60
            while True:
                try:
                    with urllib.request.urlopen(base + '/models', timeout=3) as response:
                        rows = json.load(response)['data']
                        assert not any(row['id'] == 'hub-' + draft_key for row in rows), 'Draft helper advertised as a server'
                        candidate = next((row for row in rows if row['id'] == mid), None)
                        if candidate and candidate.get('roster_status') == 'stopped':
                            break
                except OSError:
                    pass
                assert proc.poll() is None and time.monotonic() < deadline, 'Installed model not advertised'
                time.sleep(.25)
            assert subprocess.run(['launchctl', 'list', label], capture_output=True).returncode != 0, 'Browsing launched a worker'
            controller = app / 'Contents/Resources/scripts/models.sh'
            profile = subprocess.check_output([controller, 'next-profile', mid], env=env, text=True).splitlines()[0].split()
            assert candidate['meta']['n_ctx'] == int(profile[2]) // int(profile[3]), (candidate, profile)
            assert candidate.get('roster_start_plan'), candidate
            body = json.dumps({'model': mid, 'prompt': 'Once upon a time', 'max_tokens': 3}).encode()
            req = urllib.request.Request(base + '/completions', body, {'Content-Type': 'application/json'})
            try:
                with urllib.request.urlopen(req, timeout=180) as response:
                    reply = json.load(response)
            except urllib.error.HTTPError as error:
                if denied_reason:
                    assert error.code == 503 and denied_reason in json.load(error)['error']['message'], error
                    assert subprocess.run(['launchctl', 'list', label], capture_output=True).returncode != 0
                    print('Fresh-profile Roster listed a stopped GGUF and refused an unsafe launch.')
                    return
                raise RuntimeError(error.read().decode()) from error
            assert denied_reason is None, 'Admission allowed a launch expected to be denied'
            assert isinstance(reply['choices'][0]['text'], str) and reply['usage']['completion_tokens'] > 0, reply
            assert subprocess.run(['launchctl', 'list', label], capture_output=True).returncode == 0, 'No fixture worker'
            if out := os.environ.get('ROSTER_COLD_PANEL_OUTPUT'):
                worker = subprocess.check_output([controller, 'inspect', mid], env=env, text=True).split()
                assert int(worker[0]) > 0 and int(worker[1]) > 0, worker
                subprocess.run(['sh', 'tests/check-panel.sh', mid, worker[1], out], check=True,
                               env=dict(env, PANEL_TEST_APP=str(app), PANEL_TEST_DEFAULTS='1'))
            print('Fresh-profile Roster listed a stopped GGUF and served its first completion without a retry.')
        finally:
            proc.terminate()
            proc.wait(timeout=10)
            subprocess.run(['launchctl', 'remove', label], capture_output=True)


if __name__ == '__main__':
    exercise(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), *sys.argv[3:])
