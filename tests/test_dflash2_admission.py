"""Exercise the production DFlash2 code-preset reservation in a private registry."""
import json
import math
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest

from test_lifecycle import A, B, compile_admission, profile_gguf


class DFlash2Admission(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(dir=Path.home())
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name).resolve()
        cls.helper = cls.root / 'model-admission'
        compile_admission(cls.helper)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=self.root)
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.control = self.home / 'Models/LocalModels'
        self.hub = self.home / 'Models/Hub'
        self.hub.mkdir(parents=True)
        for name in ['installed', 'draft', 'spec', 'parallel', 'ctx']:
            (self.control / name).mkdir(parents=True)
        self.pair = self.control / 'draft' / A
        self.pair.write_text(B + '\n')
        self.spec = self.control / 'spec' / A
        self.env = dict(os.environ, HOME=str(self.home), CFFIXED_USER_HOME=str(self.home))
        # The MTP layer is not part of target replay. The explicit mask overrides interval=2.
        data = profile_gguf('qwen4exp', 16, extra_uint32={
            'block_count': 41, 'nextn_predict_layers': 1, 'full_attention_interval': 2,
            'hyper_connection.count': 4, 'ssm.inner_size': 4096, 'ssm.group_count': 16,
            'ssm.state_size': 128, 'ssm.time_step_rank': 32,
        })
        fields = []
        for name, kind, count, values in [('qwen4exp.attention.recurrent_layers', 7, 41, bytes([1, 1, 1, 0]*10 + [1])),
                                          ('qwen4exp.ple.layers', 5, 1, struct.pack('<i', 1))]:
            key = name.encode()
            fields.append(struct.pack('<Q', len(key)) + key + struct.pack('<IIQ', 9, kind, count) + values)
        self.install(A, data[:16] + struct.pack('<Q', struct.unpack_from('<Q', data, 16)[0] + len(fields))
                     + b''.join(fields) + data[24:])
        self.draft = dict(conv_kernel_size=2, conv_group_size=16, selector_rank=256, selector_top_k=16, block_size=8)
        self.install(B, profile_gguf('dflash', extra_uint32=self.draft))

    def install(self, model, data):
        path = self.hub / (model + '.gguf')
        path.write_bytes(data)
        (self.control / 'installed' / (model[4:] + '.json')).write_text(json.dumps({'path': str(path), 'sizes': [len(data)]}))

    def call(self, flag, *args, blocked=False):
        result = subprocess.run([self.helper, flag, A, *map(str, args)], env=self.env, capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, int(blocked), result.stdout + result.stderr)
        if blocked:
            self.assertTrue(result.stdout.startswith('blocked '), result.stdout)
        return result.stdout.splitlines()[0]

    def options(self, *candidates):
        return json.loads(self.call('--speculation-options', ' '.join(candidates)))

    def test_options_follow_target_heads_and_validated_pair_not_the_file_name(self):
        options = self.options(A, B, 'hub-missing')
        self.assertEqual(set(options['drafts']), {B})
        self.assertEqual(set(options['targetModes']), {'auto', 'off', 'ngram-only', 'mtp-k1', 'mtp-k2'})
        self.assertEqual(set(options['drafts'][B]['presets']), {'dflash2-p04', 'dflash2-code', 'dflash2-prob'})
        self.assertEqual(options['drafts'][B]['bytes'], (self.hub / (B + '.gguf')).stat().st_size)

        # A chat GGUF in a file named for a helper remains a target. Its
        # unfamiliar architecture still has verifiable tokenizer and KV data.
        self.pair.unlink()
        self.install(A, profile_gguf('new_arch'))
        renamed = self.hub / 'Qwen4-DFlash2-MTP.gguf'
        (self.hub / (A + '.gguf')).rename(renamed)
        (self.control / 'installed' / (A[4:] + '.json')).write_text(json.dumps({'path': str(renamed)}))
        self.assertEqual(self.call('--profile').split()[-1], 'ngram-simple')
        options = self.options(B)
        self.assertEqual(set(options['targetModes']), {'auto', 'off', 'ngram-only'})
        self.assertEqual(set(options['drafts'][B]['presets']), {'dflash2-p04', 'dflash2-prob'})

    def test_options_only_offer_admissible_pairs_and_presets(self):
        self.pair.unlink()
        simple, mismatch, unsized, missing, duplicate = (f'hub-aaaa{i}' for i in range(5))
        self.install(simple, profile_gguf('new_arch'))
        self.install(mismatch, profile_gguf('dflash2', token=b'y'))
        self.install(unsized, profile_gguf('new_arch', heads=0))
        self.install(missing, profile_gguf('dflash2'))
        (self.hub / (missing + '.gguf')).unlink()
        (self.control / 'installed' / (duplicate[4:] + '.json')).write_text(json.dumps({'path': str(self.hub / (A + '.gguf'))}))
        self.install(B, profile_gguf('dflash', extra_uint32={**self.draft, 'block_size': 4}))
        drafts = self.options(simple, mismatch, unsized, missing, duplicate, B)['drafts']
        self.assertEqual(set(drafts), {simple, B})
        self.assertFalse(drafts[simple]['specialized'])
        self.assertEqual(drafts[simple]['presets'], [])
        self.assertEqual(set(drafts[B]['presets']), {'dflash2-p04', 'dflash2-prob'})
        self.assertFalse(self.pair.exists())
        # The picker is advice only: changing the file still blocks the real start.
        self.pair.write_text(simple)
        self.install(simple, profile_gguf('new_arch', token=b'y'))
        self.assertIn('tokenizers', self.call('--preflight', blocked=True))

    def test_unreadable_metadata_cannot_enable_model_specific_modes(self):
        self.pair.unlink()
        self.install(A, struct.pack('<4sIQQ', b'GGUF', 3, 1, 0) + bytes(128))
        options = self.options(B)
        self.assertEqual(options['drafts'], {})
        self.assertEqual(set(options['targetModes']), {'auto', 'off', 'ngram-only'})
        self.assertEqual(self.call('--context-info').split()[-1], 'fixed')

    def test_mtp_requires_real_target_layers_and_sized_cache(self):
        self.pair.unlink()
        for layers, heads in [(0, 1), (8, 1), (9, 1), (1, 0)]:
            with self.subTest(layers=layers, heads=heads):
                self.install(A, profile_gguf('unfamiliar', heads=heads, extra_uint32={'nextn_predict_layers': layers}))
                self.assertEqual(self.call('--profile').split()[-1], 'ngram-simple')
                self.assertNotIn('mtp-k2', self.options()['targetModes'])
                self.spec.write_text('mtp-k2')
                self.assertIn('prediction heads', self.call('--preflight', blocked=True))
                self.spec.unlink()
        self.install(A, profile_gguf('unfamiliar', extra_uint32={'nextn_predict_layers': 1}))
        self.assertEqual(self.call('--profile').split()[-1], 'mtp')

    def test_specialized_drafter_is_not_a_standalone_chat_model(self):
        for architecture in ['dflash', 'dflash2', 'eagle3', 'dspark']:
            with self.subTest(architecture=architecture):
                self.install(B, profile_gguf(architecture))
                result = subprocess.run([self.helper, '--preflight', B], env=self.env, capture_output=True, text=True, timeout=5)
                self.assertEqual(result.returncode, 1)
                self.assertIn('draft helper', result.stdout)
                profile = subprocess.run([self.helper, '--profile', B], env=self.env, capture_output=True, text=True, timeout=5)
                self.assertEqual(profile.returncode, 1)
                self.assertTrue(profile.stdout.startswith('draft-only '), profile.stdout)
                self.assertEqual(self.call('--profile').split()[5], B)
                self.assertTrue(self.options(B)['drafts'][B]['specialized'])

    def test_replay_is_per_slot_not_per_context_token(self):
        # 30 recurrent layers, conv=8192; k=2048, v=4096, gate+beta=64; one 8192-wide PLE row.
        # Four extra F32 pending positions, NOT four full 128x4096 recurrent matrices.
        extra = 4 * 4 * (30 * (8192 + 2048 + 4096 + 64) + 8192)
        for slots, tokens in [(1, 4096), (4, 8192)]:
            # Compare the same pool, rather than letting Auto resize for replay.
            (self.control / 'ctx' / A).write_text(f'{tokens} q8\n')
            (self.control / 'parallel' / A).write_text(str(slots))
            self.spec.write_text('auto\n')
            auto = self.call('--profile').split()
            self.spec.write_text('dflash2-code\n')
            code = self.call('--profile').split()
            self.assertEqual(code[-1], 'draft-dflash2-code')
            self.assertEqual(code[1:-1], auto[1:-1])
            self.assertLess(abs(int(code[0]) - int(auto[0]) - slots * extra / 2**20), 1)
            self.assertEqual(float(self.call('--context-info').split()[7]), extra)

    def test_restart_preflight_charges_increment_before_acceptance(self):
        (self.control / 'ctx' / A).write_text('4096 q8\n')
        (self.control / 'parallel' / A).write_text('4')
        auto = int(self.call('--profile').split()[0])
        budget = math.floor(float(self.call('--context-info').split()[4]) * 1024)
        if budget <= auto:
            self.skipTest('machine budget cannot fit the existing draft-pair fixture')
        peer = budget - auto
        self.call('--preflight', peer)
        self.spec.write_text('dflash2-code\n')
        self.assertIn('exceed the model memory budget', self.call('--preflight', peer, blocked=True))

    def test_target_only_modes_release_external_draft_reservation(self):
        (self.control / 'ctx' / A).write_text('8192 q8\n')
        paired = int(self.call('--profile').split()[0])
        (self.hub / (B + '.gguf')).unlink()
        for mode, strategy in [('off', 'off'), ('ngram-only', 'ngram-simple'), ('mtp-k1', 'mtp-k1'), ('mtp-k2', 'mtp')]:
            with self.subTest(mode=mode):
                self.spec.write_text(mode + '\n')
                header = self.call('--profile').split()
                self.assertEqual((header[5], header[-1]), ('none', strategy))
                self.assertLess(int(header[0]), paired)
                self.assertEqual(self.pair.read_text().strip(), B)
        self.spec.unlink()
        self.assertIn('blocked', self.call('--profile', blocked=True))

    def test_explicit_algorithm_never_uses_silent_fallback(self):
        self.pair.unlink()
        for mode in ['dflash2-p04', 'dflash2-prob']:
            self.spec.write_text(mode)
            self.assertIn('paired DFlash2', self.call('--profile', blocked=True))
        self.install(A, profile_gguf('llama'))
        self.spec.write_text('mtp-k1')
        self.assertIn('prediction heads', self.call('--profile', blocked=True))
        self.spec.unlink()
        self.assertEqual(self.call('--profile').split()[-1], 'ngram-simple')

    def test_missing_or_unsized_pairs_fail_closed_only_for_code(self):
        self.spec.write_text('dflash2-code\n')
        self.pair.unlink()
        self.assertIn('paired DFlash2', self.call('--profile', blocked=True))
        self.pair.write_text(B)
        self.install(B, profile_gguf('llama'))
        self.assertIn('compatible draft', self.call('--preflight', blocked=True))
        self.install(B, profile_gguf('dflash', extra_uint32={**self.draft, 'block_size': 4}))
        self.assertIn('trained block', self.call('--profile', blocked=True))
        self.install(B, profile_gguf('dflash', extra_uint32=self.draft))
        for architecture in ['qwen4exp', 'llama']:
            self.install(A, profile_gguf(architecture))
            self.spec.write_text('dflash2-code\n')
            self.assertIn('switch speculative decoding to Auto', self.call('--profile', blocked=True))
            self.spec.write_text('auto\n')
            self.assertEqual(self.call('--profile').split()[-1], 'draft-dflash2')


if __name__ == '__main__':
    unittest.main()
