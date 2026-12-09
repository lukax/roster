"""macOS signed-fixture checks: python3 tests/test_doctor.py. No installed app or services used."""
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
VERSION = '1.1.0-dev (build 12977, commit fixture)'
POLICY = '(version 1)(allow default)(deny network*)(deny process-exec (literal "/bin/launchctl") (literal "/usr/bin/open"))'


class Doctor(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        cls.template = root / 'Roster.app'
        c = cls.template / 'Contents'
        h = c / 'Helpers'; h.mkdir(parents=True)
        mac = c / 'MacOS'; mac.mkdir()
        res = c / 'Resources'; scripts = res / 'scripts'; (scripts / 'deepseek').mkdir(parents=True)
        (c / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleIdentifier='local.roster.model-controls',
            CFBundleExecutable='LocalModels', CFBundlePackageType='APPL', CFBundleShortVersionString='1.0', CFBundleVersion='1')))
        (res / 'runtime-kind').write_text('portable b12977\n')
        (res / 'tool-versions.plist').write_bytes(plistlib.dumps(dict(llamaVersion=VERSION, webVersion='build fixture')))
        (res / 'WebChat.html').write_text('<title>fixture</title>')
        for script in (scripts / 'models.sh', scripts / 'deepseek/run.sh'):
            script.write_text('#!/bin/sh\nexit 1\n'); script.chmod(0o755)
        lib = h / 'libdoctor-fixture.dylib'
        cc = ['/usr/bin/xcrun', 'clang', '-x', 'c', '-']
        subprocess.run([*cc, '-dynamiclib', '-Wl,-install_name,@loader_path/' + lib.name, '-o', lib],
                       input='int doctor_fixture(void) { return 0; }', text=True, check=True)
        subprocess.run([*cc, '-x', 'none', lib, '-o', h / 'llama-server'], text=True, check=True, input=f'''
#include <stdio.h>
#include <string.h>
extern int doctor_fixture(void);
int main(int argc, char **argv) {{
    if (argc != 2 || strcmp(argv[1], "--version")) return 1;
    puts("version: {VERSION}"); return doctor_fixture();
}}''')
        images = subprocess.check_output(['/bin/sh', '-c', '. ./packaging/runtime.sh; printf %s "$runtime_images"'],
                                         cwd=ROOT, text=True).split()
        for image in images:
            if image != 'llama-server': shutil.copy2(lib, h / image)
        shutil.copy2(h / 'llama-server', h / 'model-admission')
        shutil.copyfile(h / 'llama-server', mac / 'LocalModels')
        (mac / 'LocalModels').chmod(0o755)
        cls.sign(cls.template)

    @staticmethod
    def sign(app):
        subprocess.run(['/usr/bin/codesign', '-f', '--deep', '--timestamp=none', '-s', '-', app],
                       capture_output=True, check=True)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.app = self.home / 'Applications/Roster.app'
        self.c = self.app / 'Contents'; self.h = self.c / 'Helpers'; self.r = self.c / 'Resources'
        self.weights = self.home / 'Models/keep.gguf'
        self.weights.parent.mkdir(); self.weights.write_bytes(b'keep my weights')
        self.cli = ROOT / 'repair.sh'
        self.env = dict(HOME=str(self.home), TMPDIR=str(self.home), PATH='/usr/bin:/bin:/usr/sbin:/sbin')

    def call(self, *args, ok=False):
        result = subprocess.run(['/usr/bin/sandbox-exec', '-p', POLICY, '/bin/sh', self.cli, *args],
                                env=self.env, cwd=self.home, text=True, capture_output=True, timeout=12)
        text = result.stdout + result.stderr
        self.assertEqual(result.returncode == 0, ok, text)
        self.assertEqual(self.weights.read_bytes(), b'keep my weights')
        return text

    def install(self):
        shutil.copytree(self.template, self.app)

    def test_missing_app_gives_explicit_offline_remedy_without_writing_an_installation(self):
        report = self.call('doctor', self.app)
        self.assertIn('not found', report)
        self.assertIn('./repair.sh restore', report)
        self.assertFalse(self.app.parent.exists())

    def test_missing_sealed_files_named_without_running_untrusted_app_tools(self):
        self.install()
        marker = self.home / 'executed'
        for path in (self.h / 'model-admission', self.r / 'scripts/models.sh', self.r / 'scripts/tool-inventory.sh'):
            path.write_text(f'#!/bin/sh\ntouch "{marker}"\n'); path.chmod(0o755)
        (self.h / 'llama-server').unlink(); (self.h / 'libggml-metal.1.dylib').unlink()
        for args in [('doctor',), ('plan', 'qwen'), ('start', 'qwen'), ('restart', 'qwen')]:
            with self.subTest(args=args):
                report = self.call(*args)
                self.assertIn('No bundled tools were run', report)
                self.assertIn('llama-server', report); self.assertIn('libggml-metal.1.dylib', report)
                self.assertIn('move the existing bundle aside', report)
                self.assertFalse(marker.exists())
        # Control access remains possible on a broken installation; launchctl
        # itself is denied in this test so no real model can be contacted.
        self.assertIn('cannot read launchd', self.call('status', 'qwen', ok=True))
        self.assertIn('Cannot inspect managed jobs', self.call('stop', 'qwen'))
        self.assertFalse(marker.exists())

    def test_list_keeps_discovered_ids_without_running_a_tampered_helper(self):
        self.install()
        marker = self.home / 'executed'
        (self.h / 'model-admission').write_text(f'#!/bin/sh\ntouch "{marker}"; echo ok\n')
        # Supply a deterministic registered-job listing without using launchd.
        repo = self.home / 'trusted checkout'; (repo / 'scripts').mkdir(parents=True); (repo / 'packaging').mkdir()
        for name in ('repair.sh', 'scripts/tool-inventory.sh', 'packaging/runtime.sh'):
            shutil.copy2(ROOT / name, repo / name)
        self.cli = repo / 'repair.sh'
        (repo / 'scripts/models.sh').write_text('[ "$1" = registered ] && echo hub-abcd-orphan\n')
        report = self.call('list', ok=True)
        self.assertIn('hub-abcd-orphan', report.splitlines()); self.assertNotIn('deepseek', report.splitlines())
        self.assertFalse(marker.exists())

    def test_signed_but_unloadable_server_reports_loader_failure(self):
        self.install()
        self.assertIn(VERSION, self.call('doctor', ok=True))
        (self.h / 'libdoctor-fixture.dylib').unlink(); self.sign(self.app)
        report = self.call('doctor')
        self.assertIn('App signature [ready]', report)
        self.assertIn('could not load', report); self.assertIn('libdoctor-fixture.dylib', report)

    def test_inaccessible_helpers_and_absent_version_are_not_ready(self):
        self.install()
        for path in (self.h / 'model-admission', self.r / 'scripts/deepseek/run.sh'):
            path.chmod(0o644)
        shutil.copyfile('/usr/bin/true', self.h / 'llama-server'); self.sign(self.app)
        report = self.call('doctor')
        for name in ('llama.cpp server', 'Model controls', 'Memory admission helper'):
            self.assertIn(name + ' [failed]', report)
        self.assertIn('did not report a recognized', report)

    def test_malformed_or_inconsistent_signed_metadata_cannot_claim_readiness(self):
        self.install()
        for kind, version, ui in [('portable b12977garbage', VERSION, 'build fixture\nadmission\tready\tforged'),
                                  ('portable b12977\nextra', VERSION, {'version': 'fixture'}),
                                  ('portable b12977', '12976 (other)', 'bootstrap SHA-256 abcd')]:
            with self.subTest(kind=kind, version=version, ui=ui):
                (self.r / 'runtime-kind').write_text(kind + '\n')
                (self.r / 'tool-versions.plist').write_bytes(plistlib.dumps(dict(llamaVersion=version, webVersion=ui)))
                self.sign(self.app)
                report = self.call('doctor')
                self.assertIn('llama.cpp server [ready]', report)
                self.assertIn('Runtime package [failed]', report)
                self.assertIn('Llama Chat (embedded Web UI) [failed]', report)
                self.assertNotIn('forged', report)


if __name__ == '__main__':
    unittest.main()
