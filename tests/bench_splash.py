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
from bench_splash_edits import EDITS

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


# The six prompts from the published 12-answer Splash-only run.
FRESH = (
    ('pack_trip_card', 'Map an input dictionary into a fresh trip card dictionary with route, driver, origin, destination, fare_cents, seats, currency, and service_day fields. Strip string fields and explicitly convert integer fields. Do not mutate the input.'),
    ('inventory_delta', 'Compare two inventory dictionaries keyed by SKU. Return a sorted list of dictionaries with sku, before, after and change for changed counts only. Missing counts are zero.'),
    ('serialize_weather', 'Serialize an iterable of weather observations to CSV using StringIO and csv.DictWriter. The columns in order are station, day, low, high, and rain_mm. Always include a header, including when the input is empty.'),
    ('build_visit', 'Return a nested visit dictionary with patient, contact, appointment and insurance sections from a flat record. Use explicit field mappings for first_name, last_name, email, phone, date, time, clinic, provider, policy_id and group_id. Missing fields default to empty strings.'),
    ('rename_meter_fields', 'Transform an iterable of meter records into dictionaries with camelCase keys for meter_id, reading_time, prior_value, current_value, unit_price and account_id. Preserve order and reject missing fields.'),
    ('bucket_parcels', 'Partition parcel dictionaries into lists named local, regional and international using their zone field. Preserve input order, reject an unknown zone, and always include empty lists.'),
)
# Explicit record layouts can reuse long spans of earlier output. Never pool these
# with FRESH or with module edits, which can also copy spans of the input.
RECORDS = (
    ('sensor_summary', 'Given lists of floats under the keys temperature, pressure, humidity, light, sound, speed, altitude and voltage, return a dictionary of summary statistics for each list. Use explicit keys in one dictionary literal. Use a nested helper that computes count, min, max, mean and median. When a sensor is absent or has no readings, return a nested dict with count zero and the other values None.'),
    ('stock_snapshot', 'Given a mapping from product names to lists of unit prices in cents, return a dictionary with explicit keys for milk, eggs, bread, rice, coffee, butter and tea. For each one give a nested dictionary of count, min, max and sum, using the four builtins directly on its list. All lists are nonempty. Write one separate explicit dictionary literal per product; no loops.'),
    ('role_defaults', 'Return a fresh nested dictionary representing default permissions for a new guest user. Top-level keys are users, settings, reports, billing, teams, integrations, secrets, audit and exports. Each maps to its own dict of read, create, update, delete and admin set to False, except reports.read is True. Write out each permission dictionary explicitly so it can be individually edited later.'),
    ('weekly_hours', 'Return a fresh dictionary of opening hours keyed by lowercase weekday name, starting with monday. Give each day a separate literal dictionary with open set to 09:00, close set to 17:00, break_start set to 12:00, break_end set to 13:00 and closed set to False, except weekends are closed. Use one explicit dictionary literal per day and no loops.'),
    ('default_metrics', 'Return a fresh dictionary initializing counters for the following services: search, payments, shipping, catalog, inventory, notifications, analytics, support. Each maps to a separate explicit nested dictionary with requests, errors, retries, timeouts, cache_hits, cache_misses, total_ms all initially zero. Use a dictionary literal for each service without loops or unpacking.'),
    ('blank_dashboard', 'Return a default dashboard configuration for overview, sales, inventory, customers, shipping, billing and support. Each tab gets an independent dict with enabled True, sort_by set to date, descending True, page_size 50, filters an empty dict and columns an empty list. Billing starts disabled. Write a separate explicit dict literal per tab, not a comprehension.'),
)
SUITES = {'algorithms': TASKS, 'scaffolding': SCAFFOLD, 'fresh': FRESH, 'records': RECORDS, 'edits': EDITS}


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

