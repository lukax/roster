"""Run with python3 tests/test_mlx_qwen4.py /path/to/mlx-worker. No downloads.

A sparse two-layer checkpoint retains Qwen4's real output head and HC geometry.
The target cycles a -> b -> z -> a. Token z is outside the accelerated draft
vocabulary, so the verifier has to reject proposals and roll back both caches.
"""
import http.client
import json
import math
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time

from bench_dflash import request


CHAT = '/v1/chat/completions'


def checkpoint(folder):
    width, vocab = 2048, 248320
    text = dict(hidden_size=width, vocab_size=vocab, num_hidden_layers=2,
                num_attention_heads=1, num_key_value_heads=1, head_dim=64,
                full_attention_interval=2, rms_norm_eps=1e-6, eos_token_id=1,
                rope_parameters={'rope_theta': 10000}, num_experts=256, num_experts_per_tok=8,
                moe_intermediate_size=8, shared_expert_intermediate_size=64,
                linear_num_key_heads=1, linear_num_value_heads=1, linear_key_head_dim=64,
                linear_value_head_dim=64, linear_conv_kernel_dim=4, hc_count=4, hc_lowrank=256,
                indexer_n_heads=1, indexer_kv_heads=1, indexer_head_dim=64, indexer_budget=512,
                indexer_compress_ratio=4, ngram_size=2, heads_per_ngram=1,
                ngram_vocab_size_base=64, ple_embed_dim=64, ple_layer_ids=[])
    config = dict(model_type='qwen4_moe', text_config=text, eos_token_id=1,
                  quantization={'bits': 8, 'group_size': 64, 'mode': 'affine',
                                'lm_head': {'bits': 6, 'group_size': 64, 'mode': 'affine'}})
    tokens = {'<unk>': 0, '<eos>': 1, 'a': 2, 'b': 3, 'c': 4, 'e': 5, 'z': 50000}
    tokenizer = dict(model=dict(type='BPE', vocab=tokens, merges=[]), added_tokens=[],
                     pre_tokenizer=dict(type='WhitespaceSplit'))
    template = '{% for m in messages %}{{ m.content }}{% endfor %}'
    options = dict(tokenizer_class='GPT2Tokenizer', unk_token='<unk>', eos_token='<eos>', chat_template=template)
    for name, value in [('config', config), ('tokenizer', tokenizer), ('tokenizer_config', options)]:
        (folder / (name + '.json')).write_text(json.dumps(value))

    header, writes = {}, []
    size = 0
    one = b'\x80\x3f'  # BF16

    def tensor(key, shape, fill=None, dtype='BF16'):
        nonlocal size
        start = size
        size += math.prod(shape) * (2 if dtype == 'BF16' else 4)
        header[key] = dict(shape=shape, dtype=dtype, data_offsets=[start, size])
        if fill:
            writes.append((start, fill * math.prod(shape)))
        return start

    def mixer(prefix, final=False):
        tensor(prefix + '.hc_norm.weight', [8192], one)
        tensor(prefix + '.input_mix_weight_down.weight', [256 if final else 260, 8192])
        tensor(prefix + '.input_mix_weight_up.weight', [8192, 64], dtype='U32')
        tensor(prefix + '.input_mix_weight_up.scales', [8192, 4], one)
        tensor(prefix + '.input_mix_weight_up.biases', [8192, 4])

    embed = tensor('model.embed_tokens.weight', [vocab, width])
    head = tensor('lm_head.weight', [vocab, 384], dtype='U32')
    scales = tensor('lm_head.scales', [vocab, 32])
    tensor('lm_head.biases', [vocab, 32])
    for i, token in enumerate('abzc'):
        writes.append((embed + (tokens[token] * width + i) * 2, one))
    writes.append((embed + (tokens['e'] * width + 6) * 2, one))
    for token, word in [('b', 8), ('z', 8 << 6 | 4 << 24), ('a', 8 << 12 | 1 << 18), ('<eos>', 8 << 36)]:
        writes.append((head + tokens[token] * 384 * 4, struct.pack('<Q', word)))
        writes.append((scales + tokens[token] * 64, one))
    for prefix in ('model', 'mtp'):
        mixer(prefix + '.hyper_connection_mixer', final=True)
    tensor('mtp.pre_fc_norm_embedding.weight', [width], one)
    tensor('mtp.pre_fc_norm_hidden.weight', [8192], one)
    tensor('mtp.fc_hidden.weight', [width, width])
    identity = tensor('mtp.fc_embedding.weight', [width, width])
    for i in range(4):
        writes.append((identity + 2 * i * (width + 1), one))
    for prefix in ('model.layers.0.', 'model.layers.1.', 'mtp.layers.0.'):
        mixer(prefix + 'attn_hyper_connection')
        mixer(prefix + 'mlp_hyper_connection')
        mlp = prefix + 'mlp.'
        tensor(mlp + 'gate.weight', [256, width])
        tensor(mlp + 'switch_mlp.gate_up_proj.weight', [256, 16, width])
        tensor(mlp + 'switch_mlp.down_proj.weight', [256, width, 8])
        tensor(mlp + 'shared_expert_gate.weight', [1, width])
        for proj in ('gate', 'up', 'down'):
            tensor(mlp + 'shared_expert.' + proj + '_proj.weight', [width, 64] if proj == 'down' else [64, width])
        if prefix == 'model.layers.0.':
            lin = prefix + 'linear_attn.'
            tensor(lin + 'conv1d.weight', [192, 4, 1])
            for proj, rows in [('qkv', 192), ('a', 1), ('b', 1), ('z', 64)]:
                tensor(lin + 'in_proj_' + proj + '.weight', [rows, width])
            tensor(lin + 'out_proj.weight', [width, 64])
            tensor(lin + 'norm.weight', [64], one)
            tensor(lin + 'dt_bias', [1])
            tensor(lin + 'A_log', [1])
        else:
            attn = prefix + 'self_attn.'
            for proj, rows in [('q', 128), ('k', 64), ('v', 64), ('indexer.index_qk', 128)]:
                tensor(attn + proj + '_proj.weight', [rows, width])
            output = tensor(attn + 'o_proj.weight', [width, 64])
            if prefix == 'model.layers.1.':
                # Uniform attention on earlier a's changes the prediction for c
                # from a to z. A stale or missing KV history changes the answer.
                value = header[attn + 'v_proj.weight']['data_offsets'][0]
                writes.append((value, one))
                writes.append((output + 4 * 64 * 2, struct.pack('<H', 0x3D00)))  # 1/32
            for name in ('q_norm', 'k_norm', 'indexer.q_layernorm', 'indexer.k_layernorm'):
                tensor(attn + name + '.weight', [64], one)
    encoded = json.dumps(header).encode()
    encoded += b' ' * (-len(encoded) % 8)
    with (folder / 'model.safetensors').open('wb') as out:
        out.write(struct.pack('<Q', len(encoded)) + encoded)
        base = out.tell()
        out.truncate(base + size)
        for offset, data in writes:
            out.seek(base + offset)
            out.write(data)


