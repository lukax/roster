"""Compare the two signed Roster helpers on single-stream uncensored-Qwen4 code.

Run on an idle M5 Max with an admitted model and prepared Splash sidecar. Never
register a worker, stop another job, execute a completion, or save response text.
"""
import argparse
import ast
from contextlib import contextmanager
import hashlib
import http.client
import json
import math
import os
from pathlib import Path
import socket
import statistics
import subprocess
import time

from bench_dflash import request

# New, original contracts; keep all answers including length stops.
TASKS = (
    ('segment_tolls', 'Sum integer tolls on a half-open route with overlapping tariff intervals. Report the first uncovered segment and reject reversed endpoints.'),
    ('merge_credits', 'Merge expiring credit lots and dated debits, spending the soonest-expiring credit first. Return the first uncovered debit or the remaining lots.'),
    ('tile_offsets', 'Compute viewport offsets for a ragged grid of integer tile sizes with gutters. Preserve empty rows and reject negative dimensions.'),
    ('zip_ranges', 'Lazily zip two run-length encoded streams without expanding either. Include mismatched total lengths and zero-length runs.'),
    ('book_window', 'Find the earliest half-open shared booking window across sorted provider calendars with cleanup gaps after each booking.'),
    ('first_alias', 'Resolve chained case-insensitive aliases, preserving the first spelling. Return the alias cycle when no terminal name exists.'),
    ('settle_ticks', 'Distribute integer ticks across weighted phases. Carry signed rounding debt across successive batches and keep the exact cumulative total.'),
    ('local_gaps', 'Merge out-of-order sequence-number ranges within a bounded window and yield the missing intervals, including gaps at the edges.'),
)
# Deliberately predictable, fresh scaffolding; report separately from algorithmic code.
SCAFFOLD = (
    ('encode_checkpoints', 'Convert checkpoint dictionaries to rows with keys name, offset, enabled. Supply explicit defaults for missing values, preserve input order, and leave the inputs unchanged.'),
    ('group_invoices', 'Group invoice dictionaries by customer ID; for each customer return count and total integer cents. Skip cancelled invoices and handle empty input.'),
    ('make_sensor_rows', 'Convert triples of sensor ID, Celsius and humidity into dictionaries. Add Fahrenheit rounded to one decimal and reject humidity outside 0 to 100.'),
    ('parse_seat_labels', 'Parse labels such as 14C into row number and uppercase seat letter, preserving order. Reject empty labels, row zero and invalid letters; accept lowercase input.'),
)


@contextmanager
def worker(args, label, folder):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0)); port = sock.getsockname()[1]
    splash = label == 'splash'
    exe = args.app / 'Contents/Helpers' / ('splash-worker' if splash else 'llama-server')
    cmd = [str(exe), '--model', str(args.target), '--host', '127.0.0.1', '--port', str(port), '--alias', 'bench', '--ctx-size', str(args.context)]
    env = dict(os.environ, ROSTER_RESERVATION_MIB=str(args.reservation_mib))
    if splash:
        cmd += ['--package', str(args.target) + '.splash', '--sleep-idle-seconds', '-1']
    else:
        cmd += ['--model-draft', str(args.draft), '--spec-type', 'ngram-simple,draft-dflash2', '--spec-draft-p-min', '0.4', '--spec-draft-n-max', '7', '-np', '1', '-ngl', 'all', '-fa', 'on', '--no-cache-prompt']
        env['GGML_METAL_K512_MIN_ROWS'] = '2'
    (folder / 'argv.json').write_text(json.dumps(cmd))
    with (folder / 'stderr.log').open('wb') as log:
        proc = subprocess.Popen(cmd, stdout=log, stderr=log, env=env)
        try:
            until = time.monotonic() + 180
            while proc.poll() is None and time.monotonic() < until:
                try:
                    models = request(port, '/v1/models', timeout=2)['data']
                    if len(models) == 1 and models[0]['id'] == 'bench' and request(port, '/health', timeout=2).get('status') == 'ok':
                        break
                except (OSError, ValueError, KeyError, http.client.HTTPException):
                    pass
                time.sleep(.15)
            else:
                raise RuntimeError(f'{label} did not become ready; see {folder}/stderr.log')
            yield port
        finally:
            proc.terminate()
            try: proc.wait(15)
            except subprocess.TimeoutExpired:
                proc.kill(); proc.wait()

