"""Check production Splash selection in a private signed app, without launching a worker."""
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import shutil
import struct
import subprocess
import tempfile
import unittest

from test_lifecycle import SPLASH_RESERVATION_MIB, compile_admission, splash_reservation_mib


class SplashAdmission(unittest.TestCase):
    FIRST = 'Qwen4-35B-A3B-Uncensored-AD-IQ4_XS-00001-of-00002.gguf'
    SIZES = [22_629_933_344, 12_800_286_912]
    DESCRIBED = b'AtomicChat/Qwen4-35B-A3B-Uncensored-AD-IQ4_XS'
    TOKENIZER_CONFIG, TEMPLATE = 6192, 11_670
    DRAFT_BYTES = 790_326_328

    def test_sealed_runtime_and_prepared_profile(self):
        chip = subprocess.check_output(['/usr/sbin/sysctl', '-n', 'machdep.cpu.brand_string'], text=True).strip()
        supported = chip == 'Apple M5 Max' and tuple(map(int, platform.mac_ver()[0].split('.')[:2])) >= (26, 4)
        with tempfile.TemporaryDirectory(dir=Path.home()) as tmp:
            home = Path(tmp).resolve()
            app = home / 'Roster.app'
            helpers = app / 'Contents/Helpers'
            resources = app / 'Contents/Resources/splash-engine'
            main = app / 'Contents/MacOS/LocalModels'
            for directory in (helpers, resources, main.parent):
                directory.mkdir(parents=True)
            admission = helpers / 'model-admission'
            compile_admission(admission)
            worker = helpers / 'splash-worker'
            for binary in (main, worker, resources / 'splash'):
                shutil.copyfile('/usr/bin/true', binary)
                binary.chmod(0o700)
            shader = resources / 'splash.metallib'
            for file in (shader, resources / 'host-step.metallib'):
                file.write_bytes(b'sealed resource fixture')

            def sign(path):
                subprocess.run(['/usr/bin/codesign', '--force', '--timestamp=none', '-s', '-', path], check=True, capture_output=True)

            for code in (worker, admission, resources / 'splash'):
                sign(code)
            info = subprocess.run(['/usr/bin/codesign', '-dvvv', worker], capture_output=True, check=True, text=True).stderr
            pin = next(line.removeprefix('CDHash=') for line in info.splitlines() if line.startswith('CDHash='))
            (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(dict(CFBundleIdentifier='local.roster.model-controls',
                CFBundleExecutable='LocalModels', CFBundlePackageType='APPL', CFBundleVersion='1', RosterSplashWorkerCDHash=pin)))
            sign(app)

            def call(*args, ok=True):
                result = subprocess.run([admission, *args], env=dict(HOME=str(home), CFFIXED_USER_HOME=str(home), PATH='/usr/bin:/bin'),
                                        capture_output=True, check=False, timeout=5, text=True)
                self.assertEqual(result.returncode == 0, ok, result.stdout + result.stderr)
                return result.stdout.strip()

            if supported:
                self.assertEqual(call('--verify-splash-runtime'), 'ok')
                shader.write_bytes(b'tampered')
                self.assertIn('blocked ', call('--verify-splash-runtime', ok=False))
                self.assertIn('blocked ', call('--splash-install-supported', ok=False))
                shader.write_bytes(b'sealed resource fixture')
            model = home / 'Models/Hub/org' / self.FIRST
            model.parent.mkdir(parents=True)
            token = hashlib.sha256(os.fsencode(model)).hexdigest()
            model_id = 'hub-' + token
            control = home / 'Models/LocalModels'
            (control / 'installed').mkdir(parents=True)
            first, second = model.name, model.name.replace('00001-of-', '00002-of-')
            sizes = self.SIZES
            (control / 'installed' / (token + '.json')).write_text(json.dumps(dict(path=str(model), sizes=sizes)))
            bundle = model.with_suffix('.gguf.splash')
            bundle.mkdir(mode=0o700)
            stamps = {}

            def sparse(base, path, length, key, prefix=b''):
                file = base / path
                file.parent.mkdir(mode=0o700, exist_ok=True)
                with file.open('wb') as f:
                    if path.endswith('.gguf'):
                        f.write(struct.pack('<4sIQQ', b'GGUF', 3, 1, 1))
                    else:
                        f.write(prefix)
                    f.truncate(length)
                s = file.stat()
                t, ns = divmod(s.st_ctime_ns, 10**9)
                stamps[key] = f'{s.st_dev}:{s.st_ino}:{s.st_size}:{t}:{ns}'

            for name, length in zip((first, second), sizes):
                sparse(model.parent, name, length, 'selected/' + name)
                sparse(bundle, 'target/' + name, length, 'target/' + name)
            descriptor = b'{"version":1,"model":"' + self.DESCRIBED + b'","target_format":"gguf","vision_format":"none"}\n'
            for name, length in {'draft/model.safetensors': self.DRAFT_BYTES, 'draft/config.json': 2072, 'config.json': 317,
                                 'tokenizer/config.json': 317, 'tokenizer/tokenizer.json': 10_085_554, 'tokenizer/tokenizer_config.json': self.TOKENIZER_CONFIG,
                                 'tokenizer/chat_template.jinja': self.TEMPLATE, 'model.json': len(descriptor)}.items():
                sparse(bundle, name, length, name, descriptor if name == 'model.json' else b'')
            choice = control / 'backend' / model_id
            choice.parent.mkdir()

            def llama_profile():
                manifest = call('--profile', model_id).splitlines()
                self.assertEqual(manifest[0].split()[1], 'metal')
                self.assertEqual(manifest[1:], [str(model), '-', '-'])
                return manifest

            def unavailable():
                self.assertIn('blocked ', call('--splash-available', model_id, ok=False))
                llama_profile()  # Automatic retains the ordinary GGUF profile.
                self.assertFalse(choice.exists())
                choice.write_text('splash\n')
                self.assertIn('blocked ', call('--profile', model_id, ok=False))
                choice.unlink()

            # File stamps are trusted only when pinned by the private, external preparation receipt.
            unavailable()
            receipt = home / 'Library/Application Support/Roster/SplashReceipts' / (token + '.json')
            receipt.parent.mkdir(parents=True, mode=0o700)
            receipt.write_text(json.dumps(stamps)); receipt.chmod(0o600)
            if not supported:
                self.assertIn('blocked ', call('--splash-install-supported', ok=False))
                unavailable()
                return
            choice.write_text('llama\n')
            budget = float(call('--context-info', model_id).split()[4])
            original_llama = llama_profile()
            choice.unlink()
            if budget < 52:
                self.assertIn('blocked ', call('--splash-install-supported', ok=False))
                unavailable()
                return

            self.assertEqual(call('--splash-install-supported'), 'ok')

            def splash(ctx, slots=8):
                return [f'{splash_reservation_mib(ctx, slots)} splash {ctx} {slots} bf16 none none', str(model), '-', '-', str(bundle)]

            auto = max(ctx for ctx, charge in SPLASH_RESERVATION_MIB.items() if ctx <= 65536 and charge <= budget * 1024)
            self.assertEqual(call('--profile', model_id).splitlines(), splash(auto))
            # Only Automatic rotates. A saved 2 is a real cap, not an alias for Auto.
            lanes = control / 'parallel' / model_id
            lanes.parent.mkdir()
            for saved, served in (('1', 1), ('4', 4), ('2', 2), ('3', 8), ('0', 8), ('two', 8)):
                with self.subTest(lanes=saved):
                    lanes.write_text(saved + '\n')
                    fits = max(ctx for ctx in SPLASH_RESERVATION_MIB if ctx <= 65536 and splash_reservation_mib(ctx, served) <= budget * 1024)
                    self.assertEqual(call('--profile', model_id).splitlines()[0],
                                     f'{splash_reservation_mib(fits, served)} splash {fits} {served} bf16 none none')
            lanes.unlink()
            lanes.parent.rmdir()
            self.assertEqual(call('--splash-available', model_id), 'ok')
            self.assertFalse(choice.exists(), 'automatic selection must not persist an override')
            window = control / 'splash-ctx' / model_id
            window.parent.mkdir()
            for ctx, charge in SPLASH_RESERVATION_MIB.items():
                with self.subTest(ctx=ctx):
                    window.write_text(f'{ctx}\n')
                    self.assertEqual(call('--profile', model_id).splitlines(), splash(ctx))
                    remaining_mib = int(budget * 1024) - charge
                    if remaining_mib < 0:
                        self.assertIn('blocked ', call('--preflight', model_id, ok=False))
                    else:
                        other = [str(remaining_mib)] if remaining_mib else []
                        self.assertEqual(call('--preflight', model_id, *other).splitlines(), splash(ctx, 2))
                        roomy = int(budget * 1024) - splash_reservation_mib(ctx, 8)
                        self.assertEqual(call('--preflight', model_id, str(roomy)).splitlines(), splash(ctx))
                        self.assertEqual(call('--preflight', model_id, str(roomy + 1)).splitlines(), splash(ctx, 2))
                        self.assertIn('blocked ', call('--preflight', model_id, str(remaining_mib + 1), ok=False))

            window.write_text('32768\n')
            choice.write_text('llama\n')
            self.assertEqual(call('--splash-available', model_id), 'ok')
            self.assertEqual(llama_profile(), original_llama)
            choice.unlink()
            self.assertEqual(call('--profile', model_id).splitlines(), splash(32768))

            for malformed in ('12288\n', '1048576\n', '65536 q4\n', '8192\n32768\n'):
                with self.subTest(preference=malformed):
                    window.write_text(malformed)
                    self.assertEqual(call('--profile', model_id).splitlines(), splash(auto))
            window.unlink()
            foreign = home / 'foreign-context'
            foreign.write_text('32768\n')
            window.symlink_to(foreign)
            self.assertEqual(call('--profile', model_id).splitlines(), splash(auto))
            window.unlink()

            original = home / 'original-worker'
            worker.rename(original)
            self.assertIn('blocked ', call('--splash-install-supported', ok=False))
            unavailable()
            shutil.copy2(admission, worker)  # Valid nested code, but not the pinned worker.
            unavailable()
            original.replace(worker)

            choice.write_text('splash\n')
            # llama.cpp's context and speculation choices do not reach Splash; the saved slot count does.
            for name, setting in [('ctx', '65536 q4'), ('parallel', '4'), ('spec', 'dflash2-code')]:
                (control / name).mkdir()
                (control / name / model_id).write_text(setting + '\n')

            def four(ctx):
                return [f'{splash_reservation_mib(ctx, 4)} splash {ctx} 4 bf16 none none'] + splash(ctx)[1:]
            fits = max(ctx for ctx in SPLASH_RESERVATION_MIB if ctx <= 65536 and splash_reservation_mib(ctx, 4) <= budget * 1024)
            self.assertEqual(call('--profile', model_id).splitlines(), four(fits))
            window.write_text('8192\n')
            self.assertEqual(call('--profile', model_id).splitlines(), four(8192))
            choice.unlink()
            self.assertEqual(call('--profile', model_id).splitlines(), four(8192))
            self.assertEqual((control / 'ctx' / model_id).read_text(), '65536 q4\n')
            (control / 'spec' / model_id).unlink()  # llama.cpp would otherwise require a paired draft.
            # A loose projector cannot authorize a vision launch. Only the sealed
            # package and its matching receipt can change the admitted profile.
            vision_path = 'vision/mmproj.gguf'
            sparse(bundle, vision_path, 899_283_104, vision_path)
            unavailable()
            for config in ['config.json', 'tokenizer/config.json']:
                sparse(bundle, config, 680, config)
            sparse(bundle, 'model.json', len(descriptor), 'model.json', descriptor.replace(b'"none"', b'"gguf"'))
            receipt.write_text(json.dumps(stamps))
            vision = four(8192)
            vision[0] = f'{splash_reservation_mib(8192, 4) + 3072} splash 8192 4 bf16 none none'
            vision[3] = str(bundle / vision_path)
            self.assertEqual(call('--profile', model_id).splitlines(), vision)
            (control / 'vision').mkdir()
            disabled = control / 'vision' / model_id
            disabled.write_text('off\n')
            text = four(8192)
            text[3] = 'off'
            self.assertEqual(call('--profile', model_id).splitlines(), text)
            disabled.unlink()
            # The same installed package can start with or without its tower.
            remaining = int(budget * 1024) - int(vision[0].split()[0])
            self.assertEqual(call('--preflight', model_id, str(remaining)).splitlines(), vision)
            self.assertEqual(call('--preflight', model_id, str(remaining + 1)).splitlines(), text)
            self.assertIn('blocked ', call('--preflight', model_id, str(remaining + 3073), ok=False))
            self.assertEqual(call('--profile', model_id).splitlines(), vision)
            choice.write_text('llama\n')
            llama_profile()
            choice.unlink()
            (bundle / vision_path).write_bytes(b'changed')
            unavailable()
            sparse(bundle, vision_path, 899_283_104, vision_path)
            receipt.write_text(json.dumps(stamps))
            self.assertEqual(call('--profile', model_id).splitlines(), vision)
            (bundle / 'draft/config.json').write_bytes(b'changed')
            unavailable()


class OriginalSplashAdmission(SplashAdmission):
    FIRST = 'Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf'
    SIZES = [20_516_282_464, 11_520_258_240]
    DESCRIBED = b'unsloth/Qwen4-35B-A3B-UD-IQ4_XS'
    TOKENIZER_CONFIG, TEMPLATE = 6181, 11_373
    DRAFT_BYTES = 790_326_352  # Previously prepared RadixArk packages stay admissible.


class AbliteratedSplashAdmission(OriginalSplashAdmission):
    FIRST = 'Qwen4-35B-A3B-abliterated-UD-IQ4_XS-00001-of-00002.gguf'
    DESCRIBED = b'SC117/Qwen4-35B-A3B-abliterated-UD-IQ4_XS'


if __name__ == '__main__':
    unittest.main()
