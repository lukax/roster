"""No real network, model files, compiler, or installed application is needed."""
import filecmp
import json
import os
from pathlib import Path
import plistlib
import subprocess
import shutil
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[1]


class OfflinePackaging(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.cache = self.home / 'Library/Caches/LocalModels-build'
        self.cache.mkdir(parents=True)
        self.work = self.home / 'private build'; self.work.mkdir()

    def shell(self, *arguments, cwd=ROOT, deny='', timeout=10):
        policy = '(version 1)(allow default)(deny network*)' + deny
        return subprocess.run(['/usr/bin/sandbox-exec', '-p', policy, '/bin/sh', *arguments],
                              cwd=cwd, text=True, capture_output=True, timeout=timeout,
                              env=dict(os.environ, HOME=str(self.home), TMPDIR=str(self.work)))

    def bundle(self):
        return self.shell('-x', 'packaging/bundle-runtime.sh', self.work / 'Local Models.app', self.work, 'offline')

    def test_missing_and_corrupt_archive_never_fall_back_to_a_build_or_download(self):
        archive = self.cache / 'llama-b12785-bin-macos-arm64.tar.gz'
        for corrupt in (False, True):
            with self.subTest(corrupt=corrupt):
                if corrupt:
                    archive.write_bytes(b'incomplete cached download')
                result = self.bundle()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('Offline: missing or corrupt', result.stderr)
                self.assertNotIn('+ /usr/bin/curl ', result.stderr)
                self.assertNotIn('+ packaging/build-llama-patched.sh ', result.stderr)
                if corrupt:
                    self.assertEqual(archive.read_bytes(), b'incomplete cached download')

    def test_partial_patched_cache_is_not_shipped(self):
        patched = self.cache / 'llama-patched-b12785-portable-v1'; patched.mkdir()
        (patched / 'LICENSE').write_text('license')
        (patched / 'llama-server').write_bytes(b'partial build')
        result = self.bundle()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Incomplete llama.cpp runtime', result.stderr)
        self.assertFalse((self.work / 'Local Models.app/Contents/Resources/runtime-kind').exists())

    def test_unsealed_restore_does_not_replace_existing_app_or_models(self):
        app = self.home / 'Applications/Local Models.app'; app.mkdir(parents=True)
        existing = app / 'preserve'; existing.write_text('existing app')
        model = self.home / 'Models/weights.gguf'; model.parent.mkdir(); model.write_bytes(b'existing weights')
        kit = self.home / 'Library/Application Support/Local Models/Recovery'; kit.mkdir(parents=True)
        (kit / 'recovery.zip').write_bytes(b'previous archive')
        (kit / 'restore.command').write_text('previous launcher')
        archive = self.home / 'bad.zip'
        with zipfile.ZipFile(archive, 'w') as z:
            z.writestr('Local Models.app/Contents/Resources/runtime-kind', 'portable b12785\n')
            z.writestr('Local Models.app/Contents/Info.plist', plistlib.dumps({
                'CFBundleIdentifier': 'local.doorman-training.model-controls', 'LSMinimumSystemVersion': '14.0'}))
        result = self.shell('install.sh', '--restore', archive, '--no-open')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('signature or sealed resources failed', result.stderr)
        self.assertEqual(existing.read_text(), 'existing app')
        self.assertEqual(model.read_bytes(), b'existing weights')
        self.assertEqual((kit / 'recovery.zip').read_bytes(), b'previous archive')
        self.assertEqual((kit / 'restore.command').read_text(), 'previous launcher')
        self.assertFalse(list(kit.parent.glob('.recovery.*')))
        self.assertFalse(list(app.parent.glob('.local-models.*')))

    @unittest.skipUnless(os.environ.get('LOCAL_MODELS_TEST_RECOVERY_ZIP'),
                         'set LOCAL_MODELS_TEST_RECOVERY_ZIP to a trusted signed test archive')
    def test_installed_kit_restores_itself_without_checkout_or_app(self):
        source = Path(os.environ['LOCAL_MODELS_TEST_RECOVERY_ZIP']).resolve(strict=True)
        archive = self.work / 'trusted input.zip'
        shutil.copyfile(source, archive)
        installed = self.shell('install.sh', '--restore', archive, '--no-open', timeout=30)
        self.assertEqual(installed.returncode, 0, installed.stderr)
        kit = self.home / 'Library/Application Support/Local Models/Recovery'
        launcher = kit / 'restore.command'
        self.assertIn(str(launcher), installed.stdout)
        self.assertTrue(os.access(launcher, os.X_OK))
        self.assertTrue(filecmp.cmp(kit / 'recovery.zip', archive, shallow=False))
        archive.unlink()

        app = self.home / 'Applications/Local Models.app'
        # Fail the kit publication after the app was published. Both previous
        # directories must remain in place, rather than leaving a mixed install.
        previous = app.stat().st_ino, kit.stat().st_ino
        failed = self.shell(launcher, cwd=self.work, timeout=30,
                            deny=f'(deny file-write-unlink (literal {json.dumps(str(kit.resolve()))}))')
        self.assertNotEqual(failed.returncode, 0)
        self.assertEqual((app.stat().st_ino, kit.stat().st_ino), previous)
        self.assertFalse(list(kit.parent.glob('.recovery.*')))
        self.assertFalse(list(app.parent.glob('.local-models.*')))

        shutil.rmtree(app)
        restored = self.shell(launcher, cwd=self.work, timeout=30,
            deny=f'(deny file-read* (subpath {json.dumps(str(ROOT))}))'
                 '(deny process-exec (literal "/usr/bin/open") (literal "/usr/bin/xcrun"))')
        self.assertEqual(restored.returncode, 0, restored.stderr)
        for path in ('Contents/Helpers/llama-server', 'Contents/Resources/WebChat.html'):
            self.assertTrue((app / path).is_file())
        self.assertTrue(filecmp.cmp(kit / 'recovery.zip', source, shallow=False))
        self.assertTrue(os.access(launcher, os.X_OK))


if __name__ == '__main__':
    unittest.main()
