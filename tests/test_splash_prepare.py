"""Exercise the real preparation CLI in a disposable home. Set ROSTER_SPLASH_TEST_PACKAGE
 (AtomicChat AD) or ROSTER_SPLASH_TEST_ORIGINAL_PACKAGE (Unsloth UD) to a prepared
 .gguf.splash directory for the opt-in full-shard derivation comparison. Set
 ROSTER_SPLASH_TEST_PROJECTOR to the pinned F16 GGUF to exercise a vision upgrade.
"""
from contextlib import closing
import filecmp
import hashlib
import json
import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


def sparse(file, size):
    with file.open('wb') as stream:
        stream.truncate(size)


def await_entry(parent, pattern):
    # Arm the directory notification *before* enumerating: creation can happen
    # concurrently at any point, including before this function is called.
    fd = os.open(parent, os.O_RDONLY)
    try:
        with closing(select.kqueue()) as queue:
            queue.control([select.kevent(fd, filter=select.KQ_FILTER_VNODE, flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                                         fflags=select.KQ_NOTE_WRITE)], 0, 0)
            while True:
                match = next(parent.glob(pattern), None)
                if match is not None:
                    return match
                if not queue.control(None, 1, 5):
                    raise TimeoutError(f'no {pattern} in {parent}')
    finally:
        os.close(fd)


