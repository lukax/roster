"""Offline packaging checks; the inventory check compiles the native build tool."""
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
BUNDLE_ID = 'local.roster.model-controls'
RELEASE = subprocess.check_output(
    ['/bin/sh', '-c', '. ./packaging/runtime.sh; printf %s "$release"'], cwd=ROOT, text=True)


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
        return self.shell('-x', 'packaging/bundle-runtime.sh', self.work / 'Roster.app', self.work, 'offline')

    def test_requested_spotlight_build_rejects_ad_hoc_before_install(self):
        result = self.shell('-c', 'CODESIGN_IDENTITY=- exec ./install.sh --spotlight --offline --no-open')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Apple Team ID', result.stderr)
        self.assertFalse((self.home / 'Applications/Roster.app').exists())

    def test_ci_rejects_ad_hoc_and_unavailable_identity_before_packaging(self):
        for identity in ('-', '0' * 40):
            with self.subTest(identity=identity):
                result = self.shell('-c', 'CI=true CODESIGN_IDENTITY="$1" exec ./install.sh --offline --package-only',
                                    'test', identity)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('Developer ID Application', result.stderr)
                self.assertFalse((self.home / 'Applications').exists())

    def test_missing_and_corrupt_archive_never_fall_back_to_a_build_or_download(self):
        archive = self.cache / f'llama-{RELEASE}-bin-macos-arm64.tar.gz'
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

    def test_corrupt_offline_splash_source_is_not_built_or_shipped(self):
        archive = self.cache / 'splash-src-2589261feaeb32d6b50e64ae95ca90ea1c9f4e4d.tar.gz'
        archive.write_bytes(b'unverified source')
        result = self.shell('packaging/build-splash-engine.sh', 'offline', self.work)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Offline: missing or corrupt', result.stderr)
        self.assertFalse((self.work / 'splash-engine').exists())
        self.assertEqual(archive.read_bytes(), b'unverified source')

    def test_partial_patched_cache_is_not_shipped(self):
        name = subprocess.check_output(['/bin/sh', '-c', '. ./packaging/runtime.sh; printf %s "$patched_runtime"'], cwd=ROOT, text=True)
        patched = self.cache / name; patched.mkdir()
        (patched / 'LICENSE').write_text('license')
        (patched / 'llama-server').write_bytes(b'partial build')
        result = self.bundle()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Incomplete llama.cpp runtime', result.stderr)
        self.assertFalse((self.work / 'Roster.app/Contents/Resources/runtime-kind').exists())

    def test_inventory_rejects_old_runtime_before_launching_it(self):
        server = self.work / 'llama-server'
        server.write_text('#!/bin/sh\n[ "$1" = --version ] || exit 1\n'
                          'echo "version: 1.1.0-dev (build 12785, commit unknown)"\n')
        server.chmod(0o755)
        inventory = self.work / 'tool-versions.plist'
        tool = self.work / 'runtime-tool'
        subprocess.run(['/bin/sh', ROOT / 'packaging/build-runtime-tool.sh', tool], check=True)
        result = self.shell('-c', 'exec "$@"', 'test', tool, 'probe', server, inventory, self.work, RELEASE)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f'Expected {RELEASE}, but the staged runtime reports b12785.', result.stderr)
        self.assertFalse(inventory.exists())

    def test_host_only_reuse_verifies_legacy_bundle_before_copying(self):
        contents = self.home / 'Applications/Local Models.app/Contents'
        contents.mkdir(parents=True)
        (contents / 'Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': BUNDLE_ID, 'CFBundleExecutable': 'LocalModels'}))
        result = self.shell('packaging/bundle-runtime.sh', self.work / 'Roster.app', self.work, 'host-only')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('signature or sealed resources failed', result.stderr)
        self.assertFalse((self.work / 'Roster.app/Contents/Resources/runtime-kind').exists())

    def test_legacy_archive_requires_its_own_restore_kit(self):
        archive = self.home / 'legacy.zip'
        with zipfile.ZipFile(archive, 'w') as z:
            z.writestr('Local Models.app/Contents/Info.plist', plistlib.dumps({'CFBundleIdentifier': BUNDLE_ID}))
        result = self.shell('install.sh', '--restore', archive, '--no-open')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('matching old recovery kit', result.stderr)
        self.assertEqual(list((self.home / 'Applications').iterdir()), [])

    def test_unsealed_restore_does_not_replace_existing_app_or_models(self):
        app = self.home / 'Applications/Local Models.app'; app.mkdir(parents=True)
        existing = app / 'preserve'; existing.write_text('existing app')
        model = self.home / 'Models/weights.gguf'; model.parent.mkdir(); model.write_bytes(b'existing weights')
        kit = self.home / 'Library/Application Support/Local Models/Recovery'; kit.mkdir(parents=True)
        (kit / 'recovery.zip').write_bytes(b'previous archive')
        (kit / 'restore.command').write_text('previous launcher')
        archive = self.home / 'bad.zip'
        with zipfile.ZipFile(archive, 'w') as z:
            z.writestr('Roster.app/Contents/Resources/runtime-kind', f'portable {RELEASE}\n')
            z.writestr('Roster.app/Contents/Info.plist', plistlib.dumps({
                'CFBundleIdentifier': BUNDLE_ID, 'CFBundleExecutable': 'LocalModels',
                'LSMinimumSystemVersion': '14.0', 'RosterRecoveryBundle': 'Roster.app'}))
        result = self.shell('install.sh', '--restore', archive, '--no-open')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('signature or sealed resources failed', result.stderr)
        self.assertEqual(existing.read_text(), 'existing app')
        self.assertFalse((app.parent / 'Roster.app').exists())
        self.assertEqual(model.read_bytes(), b'existing weights')
        self.assertEqual((kit / 'recovery.zip').read_bytes(), b'previous archive')
        self.assertEqual((kit / 'restore.command').read_text(), 'previous launcher')
        self.assertFalse(list(kit.parent.glob('.recovery.*')))
        self.assertFalse(list(app.parent.glob('.local-models.*')))

    @unittest.skipUnless(os.environ.get('LOCAL_MODELS_TEST_RECOVERY_ZIP'),
                         'set LOCAL_MODELS_TEST_RECOVERY_ZIP to a trusted signed Roster archive')
    def test_installed_kit_restores_itself_without_checkout_or_app(self):
        source = Path(os.environ['LOCAL_MODELS_TEST_RECOVERY_ZIP']).resolve(strict=True)
        archive = self.work / 'trusted input.zip'
        shutil.copyfile(source, archive)
        # An unrelated application at the old name is not part of the migration.
        legacy = self.home / 'Applications/Local Models.app'
        (legacy / 'Contents').mkdir(parents=True)
        sentinel = legacy / 'Contents/Info.plist'
        unrelated = plistlib.dumps({'CFBundleIdentifier': 'com.example.unrelated', 'CFBundleExecutable': 'LocalModels'})
        sentinel.write_bytes(unrelated)
        installed = self.shell('install.sh', '--restore', archive, '--no-open', timeout=30)
        self.assertEqual(installed.returncode, 0, installed.stderr)
        self.assertEqual(sentinel.read_bytes(), unrelated)
        kit = self.home / 'Library/Application Support/Local Models/Recovery'
        launcher = kit / 'restore.command'
        self.assertIn(str(launcher), installed.stdout)
        self.assertTrue(os.access(launcher, os.X_OK))
        self.assertTrue(filecmp.cmp(kit / 'recovery.zip', archive, shallow=False))
        archive.unlink()

        app = self.home / 'Applications/Roster.app'
        # Both names can exist during migration. Publishing the new kit last
        # must not lose either original app if that publication fails.
        sentinel.write_bytes((app / 'Contents/Info.plist').read_bytes())
        previous = app.stat().st_ino, legacy.stat().st_ino, kit.stat().st_ino
        failed = self.shell(launcher, cwd=self.work, timeout=30,
                            deny=f'(deny file-write-unlink (literal {json.dumps(str(kit.resolve()))}))')
        self.assertNotEqual(failed.returncode, 0)
        self.assertEqual((app.stat().st_ino, legacy.stat().st_ino, kit.stat().st_ino), previous)
        self.assertFalse(list(kit.parent.glob('.recovery.*')))
        self.assertFalse(list(app.parent.glob('.local-models.*')))

        migrated = self.shell(launcher, cwd=self.work, timeout=30)
        self.assertEqual(migrated.returncode, 0, migrated.stderr)
        self.assertFalse(legacy.exists())
        self.assertTrue(app.is_dir())

        shutil.rmtree(app)
        restored = self.shell(launcher, cwd=self.work, timeout=30,
            deny=f'(deny file-read* (subpath {json.dumps(str(ROOT))}))'
                 '(deny process-exec (literal "/usr/bin/open") (literal "/usr/bin/xcrun")'
                 ' (subpath "/Library/Developer/CommandLineTools") (regex #"^/Applications/Xcode[^/]*/")'
                 ' (regex #"/([Pp]ython(w|[0-9.]*)[dt]?|pypy[0-9.]*)$"))')
        self.assertEqual(restored.returncode, 0, restored.stderr)
        for path in ('Contents/Helpers/llama-server', 'Contents/Resources/WebChat.html'):
            self.assertTrue((app / path).is_file())
        if 'RosterSplashWorkerCDHash' in plistlib.loads((app / 'Contents/Info.plist').read_bytes()):
            probe = ['-c', '. ./packaging/runtime.sh; splash_component_intact "$1"', 'test', str(app)]
            self.assertEqual(self.shell(*probe).returncode, 0)
            # A linked shader must never be accepted, even with its original bytes.
            shader = app / 'Contents/Resources/splash-engine/splash.metallib'
            outside = self.work / 'original.metallib'
            shader.rename(outside); shader.symlink_to(outside)
            self.assertNotEqual(self.shell(*probe).returncode, 0)
        self.assertTrue(filecmp.cmp(kit / 'recovery.zip', source, shallow=False))
        self.assertTrue(os.access(launcher, os.X_OK))


if __name__ == '__main__':
    unittest.main()
