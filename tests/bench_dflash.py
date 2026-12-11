"""Compare two llama-server builds with the same GGUF pair on fresh code prompts.

python3 tests/bench_dflash.py OLD_SERVER NEW_SERVER TARGET.gguf DRAFT.gguf NEW_OUTPUT_DIR
Optional --prompts FILE reads JSON lines with a `prompt` string (e.g. HumanEval).
No generated code is executed. Neither server is registered with Roster.
"""
import argparse
from contextlib import contextmanager
import hashlib
import http.client
import json
import math
from pathlib import Path
import socket
import statistics
import subprocess
import time


PROMPTS = (
    'Write a Swift function to merge overlapping integer ranges. Include tests for adjacent ranges.\n```swift\n',
    'Implement a stable, cancellable task queue in TypeScript. Include an ordering test.\n```typescript\n',
    'Write a Rust iterator that walks a rectangular matrix clockwise without repeating corners.\n```rust\n',
    'Implement a lazy Python decoder for CSV fields split across arbitrary input chunks.\n```python\n',
)


def request(port, path, body=None, timeout=90):
    conn = http.client.HTTPConnection('127.0.0.1', port, timeout=timeout)
    try:
        conn.request('GET' if body is None else 'POST', path,
                     None if body is None else json.dumps(body), {'Content-Type': 'application/json'})
        with conn.getresponse() as res:
            data = res.read()
            if res.status != 200:
                raise ValueError(f'{path}: HTTP {res.status}: {data[:500]!r}')
            return json.loads(data)
    finally:
        conn.close()


@contextmanager
def worker(binary, args, directory):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    command = [str(binary), '-m', str(args.target), '-md', str(args.draft), '--host', '127.0.0.1',
               '--port', str(port), '-np', '1', '-c', str(args.context), '-ngl', 'all', '-fa', 'on',
               '--no-cache-prompt', '--spec-type', 'draft-dflash2', '--spec-draft-n-max', str(args.depth),
               '--spec-draft-p-min', str(args.threshold)]
    (directory / 'argv.json').write_text(json.dumps(command))
    log_path = directory / 'worker.log'
    with log_path.open('wb') as log:
        proc = subprocess.Popen(command, stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + 90
            while proc.poll() is None and time.monotonic() < deadline:
                try:
                    if request(port, '/health', timeout=1).get('status') == 'ok':
                        break
                except (OSError, ValueError, http.client.HTTPException):
                    pass
                time.sleep(.1)
            else:
                raise RuntimeError(f'Worker did not become ready. See {log_path}')
            yield port
        finally:
            if proc.poll() is None:
                proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


def sample(port, prompt, n):
    start = time.monotonic()
    reply = request(port, '/completion', {'prompt': prompt, 'n_predict': n, 'temperature': 0,
                                         'seed': 42, 'cache_prompt': False, 'return_tokens': True})
    wall = time.monotonic() - start
    t, ids = reply['timings'], reply['tokens']
    if (t['cache_n'] != 0 or len(ids) != t['predicted_n'] or not ids
            or not (0 < t['predicted_ms'] and math.isfinite(t['predicted_per_second']))):
        raise ValueError(f'Unexpected cache use or token accounting: {t}')
    return {'timings': t, 'wall_seconds': wall, 'token_sha256': hashlib.sha256(json.dumps(ids).encode()).hexdigest()}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ('baseline', 'candidate', 'target', 'draft', 'out'):
        p.add_argument(name, type=Path)
    p.add_argument('--tokens', type=int, default=160)
    p.add_argument('--context', type=int, default=4096)
    p.add_argument('--depth', type=int, default=7)
    p.add_argument('--threshold', type=float, default=.4)
    p.add_argument('--prompts', type=Path)
    args = p.parse_args()
    prompts = list(PROMPTS)
    if args.prompts:
        with args.prompts.open() as f:
            prompts = [json.loads(line)['prompt'] for line in f if line.strip()]
    if not prompts or any(not isinstance(s, str) or not s.strip() for s in prompts):
        p.error('Expected non-empty prompt strings.')
    if not (1 <= args.depth <= 7 and 0 <= args.threshold <= 1 and 1 < args.tokens < args.context):
        p.error('Use 1–7 draft tokens, a threshold in [0,1], and an output cap below the context size.')
    args.out.mkdir(parents=True, exist_ok=False)
    (args.out / 'prompts.json').write_text(json.dumps(prompts, ensure_ascii=False))
    runs = []
    for i, label in enumerate(('baseline', 'candidate', 'candidate', 'baseline')):
        directory = args.out / f'{i}-{label}'
        directory.mkdir()
        with worker(getattr(args, label), args, directory) as port:
            sample(port, 'Write a function to count bytes in C.\n```c\n', 24)
            rows = [sample(port, prompt, args.tokens) for prompt in prompts]
        ms = sum(s['timings']['predicted_ms'] for s in rows)
        # The worker rate may exclude the first output token. Do not substitute n / predicted_ms.
        rate = sum(s['timings']['predicted_ms'] * s['timings']['predicted_per_second'] for s in rows) / ms
        proposed = sum(s['timings'].get('draft_n', 0) for s in rows)
        accepted = sum(s['timings'].get('draft_n_accepted', 0) for s in rows)
        if not proposed:
            raise ValueError(f'No speculative proposals observed; see {directory}')
        run = {'build': label, 'decode_tps': rate, 'accepted': accepted, 'proposed': proposed, 'samples': rows}
        runs.append(run)
        (directory / 'measure.json').write_text(json.dumps(run, indent=2))
        print(f'{label}: {rate:.1f} decode tok/s; accepted {accepted}/{proposed}', flush=True)
    rates = {b: statistics.median(r['decode_tps'] for r in runs if r['build'] == b) for b in ('baseline', 'candidate')}
    matched = sum(len({r['samples'][i]['token_sha256'] for r in runs}) == 1 for i in range(len(prompts)))
    print(f"Candidate / baseline: {rates['candidate'] / rates['baseline']:.3f}x; identical greedy token sequences: {matched}/{len(prompts)}")


if __name__ == '__main__':
    main()
