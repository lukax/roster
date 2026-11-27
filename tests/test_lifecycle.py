"""Race actual controller scripts against a private registry that fits one model."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor


class Lifecycle(unittest.TestCase):
    def test_overlapping_start_and_confirmed_switch(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            helpers = home / 'Applications/Local Models.app/Contents/Helpers'
            helpers.mkdir(parents=True)
            bindir = home / 'bin'
            bindir.mkdir()
            for location, program in [
                (helpers / 'llama-server', 'exit 90'),
                (helpers / 'model-admission', 'if [ "$1" = --context ]; then echo 65536; elif [ "$#" = 1 ]; then sleep .15; echo "start fits"; else echo "switch one model fits"; fi'),
                (bindir / 'launchctl', '''if [ "$1" = list ] && [ "$#" = 2 ]; then
  k=${2##*hub-}; port=$((8091 + 0x${k%?} % 20000)); printf '"ProgramArguments" = (\\n"--port";\\n"%s";\\n);\\n' "$port"; exit 0
fi
case "$1" in
 list) printf 'PID\\tStatus\\tLabel\\n'; for job in "$HOME"/local.doorman-training.*; do [ -f "$job" ] && printf -- '-\\t0\\t%s\\n' "${job##*/}"; done; exit 0;;
 submit) touch "$HOME/$3";; remove) rm "$HOME/$2";; *) exit 90;; esac''')]:
                location.write_text('#!/bin/sh\n' + program + '\n'); location.chmod(0o700)
            script = Path(__file__).resolve().parents[1] / 'scripts/models.sh'
            env = dict(os.environ, HOME=str(home), PATH=f'{bindir}:/usr/bin:/bin:/usr/sbin:/sbin')
            # Reserve two distinct non-default ports so this test can coexist with the user's servers.
            keys = ['abcd1', 'bcde2']
            ids = ['hub-' + key for key in keys]
            registry = home / 'Models/LocalModels/installed'; registry.mkdir(parents=True)
            for key in keys:
                gguf = home / 'Models/Hub' / (key + '.gguf'); gguf.parent.mkdir(exist_ok=True); gguf.write_bytes(b'x')
                (registry / (key + '.json')).write_text(json.dumps({'path': str(gguf)}))
            def run(verb, model):
                return subprocess.run([script, verb, model], env=env, text=True, capture_output=True, timeout=8)
            with ThreadPoolExecutor(2) as pool:
                results = list(pool.map(lambda model: run('start', model), ids))
            self.assertEqual(sorted(r.returncode for r in results), [0, 1], [(r.stdout, r.stderr) for r in results])
            winner = 0 if results[0].returncode == 0 else 1
            loser = 1 - winner
            self.assertIn('switch ', results[loser].stdout)
            registered = lambda: sorted(p.name for p in home.glob('local.doorman-training.*'))
            self.assertEqual(registered(), ['local.doorman-training.' + ids[winner]])
            switched = run('switch', ids[loser]); self.assertEqual(switched.returncode, 0, switched.stdout + switched.stderr)
            self.assertEqual(registered(), ['local.doorman-training.' + ids[loser]])
            self.assertEqual(run('stop', ids[loser]).returncode, 0)
            self.assertEqual(registered(), [])


if __name__ == '__main__':
    unittest.main()