def exercise(port):
    prompt = 'a' * 256
    def body(text, limit):
        return dict(messages=[dict(role='user', content=text)], max_tokens=limit, temperature=0)

    def check(data, expected, cached):
        response = request(port, CHAT, data)
        choice, timing = response['choices'][0], response['timings']
        assert choice['message']['content'] == expected, choice
        assert choice['finish_reason'] == ('length' if expected else 'stop'), choice
        assert timing['roster_mtp_enabled'] and timing['predicted_n'] == len(expected), timing
        assert timing['cache_n'] == cached, timing

    # Empty draft cache, single-token suffix, then a normal speculative round.
    check(body('a', 1), 'b', 0)
    check(body('ab', 1), 'z', 1)
    check(body('abz', 6), 'abzabz', 2)
    check(body('e', 3), '', 0)
    check(body('ea', 3), 'bza', 1)

    # Cross a 128-row boundary twice, including a one-row final chunk.
    for size in (127, 128, 129):
        prefix = 'a' * size
        check(body(prefix, 1), 'b', 0)
        suffix = 'b' + 'a' * 127 + 'c'
        check(body(prefix + suffix, 6), 'zabzab', size)
        check(dict(body(prefix + suffix, 6), cache_prompt=False), 'zabzab', 0)

    first = 'bzabzabza'
    # The native sampler filters before temperature. Only the maximum is
    # inside this nucleus, even though scaling first would flatten the logits.
    # In fast mode the first draft cannot propose z; correction must supply it.
    sampled = dict(body(prompt, 9), temperature=64, top_p=0.05, cache_prompt=False)
    check(sampled, first, 0)
    check(body(prompt, 9), first, 0)
    history = prompt + first + 'c'
    turn = body(prompt, 6)
    turn['messages'] += [dict(role='assistant', content=first), dict(role='user', content='c')]
    check(turn, 'zabzab', 264)
    check(dict(body(history, 6), cache_prompt=False), 'zabzab', 0)
    check(body(prompt, 9), first, 0)
    check(body('b' * 256 + first + 'c', 6), 'abzabz', 0)
    conn = http.client.HTTPConnection('127.0.0.1', port, timeout=30)
    try:
        conn.request('POST', CHAT, json.dumps(dict(body(prompt, 9), stream=True)), {'Content-Type': 'application/json'})
        with conn.getresponse() as res:
            assert res.status == 200, res.read()
            data = [line[6:].strip() for line in res if line.startswith(b'data: ')]
            assert data.pop() == b'[DONE]'
            events = [json.loads(line) for line in data]
            assert ''.join(e['choices'][0]['delta'].get('content', '') for e in events) == first, events
            assert events[-1]['timings']['predicted_n'] == 9
    finally:
        conn.close()


def run(binary, folder, fast):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    env = dict(os.environ, ROSTER_SPECULATIVE='1', ROSTER_NGRAM_MAX_DRAFT='0', ROSTER_MTP_DRAFT_TOKENS='3')
    if fast is None:
        env.pop('ROSTER_QWEN4_FAST', None)
    else:
        env['ROSTER_QWEN4_FAST'] = str(fast)
    proc = subprocess.Popen([binary, '--model', str(folder), '--port', str(port), '--ctx-size', '512',
                             '--prefill-step-size', '128', '--kv-bits', '16'], env=env)
    try:
        deadline = time.monotonic() + 60
        while proc.poll() is None and time.monotonic() < deadline:
            try:
                if request(port, '/health', timeout=1)['status'] == 'ok':
                    break
            except (OSError, ValueError, http.client.HTTPException):
                pass
            time.sleep(.1)
        else:
            raise RuntimeError('MLX worker did not become ready')
        exercise(port)
        mode = 'default' if fast is None else f'ROSTER_QWEN4_FAST={fast}'
        print(f'Qwen4 MTP ({mode}): OK')
    finally:
        if proc.poll() is None:
            proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as directory:
        folder = Path(directory)
        checkpoint(folder)
        for fast in (None, 0, 1):
            run(sys.argv[1], folder, fast)