def generate(port, prompt, cap, name=None):
    body = dict(model='bench', messages=[dict(role='user', content=prompt)], max_tokens=cap,
                stream=False, temperature=0, seed=713, cache_prompt=False,
                reasoning_effort='none', chat_template_kwargs={'enable_thinking': False})
    start = time.monotonic(); reply = request(port, '/v1/chat/completions', body, timeout=180); wall = time.monotonic() - start
    choice = reply['choices'][0]; msg = choice['message']; text = msg['content']; t = reply['timings']
    if not text or msg.get('reasoning_content') or '<think>' in text or '</think>' in text:
        raise ValueError('Expected a visible, non-thinking answer')
    if not (0 < reply['usage']['completion_tokens'] == t['predicted_n'] <= cap and
            (name is None or (t['predicted_ms'] > 0 and math.isfinite(t['predicted_per_second']) and t['predicted_per_second'] > 0))):
        raise ValueError('Missing or inconsistent engine counters')
    code = text.split('```python', 1)[-1].split('```', 1)[0].strip()
    try: tree = ast.parse(code)
    except SyntaxError: complete = False
    else: complete = any(isinstance(node, ast.FunctionDef) and node.name == name for node in tree.body)
    return dict(timings=t, wall_seconds=wall, finish=choice['finish_reason'], named_function_parses=complete,
                sha256=hashlib.sha256(text.encode()).hexdigest())


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ('app', 'target', 'draft', 'out'): p.add_argument(name, type=Path)
    p.add_argument('--context', type=int, default=4096)
    p.add_argument('--tokens', type=int, default=768)
    p.add_argument('--reservation-mib', type=int, required=True, help='Splash reservation returned by Roster admission')
    p.add_argument('--compact', action='store_true', help='Ask each engine for at most 35 lines; do not mix with unconstrained results')
    p.add_argument('--suite', choices=('algorithms', 'scaffolding'), default='algorithms')
    p.add_argument('--task', help='Repeat a named task instead of measuring the suite; disclose selection')
    p.add_argument('--backend', choices=('both', 'roster', 'splash'), default='both')
    p.add_argument('--repeat', type=int, default=1, help='Uncached trials per prompt per worker launch')
    a = p.parse_args(); a.target = a.target.resolve(strict=True); a.draft = a.draft.resolve(strict=True)
    if not 2 <= a.tokens < a.context or a.reservation_mib <= 0: p.error('invalid token window or reservation')
    tasks = TASKS if a.suite == 'algorithms' else SCAFFOLD
    if a.task: tasks = tuple(task for task in tasks if task[0] == a.task)
    if not tasks or a.repeat < 1: p.error('unknown task for selected suite or invalid repeat count')
    a.out.mkdir(parents=True, exist_ok=False)
    prompts = [f'Write a complete Python 3 function named {name}. {spec} Include two short asserts. Use only the standard library. Return one Python code block.' for name, spec in tasks]
    if a.compact: prompts = [v + ' Keep the implementation and both asserts within 35 source lines. Omit commentary, not validation.' for v in prompts]
    (a.out / 'prompts.json').write_text(json.dumps(prompts, indent=2)); groups = {}
    order = ('roster', 'splash', 'splash', 'roster') if a.backend == 'both' else (a.backend,)
    for i, label in enumerate(order):
        folder = a.out / f'{i}-{label}'; folder.mkdir(); rows = []
        with worker(a, label, folder) as port:
            generate(port, 'Return just the integer: 6 times 7.', 32)
            for trial in range(a.repeat):
                for k in (range(len(prompts)) if (i < 2) != bool(trial % 2) else reversed(range(len(prompts)))):
                    rows.append(dict(task=tasks[k][0], trial=trial + 1, **generate(port, prompts[k], a.tokens, tasks[k][0])))
        (folder / 'results.json').write_text(json.dumps(rows, indent=2)); groups.setdefault(label, []).extend(rows)
    for label, rows in groups.items():
        n = sum(r['timings']['predicted_n'] for r in rows); ms = sum(r['timings']['predicted_ms'] for r in rows)
        rate = sum(r['timings']['predicted_ms'] * r['timings']['predicted_per_second'] for r in rows) / ms
        print(f'{label}: {len(rows)} requests, {n} outputs, {rate:.1f} decode tok/s; {n / sum(r["wall_seconds"] for r in rows):.1f} wall tok/s; {sum(r["timings"].get("cache_n", 0) for r in rows)} cached input tokens')
        rates = [r['timings']['predicted_per_second'] for r in rows]
        print(f'  Per-answer median {statistics.median(rates):.1f}, peak {max(rates):.1f} decode tok/s; '
              f'{sum(r["finish"] == "stop" for r in rows)}/{len(rows)} non-length finishes')

if __name__ == '__main__': main()