class SplashPreparation(unittest.TestCase):
    FIRST = 'Qwen4-35B-A3B-Uncensored-AD-IQ4_XS-00001-of-00002.gguf'
    SIZES = (22_629_933_344, 12_800_286_912)
    REAL = 'ROSTER_SPLASH_TEST_PACKAGE'
    MODEL = 'AtomicChat/Qwen4-35B-A3B-Uncensored-AD-IQ4_XS'
    TOKENIZER_CONFIG, TEMPLATE = 6192, 11_670

    @classmethod
    def setUpClass(cls):
        build = tempfile.TemporaryDirectory()
        cls.addClassCleanup(build.cleanup)
        cls.tool = Path(build.name) / 'prepare'
        subprocess.run(['/usr/bin/xcrun', 'swiftc', '-O', '-parse-as-library', 'src/Inference/SplashPackage.swift',
                        'packaging/splash-prepare.swift', '-o', cls.tool], cwd=ROOT, check=True)

    def setUp(self):
        # Foundation standardizes /private/var to /var; use the same absolute
        # model path in the Python receipt key and the Swift preparation CLI.
        temp = tempfile.TemporaryDirectory(dir=Path.home())
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.models = self.home / 'Model files'
        self.models.mkdir()
        self.second = self.FIRST.replace('00001-of', '00002-of')
        self.model = self.models / self.FIRST
        self.root = self.models / (self.FIRST + '.splash')
        self.draft = self.home / 'draft'
        self.draft.mkdir()
        self.tokenizer = self.home / 'tokenizer'
        self.env = dict(os.environ, HOME=str(self.home), CFFIXED_USER_HOME=str(self.home))
        self.receipts = self.home / 'Library/Application Support/Roster/SplashReceipts'
        self.command = [self.tool, self.model, self.draft, self.tokenizer]
        sparse(self.model, self.SIZES[0])
        sparse(self.models / self.second, self.SIZES[1])

    def prepare(self, ok=False):
        result = subprocess.run(self.command, env=self.env, capture_output=True, text=True, timeout=120)
        self.assertEqual(result.returncode == 0, ok, result.stdout + result.stderr)
        return result.stderr

    def assert_unpublished(self):
        self.assertFalse(self.root.exists())
        self.assertFalse(list(self.models.glob('.roster-splash-*')))
        self.assertFalse(list(self.receipts.glob('*.json')))

    def receipted_package(self, vision):
        # As in the admission tests, synthesize the private receipt and sparse
        # copies to exercise repeat installs without distributing any weights.
        self.root.mkdir(mode=0o700)
        config = 680 if vision else 317
        sizes = {'draft/config.json': 2072, 'draft/model.safetensors': 790_326_328,
                 'config.json': config, 'tokenizer/config.json': config, 'tokenizer/tokenizer.json': 10_085_554,
                 'tokenizer/tokenizer_config.json': self.TOKENIZER_CONFIG, 'tokenizer/chat_template.jinja': self.TEMPLATE,
                 'target/' + self.FIRST: self.SIZES[0], 'target/' + self.second: self.SIZES[1]}
        if vision:
            sizes['vision/mmproj.gguf'] = 899_283_104
        for name, length in sizes.items():
            file = self.root / name
            file.parent.mkdir(mode=0o700, exist_ok=True)
            sparse(file, length)
        descriptor = dict(version=1, model=self.MODEL, target_format='gguf', vision_format='gguf' if vision else 'none')
        (self.root / 'model.json').write_text(json.dumps(descriptor, separators=(',', ':')) + '\n')

        def stamp(file):
            s = file.stat()
            t, ns = divmod(s.st_ctime_ns, 10**9)
            return f'{s.st_dev}:{s.st_ino}:{s.st_size}:{t}:{ns}'

        record = {name: stamp(self.root / name) for name in [*sizes, 'model.json']}
        record.update({'selected/' + name: stamp(self.models / name) for name in [self.FIRST, self.second]})
        self.receipts.mkdir(mode=0o700, parents=True)
        receipt = self.receipts / (hashlib.sha256(os.fsencode(self.model)).hexdigest() + '.json')
        receipt.write_text(json.dumps(record))
        receipt.chmod(0o600)
        return receipt

    def test_bad_projector_preserves_the_receipted_text_generation(self):
        receipt = self.receipted_package(vision=False)
        before = receipt.read_bytes()
        projector = self.home / 'mmproj.gguf'
        sparse(projector, 899_283_104)
        self.command.append(projector)
        self.assertIn('SHA-256 mismatch: ' + str(projector), self.prepare())
        self.assertEqual(receipt.read_bytes(), before)
        self.assertFalse((self.root / 'vision').exists())
        self.assertFalse(list(self.models.glob('.roster-splash-*')))
        self.command.pop()
        self.prepare(ok=True)

    def test_vision_never_downgrades_or_adopts_an_unverified_projector(self):
        receipt = self.receipted_package(vision=True)
        before = receipt.read_bytes()
        self.prepare(ok=True)  # Neither draft nor projector supplied.
        self.assertEqual(receipt.read_bytes(), before)
        projector = self.root / 'vision/mmproj.gguf'
        extra = projector.with_name('unreviewed.gguf')
        extra.touch()
        self.assertIn('unexpected asset', self.prepare())
        extra.unlink()
        outside = self.home / 'other.gguf'
        projector.rename(outside)
        self.assertIn('incomplete directory', self.prepare())
        projector.symlink_to(outside)
        self.assertIn('not a regular file', self.prepare())
        projector.unlink()
        sparse(projector, outside.stat().st_size)
        self.assertIn('assets changed', self.prepare())
        self.assertEqual(receipt.read_bytes(), before)

    def test_same_size_wrong_digest_and_partial_supplied_tokenizer(self):
        sparse(self.draft / 'config.json', 2072)
        self.assertIn('SHA-256 mismatch: ' + str(self.draft / 'config.json'), self.prepare())
        self.assert_unpublished()
        self.tokenizer.mkdir()
        (self.tokenizer / 'config.json').write_bytes(b'not the verified tokenizer')
        self.assertIn(str(self.tokenizer) + '/', self.prepare())
        self.assert_unpublished()

    def test_draft_size_alone_does_not_authorize_either_checkpoint(self):
        shutil.copyfile(ROOT / 'tests/fixtures/splash-draft-config.json', self.draft / 'config.json')
        weights = self.draft / 'model.safetensors'
        for size in (790_326_328, 790_326_352):
            with self.subTest(size=size):
                sparse(weights, size)
                self.assertIn('SHA-256 mismatch: ' + str(weights), self.prepare())
                self.assert_unpublished()

    def test_existing_unreceipted_directory_is_not_adopted_or_replaced(self):
        self.root.mkdir(mode=0o700)
        keep = self.root / 'local file'
        keep.write_bytes(b'user data')
        self.prepare()
        self.assertEqual(keep.read_bytes(), b'user data')
        self.assertFalse(list(self.receipts.glob('*.json')))

    def test_interruption_during_large_hash_and_copy_rolls_back(self):
        # The 2,072-byte fixture is config.json verbatim from the pinned RadixArk
        # draft. Its sparse weights are the correct length, but cannot pass SHA-256.
        shutil.copyfile(ROOT / 'tests/fixtures/splash-draft-config.json', self.draft / 'config.json')
        weights = self.draft / 'model.safetensors'
        sparse(weights, 790_326_352)
        for force_copy in (False, True):
            with self.subTest(force_copy=force_copy):
                if force_copy:
                    subprocess.run(['/usr/bin/xattr', '-w', 'local.roster.test', 'not to be cloned', weights], check=True)
                with subprocess.Popen(self.command, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
                    try:
                        stage = await_entry(self.models, '.roster-splash-*')
                        draft = await_entry(stage, 'draft')
                        await_entry(draft, 'model.safetensors')
                        proc.send_signal(signal.SIGINT)
                        _, error = proc.communicate(timeout=5)
                    finally:
                        if proc.poll() is None:
                            proc.kill()
                    self.assertIn('Preparation cancelled', error)
                    self.assertNotEqual(proc.returncode, 0)
                self.assert_unpublished()
                self.assertEqual(weights.stat().st_size, 790_326_352)

    def test_real_generation_idempotence_and_same_size_tampering(self):
        real = os.environ.get(self.REAL)
        if not real:
            self.skipTest(f'set {self.REAL} to compare against the real pinned extraction')
        source = Path(real).resolve()
        for name in (self.FIRST, self.second):
            (self.models / name).unlink()
            (self.models / name).symlink_to(source / 'target' / name)
        self.draft.rmdir()
        self.draft.symlink_to(source / 'draft', target_is_directory=True)
        bundled = source / 'vision/mmproj.gguf'
        if bundled.exists():
            self.command.append(bundled)
        self.prepare(ok=True)
        if bundled.exists():
            self.command.pop()
        receipt, = self.receipts.glob('*.json')
        self.assertEqual(receipt.stat().st_mode & 0o777, 0o600)
        for file in (source / 'tokenizer').iterdir():
            self.assertTrue(filecmp.cmp(self.root / 'tokenizer' / file.name, file, shallow=False), file.name)
        self.assertTrue(filecmp.cmp(self.root / 'config.json', source / 'config.json', shallow=False))
        before = receipt.stat()
        self.draft.unlink()
        self.prepare(ok=True)  # No companions available on this call.
        self.assertEqual(receipt.stat().st_ctime_ns, before.st_ctime_ns)
        current = os.environ.get('ROSTER_SPLASH_TEST_PACKAGE')
        if current and (source / 'draft/model.safetensors').stat().st_size == 790_326_352:
            old = json.loads(receipt.read_bytes())
            self.draft.mkdir()
            shutil.copyfile(ROOT / 'tests/fixtures/splash-draft-config.json', self.draft / 'config.json')
            sparse(self.draft / 'model.safetensors', 790_326_328)
            self.assertIn('SHA-256 mismatch', self.prepare())
            self.assertEqual(json.loads(receipt.read_bytes()), old)
            shutil.rmtree(self.draft)
            self.draft.symlink_to(Path(current).resolve() / 'draft', target_is_directory=True)
            self.prepare(ok=True)
            self.draft.unlink()
            new = json.loads(receipt.read_bytes())
            self.assertEqual({k for k in old if old[k] != new[k]}, {'draft/config.json', 'draft/model.safetensors'})
            self.assertEqual((self.root / 'draft/model.safetensors').stat().st_size, 790_326_328)
            self.prepare(ok=True)
            # Interrupted upgrade: either complete generation, never a mixture.
            receipt.write_text(json.dumps([old, new]))
            self.prepare(ok=True)
            receipt.write_text(json.dumps([old, {**new, 'draft/config.json': old['draft/config.json']}]))
            self.assertIn('assets changed', self.prepare())
            receipt.write_text(json.dumps(new))
            before = receipt.stat()
        projector = os.environ.get('ROSTER_SPLASH_TEST_PROJECTOR')
        if projector and not bundled.exists():
            old = json.loads(receipt.read_bytes())
            self.command.append(projector)
            self.prepare(ok=True)
            self.command.pop()
            new = json.loads(receipt.read_bytes())
            self.assertEqual(new.keys() - old.keys(), {'vision/mmproj.gguf'})
            for name in (self.FIRST, self.second):
                self.assertEqual(old['selected/' + name], new['selected/' + name])
            receipt.write_text(json.dumps([old, new]))
            self.prepare(ok=True)
            receipt.write_text(json.dumps([old, {**new, 'config.json': old['config.json']}]))
            self.assertIn('assets changed', self.prepare())
            receipt.write_text(json.dumps(new))
            before = receipt.stat()
        if bundled.exists() or projector:
            self.assertEqual(json.loads((self.root / 'model.json').read_bytes())['vision_format'], 'gguf')
            config = (self.root / 'config.json').read_bytes()
            self.assertEqual(config, (self.root / 'tokenizer/config.json').read_bytes())
            self.assertEqual(json.loads(config)['vision_config']['out_hidden_size'], 2048)
            self.assertEqual((self.root / 'vision/mmproj.gguf').stat().st_size, 899_283_104)
            self.prepare(ok=True)
        # The verified private copy must not mask substitution of the selected sibling.
        sibling = self.models / self.second
        sibling.unlink()
        sparse(sibling, (source / 'target' / self.second).stat().st_size)
        self.assertIn('assets changed', self.prepare())
        sibling.unlink()
        sibling.symlink_to(source / 'target' / self.second)
        with (self.root / 'tokenizer/chat_template.jinja').open('r+b') as stream:
            stream.write(b'!')
        self.assertIn('assets changed', self.prepare())
        self.assertEqual(receipt.stat().st_ctime_ns, before.st_ctime_ns)


class OriginalSplashPreparation(SplashPreparation):
    FIRST = 'Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf'
    SIZES = (20_516_282_464, 11_520_258_240)
    REAL = 'ROSTER_SPLASH_TEST_ORIGINAL_PACKAGE'
    MODEL = 'unsloth/Qwen4-35B-A3B-UD-IQ4_XS'
    TOKENIZER_CONFIG, TEMPLATE = 6181, 11_373


class AbliteratedSplashPreparation(SplashPreparation):
    FIRST = 'Qwen4-35B-A3B-abliterated-UD-IQ4_XS-00001-of-00002.gguf'
    SIZES = (20_516_282_464, 11_520_258_240)
    REAL = 'ROSTER_SPLASH_TEST_ABLITERATED_PACKAGE'
    MODEL = 'SC117/Qwen4-35B-A3B-abliterated-UD-IQ4_XS'
    TOKENIZER_CONFIG, TEMPLATE = 6181, 11_373


if __name__ == '__main__':
    unittest.main()
