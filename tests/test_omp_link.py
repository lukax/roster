"""Run with the compiled test_omp_setup.swift executable and an installed omp CLI."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import uuid


def main(binary):
    plugin = Path(__file__).resolve().parents[1] / 'plugins/omp-roster'
    omp = shutil.which('omp')
    if not omp:
        raise SystemExit('test_omp_link requires omp on PATH')
    # Foundation canonicalizes /private/var to /var for the home but not Bundle.main.
    # Use a disposable sibling of ~/Applications, as in the installed-app layout.
    with tempfile.TemporaryDirectory(prefix='.roster-link-', dir=Path.home()) as temp:
        root = Path(temp).resolve()
        bundle = root / 'Applications/Roster.app/Contents'
        (bundle / 'MacOS').mkdir(parents=True)
        app = bundle / 'MacOS/RosterLinkTest'
        shutil.copy2(binary, app)
        shutil.copytree(plugin, bundle / 'Resources/omp-roster')
        (bundle / 'Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': f'local.roster.test.link.{uuid.uuid4().hex}',
            'CFBundleName': 'Roster', 'CFBundlePackageType': 'APPL', 'CFBundleExecutable': app.name,
        }))
        env = {
            'HOME': str(root), 'CFFIXED_USER_HOME': str(root), 'PATH': os.environ['PATH'],
            'PI_CODING_AGENT_DIR': str(root / '.omp/agent'), 'XDG_CONFIG_HOME': str(root / 'config'),
            'XDG_CACHE_HOME': str(root / 'cache'), 'XDG_DATA_HOME': str(root / 'data'),
        }

        def run(*args):
            cmd = subprocess.run(args, cwd=root, env=env, stdin=subprocess.DEVNULL, capture_output=True,
                                 text=True, timeout=30)
            assert cmd.returncode == 0, f'{args}: {cmd.stderr}\n{cmd.stdout}'
            return cmd.stdout.strip()

        def linked():
            inventory = json.loads(run(omp, 'plugin', 'list', '--json'))
            return any(p['name'] == 'omp-roster' for p in inventory['npm'] + inventory['marketplace'])

        assert not linked(), 'Fresh omp home unexpectedly contains omp-roster'
        assert run(binary, 'auto') == 'notInstalledHere', 'Transient builds must not auto-link'
        outcome = run(app, 'auto')
        assert outcome == 'linked' and linked(), f'Automatic setup: {outcome}'
        assert run(app, 'manual') == 'existing', 'Manual retry should preserve an existing plugin'
        run(omp, 'plugin', 'uninstall', 'omp-roster')
        assert not linked(), 'omp uninstall did not remove the test plugin'
        assert run(app, 'auto') == 'skipped' and not linked(), 'A new launch reinstalled a removed plugin'
        assert run(app, 'manual') == 'linked' and linked(), 'Explicit setup did not restore the plugin'
        print('Verified real omp auto-link, existing link, uninstall, relaunch and explicit re-link.')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve())