def generate(port, prompt, cap, name=None, expected_tree=None):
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
    result = dict(timings=t, wall_seconds=wall, finish=choice['finish_reason'], named_function_parses=complete,
                  sha256=hashlib.sha256(text.encode()).hexdigest())
    if expected_tree is not None:
        result['edit_matches'] = choice['finish_reason'] == 'stop' and complete and ast.dump(tree) == expected_tree
    return result


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('app', type=Path)
    p.add_argument('target', type=Path)
    p.add_argument('draft', type=Path, nargs='?', help='llama.cpp draft GGUF; omit for --backend splash')
    p.add_argument('out', type=Path)
    p.add_argument('--context', type=int, default=4096)
    p.add_argument('--tokens', type=int, default=768)
    p.add_argument('--reservation-mib', type=int, required=True, help='Splash reservation returned by Roster admission')
    p.add_argument('--compact', action='store_true', help='Ask each engine for at most 35 lines; do not mix with unconstrained results')
    p.add_argument('--suite', choices=SUITES, default='algorithms')
    p.add_argument('--task', help='Repeat a named task instead of measuring the suite; disclose selection')
    p.add_argument('--backend', choices=('both', 'roster', 'splash'), default='both')
    p.add_argument('--repeat', type=int, default=1, help='Uncached trials per prompt per worker launch')
    a = p.parse_args(); a.target = a.target.resolve(strict=True)
    if a.backend != 'splash':
        if not a.draft: p.error('a draft GGUF is required for llama.cpp')
        a.draft = a.draft.resolve(strict=True)
    if not 2 <= a.tokens < a.context or a.reservation_mib <= 0: p.error('invalid token window or reservation')
    tasks = SUITES[a.suite]
    if a.task: tasks = tuple(task for task in tasks if task[0] == a.task)
    if not tasks or a.repeat < 1: p.error('unknown task for selected suite or invalid repeat count')
    expected = {}
    if a.suite == 'edits':
        if a.compact: p.error('--compact is for generation, not whole-module edits')
        prompts = []
        for name, spec, source, old, new in tasks:
            prompts.append(f'Edit this Python module. {spec} Keep everything else unchanged. Return the entire updated module in one Python code block, no commentary.\n```python\n{source}```')
            expected[name] = ast.dump(ast.parse(source.replace(old, new)))
    else:
        prompts = [f'Write a complete Python 3 function named {name}. {spec} Include two short asserts. Use only the standard library. Return one Python code block.' for name, spec in tasks]
        if a.compact: prompts = [v + ' Keep the implementation and both asserts within 35 source lines. Omit commentary, not validation.' for v in prompts]
    a.out.mkdir(parents=True, exist_ok=False)
    (a.out / 'prompts.json').write_text(json.dumps(prompts, indent=2)); groups = {}
    order = ('roster', 'splash', 'splash', 'roster') if a.backend == 'both' else (a.backend,)
    for i, label in enumerate(order):
        folder = a.out / f'{i}-{label}'; folder.mkdir(); rows = []
        with worker(a, label, folder) as port:
            generate(port, 'Return just the integer: 6 times 7.', 32)
            for trial in range(a.repeat):
                for k in (range(len(prompts)) if (i < 2) != bool(trial % 2) else reversed(range(len(prompts)))):
                    name = tasks[k][0]
                    rows.append(dict(task=name, trial=trial + 1, **generate(port, prompts[k], a.tokens, name, expected.get(name))))
        (folder / 'results.json').write_text(json.dumps(rows, indent=2)); groups.setdefault(label, []).extend(rows)
    for label, rows in groups.items():
        n = sum(r['timings']['predicted_n'] for r in rows); ms = sum(r['timings']['predicted_ms'] for r in rows)
        rate = sum(r['timings']['predicted_ms'] * r['timings']['predicted_per_second'] for r in rows) / ms
        print(f'{label}: {len(rows)} requests, {n} outputs, {rate:.1f} decode tok/s; {n / sum(r["wall_seconds"] for r in rows):.1f} wall tok/s; {sum(r["timings"].get("cache_n", 0) for r in rows)} cached input tokens')
        rates = [r['timings']['predicted_per_second'] for r in rows]
        print(f'  Per-answer median {statistics.median(rates):.1f}, peak {max(rates):.1f} decode tok/s; '
              f'{sum(r["finish"] == "stop" for r in rows)}/{len(rows)} non-length finishes, '
              f'{sum(r["named_function_parses"] for r in rows)}/{len(rows)} named functions parsed')
        if expected:
            print(f'  {sum(r["edit_matches"] for r in rows)}/{len(rows)} modules matched the expected syntax tree')
        cycles = sum(r['timings'].get('draft_cycles', 0) for r in rows)
        if label == 'splash' and cycles:
            decoded = sum(r['timings']['decoded_after_first_batch'] for r in rows)
            print(f'  {decoded / cycles:.2f} decoded tokens/cycle, {ms / cycles:.2f} ms/cycle')

if __name__ == '__main__': main()
