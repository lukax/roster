"""Optional real OpenCode consumer for test_local_model_router.py."""
import json
import os
from pathlib import Path
import subprocess
import tempfile


def check_opencode(executable, config, model):
    expected = {'roster/' + key for key in json.loads(config)['provider']['roster']['models']}
    selected = 'roster/' + model
    with tempfile.TemporaryDirectory(prefix='roster-opencode-') as home:
        root = Path(home)
        project = root / 'project'
        project.mkdir()
        # Install the exact text copied from Roster as the user's provider config.
        settings = root / 'config/opencode/opencode.json'
        settings.parent.mkdir(parents=True)
        settings.write_text(config, encoding='utf-8')
        (project / 'opencode.json').write_text(json.dumps({
            'enabled_providers': ['roster'], 'permission': 'deny', 'autoupdate': False,
        }), encoding='utf-8')
        env = {
            'PATH': os.defpath, 'HOME': home, 'XDG_CONFIG_HOME': str(root / 'config'),
            'XDG_DATA_HOME': str(root / 'data'), 'XDG_STATE_HOME': str(root / 'state'),
            'XDG_CACHE_HOME': str(root / 'cache'), 'OPENCODE_DISABLE_MODELS_FETCH': '1',
            'OPENCODE_DISABLE_AUTOUPDATE': '1',
        }

        def run(*args):
            result = subprocess.run([executable, *args], cwd=project, env=env, stdin=subprocess.DEVNULL,
                                    capture_output=True, text=True, timeout=30)
            if result.returncode:
                raise AssertionError(f'OpenCode {args[0]}: {result.stdout}\n{result.stderr}')
            return result.stdout

        models = run('models', 'roster').splitlines()
        assert expected.issubset(models), f'OpenCode did not discover {expected}: {models}'
        events = [json.loads(s) for s in run('run', '--model', selected, '--title', 'Roster smoke',
                                             '--format', 'json', 'Say hello.').splitlines() if s.strip()]
        text = ''.join(e['part']['text'] for e in events if e['type'] == 'text')
        assert text == 'Hello from Roster.' and not any(e['type'] == 'error' for e in events), events
        print(f'OpenCode listed {selected} and received its streamed reply.')
