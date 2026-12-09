"""macOS: python3 tests/test_recovery_repair.py (private signed fixture; no network)."""
import fcntl
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[1]
BUNDLE_ID = 'local.roster.model-controls'
ASSETS = ('install.sh', 'restore.command', 'packaging/runtime.sh')


class RecoveryRepair(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.temp.cleanup)
        root = Path(cls.temp.name).resolve()
        cls.env = {'HOME': str(root), 'TMPDIR': str(root), 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'}
        cls.template = root / 'Roster.app'
        c = cls.template / 'Contents'
        (c / 'Helpers').mkdir(parents=True)
        assets = c / 'Resources/RecoveryKit'
        (assets / 'packaging').mkdir(parents=True)
        (c / 'Resources/scripts').mkdir()
        shutil.copy2(ROOT / 'scripts/ensure-recovery.sh', c / 'Resources/scripts')
        for original, dest in [('install.sh', ASSETS[0]), ('packaging/restore.command', ASSETS[1]),
                               ('packaging/runtime.sh', ASSETS[2])]:
            shutil.copy2(ROOT / original, assets / dest)
        (c / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': BUNDLE_ID,
            'CFBundleExecutable': 'LocalModels', 'CFBundlePackageType': 'APPL', 'CFBundleVersion': '1'}))
        helper = c / 'Helpers/recovery-kit'
        subprocess.run(['/usr/bin/xcrun', 'clang', '-std=c11', '-Wall', '-Wextra', '-Werror',
                        ROOT / 'packaging/recovery-kit.c', '-o', helper], check=True, env=cls.env)
        (c / 'MacOS').mkdir()
        shutil.copyfile(helper, c / 'MacOS/LocalModels')
        (c / 'MacOS/LocalModels').chmod(0o755)
        for item in (helper, cls.template):
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--timestamp=none', item],
                           check=True, env=cls.env, capture_output=True)

    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=self.temp.name)
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.app = self.home / 'Applications/Roster.app'
        shutil.copytree(self.template, self.app)
        self.kit = self.home / 'Library/Application Support/Local Models/Recovery'
        self.scripts = self.app / 'Contents/Resources/scripts'
        self.weights = self.home / 'Models/weights.gguf'
        self.weights.parent.mkdir(); self.weights.write_bytes(b'untouched weights')
        self.env = dict(self.env, HOME=str(self.home), TMPDIR=str(self.home))

    def ensure(self, *, ok=True, deny='', arg=None):
        policy = ('(version 1)(allow default)(deny network*)'
                  '(deny process-exec (literal "/bin/launchctl") (literal "/usr/bin/open"))' + deny)
        result = subprocess.run(['/usr/bin/sandbox-exec', '-p', policy, '/bin/sh',
                                 self.scripts / 'ensure-recovery.sh', arg or self.app],
                                env=self.env, cwd=self.home, capture_output=True, text=True, timeout=15)
        if ok:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertTrue(result.stderr.strip())
        self.assertEqual(self.weights.read_bytes(), b'untouched weights')
        return result

    def test_missing_kit_and_archive_recreated_then_fast_path_is_read_only(self):
        self.assertIn('Repaired 4', self.ensure().stdout)
        assets = self.app / 'Contents/Resources/RecoveryKit'
        for name in ASSETS:
            self.assertEqual((self.kit / name).read_bytes(), (assets / name).read_bytes())
        launcher = self.kit / 'restore.command'
        self.assertTrue(os.access(launcher, os.X_OK))
        archive = self.kit / 'recovery.zip'
        unpack = self.home / 'extracted'
        subprocess.run(['/usr/bin/ditto', '-x', '-k', archive, unpack], check=True, env=self.env)
        subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', unpack / self.app.name],
                       check=True, env=self.env)
        with zipfile.ZipFile(archive) as z:
            self.assertNotIn(self.weights.name, z.namelist())
            self.assertIn(self.app.name + '/Contents/Resources/RecoveryKit/restore.command', z.namelist())
        deny_writes = f'(deny file-write* (subpath {json.dumps(str(self.home))}))'
        deny_archiving = '(deny process-exec (literal "/usr/bin/ditto") (literal "/usr/bin/unzip"))'
        ready = self.ensure(deny=deny_writes + deny_archiving + '(deny process-exec (literal "/usr/bin/codesign"))')
        self.assertEqual(ready.stdout, 'Recovery kit ready.\n')
        old = archive.stat(), launcher.stat()
        (self.kit / 'packaging/runtime.sh').unlink()
        self.assertIn('Repaired 1', self.ensure(deny=deny_archiving).stdout)
        for path, previous in zip((archive, launcher), old):
            self.assertEqual((path.stat().st_ino, path.stat().st_ctime_ns),
                             (previous.st_ino, previous.st_ctime_ns))
        archive.unlink()
        self.assertIn('Repaired 1', self.ensure().stdout)
        self.assertEqual(self.ensure(deny=deny_archiving).stdout, 'Recovery kit ready.\n')

    def test_corrupt_archive_is_preserved_and_replaced_even_when_mtime_restored(self):
        self.ensure()
        archive = self.kit / 'recovery.zip'
        st = archive.stat()
        with archive.open('r+b') as dst:
            dst.write(b'bad!')
        os.utime(archive, ns=(st.st_atime_ns, st.st_mtime_ns))
        missing = self.kit / 'restore.command'; missing.unlink()
        self.assertIn('refreshed', self.ensure().stdout)
        backup, = self.kit.parent.glob('Recovery Backup-*')
        self.assertTrue((backup / 'recovery.zip').read_bytes().startswith(b'bad!'))
        self.assertFalse((backup / missing.name).exists())
        self.assertTrue(os.access(missing, os.X_OK))
        with zipfile.ZipFile(archive) as z:
            self.assertIsNone(z.testzip())
        self.assertEqual(self.ensure().stdout, 'Recovery kit ready.\n')

    def test_reinstalled_app_rotates_kit_once_and_failed_rebuild_leaves_old_kit_in_place(self):
        self.ensure()
        original = self.kit.stat().st_ino
        # Same signed app, different CodeResources inode, as after a DMG reinstall.
        replacement = self.app.with_name('new.app')
        shutil.copytree(self.template, replacement)
        self.app.rename(self.app.with_name('previous.app')); replacement.rename(self.app)
        self.ensure(ok=False, deny='(deny process-exec (literal "/usr/bin/ditto"))')
        self.assertEqual(self.kit.stat().st_ino, original)
        self.assertEqual(list(self.kit.parent.glob('Recovery Backup-*')), [])
        self.assertIn('refreshed', self.ensure().stdout)
        backup, = self.kit.parent.glob('Recovery Backup-*')
        self.assertEqual(backup.stat().st_ino, original)
        self.assertEqual(self.ensure(deny='(deny file-write* (subpath ' + json.dumps(str(self.kit.parent)) + '))').stdout,
                         'Recovery kit ready.\n')

    def test_missing_receipt_and_empty_archive_recover_without_discarding_backups(self):
        self.ensure()
        archive = self.kit / 'recovery.zip'
        for fault in ('missing receipt', 'empty zip'):
            with self.subTest(fault=fault):
                if fault == 'missing receipt':
                    subprocess.run(['/usr/bin/xattr', '-d', 'local.roster.recovery-verified.v1', self.kit], check=True)
                else:
                    archive.write_bytes(b'')
                old = self.kit.stat().st_ino
                data = archive.read_bytes()
                self.assertIn('refreshed', self.ensure().stdout)
                previous, = (p for p in self.kit.parent.glob('Recovery Backup-*') if p.stat().st_ino == old)
                self.assertEqual((previous / 'recovery.zip').read_bytes(), data)
                with zipfile.ZipFile(archive) as z:
                    self.assertIsNone(z.testzip())
                self.assertEqual(self.ensure().stdout, 'Recovery kit ready.\n')

    def test_existing_broken_launcher_and_unknown_entries_are_preserved(self):
        self.ensure()
        launcher = self.kit / 'restore.command'
        launcher.chmod(0o600)
        self.assertIn('refreshed', self.ensure().stdout)
        self.assertTrue(os.access(launcher, os.X_OK))
        marker = self.home / 'unexpected-execution'
        launcher.write_text(f'#!/bin/sh\ntouch "{marker}"\n'); launcher.chmod(0o755)
        self.assertIn('refreshed', self.ensure().stdout)
        self.assertFalse(marker.exists())
        self.assertNotIn(str(marker), launcher.read_text())
        self.assertTrue(any(str(marker) in (backup / launcher.name).read_text()
                            for backup in self.kit.parent.glob('Recovery Backup-*')))
        launcher.unlink()
        unknown = self.kit / 'unrelated'; unknown.write_text('keep')
        self.assertIn('unrelated', self.ensure(ok=False).stderr)
        self.assertFalse(launcher.exists()); self.assertEqual(unknown.read_text(), 'keep')

    def test_refuses_files_directories_and_dangling_symlinks(self):
        self.ensure()
        target = self.home / 'other'; target.mkdir()
        for path in (self.kit / 'install.sh', self.kit / 'recovery.zip', self.kit / 'packaging',
                     self.kit, self.kit.parent, self.home / 'Library'):
            with self.subTest(path=path):
                saved = self.home / 'saved'; path.rename(saved)
                for link in (target, target / 'dangling'):
                    path.symlink_to(link)
                    self.ensure(ok=False)
                    self.assertTrue(path.is_symlink()); self.assertEqual(list(target.iterdir()), [])
                    path.unlink()
                saved.rename(path)

    def test_unsigned_changes_or_wrong_install_location_cannot_create_a_kit(self):
        self.ensure(ok=False, arg=self.template)
        asset = self.app / 'Contents/Resources/RecoveryKit/install.sh'
        asset.write_text('unsealed change')
        self.ensure(ok=False)
        self.assertFalse(self.kit.exists())

    def test_busy_directory_prevents_duplicate_work(self):
        self.kit.parent.mkdir(parents=True)
        fd = os.open(self.kit.parent, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertIn('active', self.ensure(ok=False).stderr)
            self.assertFalse(self.kit.exists())
        finally:
            os.close(fd)
        self.ensure()


if __name__ == '__main__':
    unittest.main()
