"""Price real private GGUF/MLX profiles against deterministic static limits; no GPU or worker."""
import json
import math
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest

from test_lifecycle import A, B, compile_admission, profile_gguf


K = 1024
MIB = K**2


class AutomaticContext(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(dir=Path.home())
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name).resolve()
        cls.helper = cls.root / 'model-admission'
        compile_admission(cls.helper, '-DADMISSION_TEST')

    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=self.root)
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.hub = self.home / 'Models/Hub'
        self.hub.mkdir(parents=True)
        self.control = self.home / 'Models/LocalModels'
        for name in ['installed', 'parallel', 'ctx', 'draft', 'spec']:
            (self.control / name).mkdir(parents=True)
        self.budget_mib = 96 * K

    def install(self, key, data):
        path = self.hub / (key + '.gguf')
        path.write_bytes(data)
        (self.control / 'installed' / (key[4:] + '.json')).write_text(json.dumps(dict(path=str(path), sizes=[len(data)])))
        return len(data)

    def mlx(self, **config):
        path = self.hub / 'mlx'
        path.mkdir(exist_ok=True)
        (path / 'config.json').write_text(json.dumps({'model_type': 'llama', 'max_position_embeddings': 131072, **config}))
        (path / 'part.safetensors').write_bytes(b'synthetic weight')
        (self.control / 'installed' / (A[4:] + '.json')).write_text(json.dumps(dict(path=str(path), backend='mlx', sizes=[16])))

    def run_helper(self, flag, *args, blocked=False):
        env = dict(os.environ, HOME=str(self.home), CFFIXED_USER_HOME=str(self.home), ADMISSION_TEST_METAL_GIB=str(self.budget_mib / K))
        result = subprocess.run([self.helper, flag, A, *map(str, args)], capture_output=True, text=True, env=env, timeout=3)
        self.assertEqual(result.returncode, int(blocked), result.stdout + result.stderr)
        if blocked:
            self.assertTrue(result.stdout.startswith('blocked '), result.stdout)
        return result.stdout.splitlines()[0].split()

    # Dense base: full weights plus the 5 GiB minimum overhead, including 8K
    # of full-precision target cache. Draft KV isn't quantized or credited.
    @staticmethod
    def cost(weights, kv, pool, multiplier, *, draft_kv=0, replay=0):
        delta = max(0, kv * (pool * multiplier - 8 * K)) + draft_kv * pool + replay
        return 5 * K * len(weights) + math.ceil((sum(weights) + delta) / MIB)

    def test_last_affordable_step_agrees_across_context_profile_and_preflight(self):
        weight = self.install(A, profile_gguf('llama', heads=8))
        self.assertEqual(self.run_helper('--profile')[1:5], ['metal', '131072', '2', 'q8'])
        kv = 8 * 8 * 128 * 4
        boundary = self.cost([weight], kv, 32*K, 0.55)
        self.budget_mib = boundary
        self.assertEqual(self.run_helper('--context-info')[1], str(32*K))
        self.assertEqual(self.run_helper('--profile')[:5], [str(boundary), 'metal', str(32*K), '1', 'q8'])
        self.assertEqual(self.run_helper('--preflight')[0], str(boundary))
        self.assertIn(self.run_helper('--admit', 'metal', boundary)[0], ('start', 'start-anyway'))
        self.run_helper('--preflight', 1, blocked=True)  # Peer reservations don't silently resize this model.
        (self.control / 'parallel' / A).write_text('4')
        self.assertEqual(self.run_helper('--context-info')[1], str(8*K))
        self.assertEqual(self.run_helper('--preflight')[:5], [str(boundary), 'metal', str(32*K), '4', 'q8'])
        (self.control / 'parallel' / A).unlink()
        # Raw estimate fits; the whole-MiB launch reservation does not.
        self.budget_mib -= 0.25
        self.assertEqual(self.run_helper('--profile')[2], str(31*K))

    def test_optional_concurrency_preserves_native_window_and_explicit_slots(self):
        weight = self.install(A, profile_gguf('new_arch', heads=8, context_length=65519))
        kv = 8 * 8 * 128 * 4
        slots = self.control / 'parallel' / A
        pair = self.cost([weight], kv, 2 * 65519, 0.55)
        single = self.cost([weight], kv, 65519, 0.55)
        self.assertEqual(self.run_helper('--preflight')[:5], [str(pair), 'metal', '131038', '2', 'q8'])
        self.assertEqual(self.run_helper('--context-info')[1], '65519')
        self.assertFalse(slots.exists())
        slots.write_text('1\n')
        self.assertEqual(self.run_helper('--preflight')[:5], [str(single), 'metal', '65519', '1', 'q8'])
        slots.unlink()
        for self.budget_mib in (pair, pair - 1):
            # No margin or no fit: skip concurrency, don't halve the window.
            self.assertEqual(self.run_helper('--profile')[:5], [str(single), 'metal', '65519', '1', 'q8'])

    def test_precision_tracks_cost_and_headroom_not_architecture(self):
        weight = self.install(A, profile_gguf('new_arch', heads=8, context_length=8192))
        self.budget_mib = self.cost([weight], 32768, 8192, 1)
        self.assertEqual(self.run_helper('--preflight')[2:5], ['8192', '1', 'f16'])
        weight = self.install(A, profile_gguf('new_arch', heads=8, context_length=16384))
        self.budget_mib = self.cost([weight], 32768, 16384, 0.55)
        self.assertEqual(self.run_helper('--preflight')[2:5], ['16384', '1', 'q8'])
        self.budget_mib = 96*K
        full = self.cost([weight], 32768, 2*16384, 1)
        self.assertEqual(self.run_helper('--preflight')[:5], [str(full), 'metal', '32768', '2', 'f16'])
        ctx = self.control / 'ctx' / A
        ctx.write_text('16384 q8\n')
        self.assertEqual(self.run_helper('--preflight')[2:5], ['32768', '2', 'q8'])
        ctx.write_text('32768 q4\n')
        self.assertEqual(self.run_helper('--preflight')[2:7], ['32768', '1', 'q4', 'none', '2:16384'])
        (self.control / 'parallel' / A).write_text('2\n')
        self.assertEqual(self.run_helper('--preflight')[2:7], ['65536', '2', 'q4', 'none', '2:16384'])

    def test_nonfitting_base_and_explicit_context_are_not_optimized_away(self):
        weight = self.install(A, profile_gguf('llama', heads=8))
        self.budget_mib = 4*K
        self.assertEqual(self.run_helper('--profile')[:5], [str(5*K + 1), 'metal', '4096', '1', 'f16'])
        self.run_helper('--preflight', blocked=True)
        self.assertEqual(self.run_helper('--admit', 'metal', 5*K + 1)[0], 'blocked')
        self.budget_mib = self.cost([weight], 32768, 24*K, 0.55)
        ctx = self.control / 'ctx' / A
        ctx.write_text('131072 q4\n')
        self.assertEqual(self.run_helper('--context-info')[1], str(24*K))
        self.assertEqual(self.run_helper('--profile')[1:5], ['metal', '131072', '1', 'q4'])
        self.run_helper('--preflight', blocked=True)
        self.assertEqual(ctx.read_text(), '131072 q4\n')

    def test_short_gguf_native_limit_survives_missing_cache_geometry(self):
        self.install(A, profile_gguf('llama', heads=0, context_length=1536))
        info = self.run_helper('--context-info')
        self.assertEqual((info[0], info[1], info[6]), ('1536', '1536', 'fixed'))
        self.assertEqual(self.run_helper('--profile')[2:5], ['1536', '1', 'f16'])

    def test_tokenizer_larger_than_metadata_read_chunk(self):
        self.install(A, profile_gguf('llama', token=b'x' * 160000, context_length=32768))
        self.assertEqual(self.run_helper('--profile')[1:5], ['metal', '65536', '2', 'f16'])

    def test_unaligned_gguf_cache_is_priced_at_full_precision(self):
        weight = self.install(A, profile_gguf('llama', heads=8, extra_uint32={'embedding_length': 8 * 80}))
        self.budget_mib = self.cost([weight], 8 * 8 * 80 * 4, 32*K, 1)
        info = self.run_helper('--context-info')
        self.assertEqual((info[1], info[6]), (str(32*K), 'adjustable-f16'))
        self.assertEqual(self.run_helper('--preflight')[:5], [str(self.budget_mib), 'metal', str(32*K), '1', 'f16'])
        (self.control / 'ctx' / A).write_text('16384 q8\n')
        self.assertEqual(self.run_helper('--profile')[1:5], ['metal', '16384', '1', 'f16'])

    def test_draft_weights_cache_and_per_slot_replay_reduce_auto_context(self):
        target = self.install(A, profile_gguf('qwen4exp', heads=8, extra_uint32={
            'ssm.inner_size': 4096, 'ssm.group_count': 16, 'ssm.state_size': 128, 'ssm.time_step_rank': 32,
            'hyper_connection.count': 4, 'full_attention_interval': 2}))
        draft = self.install(B, profile_gguf('dflash', extra_uint32={
            'conv_kernel_size': 2, 'conv_group_size': 16, 'selector_rank': 256, 'selector_top_k': 16, 'block_size': 8}))
        (self.control / 'draft' / A).write_text(B)
        (self.control / 'parallel' / A).write_text('4')
        kv, draft_kv = 4 * 8 * 128 * 4, 8 * 128 * 4
        self.budget_mib = self.cost([target, draft], kv, 32*K, 0.55, draft_kv=draft_kv)
        self.assertEqual(self.run_helper('--preflight')[:5], [str(self.budget_mib), 'metal', str(32*K), '4', 'q8'])
        (self.control / 'spec' / A).write_text('dflash2-code')
        replay = 4 * 16 * (8192 + 2048 + 4096 + 64)
        info = self.run_helper('--context-info')
        self.assertEqual((info[1], float(info[7])), (str(7*K), replay))
        adjusted = self.cost([target, draft], kv, 28*K, 0.55, draft_kv=draft_kv, replay=4*replay)
        self.assertEqual(self.run_helper('--preflight')[:5], [str(adjusted), 'metal', str(28*K), '4', 'q8'])

    def test_mlx_uses_effective_cache_and_one_slot(self):
        (self.control / 'parallel' / A).write_text('4')
        for model, width, mode in [('llama', 128, 'q8'), ('llama', 80, 'f16'), ('qwen4_moe', 128, 'f16')]:
            with self.subTest(model=model, width=width):
                self.mlx(model_type=model, num_hidden_layers=8, num_key_value_heads=8, head_dim=width)
                self.budget_mib = self.cost([16], 8 * 8 * width * 4, 32*K, 0.55 if mode == 'q8' else 1)
                self.assertEqual(self.run_helper('--context-info')[1], str(32*K))
                self.assertEqual(self.run_helper('--preflight')[:5], [str(self.budget_mib), 'mlx', str(32*K), '1', mode])

    def test_fixed_unknown_mlx_and_short_native_ceiling(self):
        (self.control / 'ctx' / A).write_text('65536 q8\n')
        (self.control / 'parallel' / A).write_text('4')
        for trained in [131072, 1536]:
            self.mlx(max_position_embeddings=trained)  # No KV geometry.
            tokens = str(min(trained, 8192))
            info = self.run_helper('--context-info')
            self.assertEqual((info[0], info[1], info[6]), (str(trained), tokens, 'fixed'))
            self.assertEqual(self.run_helper('--profile')[1:5], ['mlx', tokens, '1', 'f16'])
        (self.control / 'ctx' / A).unlink()
        self.mlx(max_position_embeddings=18433, num_hidden_layers=8, num_key_value_heads=8, head_dim=128)
        self.assertEqual(self.run_helper('--profile')[1:5], ['mlx', '18433', '1', 'f16'])

    def install_sampling(self, fields):
        data = profile_gguf('unknown_arch')
        count = struct.unpack_from('<Q', data, 16)[0]
        encoded = []
        for key, fmt, value in fields:
            name = ('general.sampling.' + key).encode()
            kind = {'f': 6, 'd': 12, '?': 7}[fmt]
            encoded.append(struct.pack('<Q', len(name)) + name + struct.pack('<I' + fmt, kind, value))
        self.install(A, data[:16] + struct.pack('<Q', count + len(encoded)) + b''.join(encoded) + data[24:])

    def test_gguf_sampling_uses_publisher_distribution_and_validates_every_field(self):
        base = [('temp', 'f', 0.6), ('top_p', 'd', 0.95)]
        self.install_sampling(base)
        self.assertEqual(self.run_helper('--sampling-defaults'), ['0.60', '0.95', '0.00', '1.00'])
        self.install_sampling(base + [('min_p', 'd', 0.015), ('penalty_repeat', 'f', 1.1)])
        self.assertEqual(self.run_helper('--sampling-defaults'), ['0.60', '0.95', '0.015', '1.10'])
        for fields in ([], base[:1], base + [base[0]], base + [('min_p', '?', True)],
                       base + [('min_p', 'f', math.nan)], base + [('penalty_repeat', 'd', math.inf)],
                       base + [('min_p', 'f', -0.01)], base + [('penalty_repeat', 'f', 0.4)],
                       [('temp', 'd', 2.1), base[1]], [base[0], ('top_p', 'f', 1.01)]):
            with self.subTest(fields=fields):
                self.install_sampling(fields)
                self.assertEqual(self.run_helper('--sampling-defaults'), ['default'])
        self.assertEqual(self.run_helper('--context-info')[6], 'adjustable')

    def test_mlx_generation_config_is_optional_typed_bounded_and_local(self):
        self.mlx(temperature=0.2, top_p=0.8)
        config = self.hub / 'mlx' / 'generation_config.json'
        self.assertEqual(self.run_helper('--sampling-defaults'), ['default'])
        settings = dict(temperature=0.72, top_p=0.92, repetition_penalty=1.12, min_p=0.005, do_sample=True)
        config.write_text(json.dumps(settings))
        self.assertEqual(self.run_helper('--sampling-defaults'), ['0.72', '0.92', '0.005', '1.12'])
        for bad in [dict(do_sample=False), dict(temperature=True), dict(top_p='0.8'), dict(min_p=1.5),
                    dict(repetition_penalty=0), dict(temperature=-0.6), dict(top_p=None)]:
            with self.subTest(bad=bad):
                config.write_text(json.dumps({**settings, **bad}))
                self.assertEqual(self.run_helper('--sampling-defaults'), ['default'])
        config.write_text(json.dumps(settings) + ' ' * 65536)
        self.assertEqual(self.run_helper('--sampling-defaults'), ['default'])
        other = self.home / 'publisher.json'
        other.write_text(json.dumps(settings))
        config.unlink()
        config.symlink_to(other)
        self.assertEqual(self.run_helper('--sampling-defaults'), ['default'])
        config.unlink()
        os.link(other, config)
        self.assertEqual(self.run_helper('--sampling-defaults'), ['default'])
        config.unlink()
        os.mkfifo(config)
        self.assertEqual(self.run_helper('--sampling-defaults'), ['default'])
        self.assertEqual(self.run_helper('--profile')[1:5], ['mlx', '8192', '1', 'f16'])


if __name__ == '__main__':
    unittest.main()
