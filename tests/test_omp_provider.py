"""macOS: python3 tests/test_omp_provider.py (needs omp with JSONL RPC support).

One real omp session, the shipped extension and controller, and local HTTP listeners.
All router preferences, launchd registrations and worker listeners use isolated fixtures.
"""
import asyncio
import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import itertools
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import sys
import tempfile
import threading
import unittest


ROOT = Path(__file__).resolve().parents[1]
OMP = shutil.which('omp')
HUB = 'hub-cafe1234' + 'a' * 56
HUB_PICKER_ID = 'Importer-Long-Context-cafe1234'
PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='


class Daemon(BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def do_GET(self):
        self.server.gets.append(self.path)
        if self.path == '/health':
            body = {'status': 'ok'}
        elif self.path == '/props':
            body = {'is_sleeping': self.server.sleeping, **self.server.props}
        elif self.path == '/v1/models':
            if self.server.metadata is None:
                return self.send_error(503)
            body = {'object': 'list', 'data': self.server.metadata}
        else:
            return self.send_error(404)
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())

    def do_POST(self):
        if self.path != '/v1/chat/completions':
            return self.send_error(404)
        payload = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        if redirect := getattr(self.server, 'redirect', None):
            self.send_response(307)
            self.send_header('Location', redirect)
            self.end_headers()
            return
        self.server.chats.append(payload)
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        deltas = [({'role': 'assistant', 'content': self.server.reply}, None), ({}, 'stop')]
        if reasoning := getattr(self.server, 'reasoning', None):
            deltas.insert(0, ({'role': 'assistant', 'reasoning_content': reasoning}, None))
        if self.server.replies:
            deltas = self.server.replies.pop(0)
        for delta, reason in deltas:
            chunk = dict(id='completion-test', object='chat.completion.chunk', created=1,
                         model=payload['model'], choices=[dict(index=0, delta=delta, finish_reason=reason)])
            self.wfile.write(f'data: {json.dumps(chunk)}\n\n'.encode())
        self.wfile.write(b'data: [DONE]\n\n')


def advertised(name, context):
    return {'id': name, 'object': 'model', 'meta': {'n_ctx': context}}


def write_script(path, script):
    path.write_text('#!/bin/sh\n' + script + '\n')
    path.chmod(0o700)


@unittest.skipUnless(sys.platform == 'darwin' and OMP, 'requires macOS and omp on PATH')
class OmpProvider(unittest.IsolatedAsyncioTestCase):
    def daemon(self, name, context, sleeping=False):
        server = ThreadingHTTPServer(('127.0.0.1', 0), Daemon)
        server.metadata = [advertised(name, context)]
        server.sleeping = sleeping
        server.props = {}
        server.gets = []
        server.chats = []
        server.replies = []
        server.reply = f'Reply from {name}.'
        thread = threading.Thread(target=server.serve_forever, args=(0.01,))
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)
        return server

    def jobs(self, **services):
        self.table.write_text(''.join(f'{os.getpid()} 0 local.roster.{key} {server.server_port}\n'
                                      for key, server in services.items()))

    async def start_host(self, *, tools='read', router=None, through_cli=False):
        tmp = tempfile.TemporaryDirectory(prefix='roster omp ')
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name).resolve()
        work, bindir = home / 'workspace', home / 'bin'
        resources = home / 'Applications/Roster.app/Contents/Resources'
        scripts, plugin = resources / 'scripts', resources / 'omp-roster'
        agent, scratch = home / '.omp/agent', home / 'tmp'
        for directory in [work, bindir, scripts, agent, scratch]:
            directory.mkdir(parents=True)
        shutil.copytree(ROOT / 'plugins/omp-roster', plugin)
        shutil.copy2(ROOT / 'scripts/models.sh', scripts / 'controller.sh')
        # Keep every invocation on the fixture table even if the host reorders PATH.
        write_script(scripts / 'models.sh', 'export PATH="$HOME/bin:/usr/bin:/bin:/usr/sbin:/sbin"\n'
                     'exec /bin/sh "${0%/*}/controller.sh" "$@"')
        write_script(bindir / 'launchctl', '''[ "$1" = list ] && [ -f "$HOME/jobs" ] || exit 1
if [ "$#" = 1 ]; then
    printf 'PID\\tStatus\\tLabel\\n'
    awk '{print $1, $2, $3}' "$HOME/jobs"
else
    port=$(awk -v label="$2" '$3 == label {print $4}' "$HOME/jobs")
    [ -n "$port" ] || exit 1
    printf '"ProgramArguments" = (\\n"--port";\\n"%s";\\n);\\n' "$port"
fi''')
        write_script(bindir / 'netstat', '''awk 'BEGIN {print "Proto Recv-Q Send-Q Local Foreign State"}
            {print "tcp4 0 0 127.0.0.1." $4 " *.* LISTEN"}' "$HOME/jobs"''')
        self.table = home / 'jobs'
        self.qwen = self.daemon('Qwen small.gguf', 8192)
        self.hub = self.daemon('Importer/Long-Context', 131072, sleeping=True)
        self.hub.props = {'chat_template_caps': {'supports_thinking': True}}
        self.other = self.daemon('Replacement', 32768)
        self.other.metadata = None
        self.jobs(qwen=self.qwen, **{HUB: self.hub, 'deepseek-flash': self.other})
        self.prefs = home / 'Library/Preferences/local.roster.model-controls.plist'
        self.prefs.parent.mkdir(parents=True, exist_ok=True)
        # Never probe a real router, even at the default port. For direct-mode
        # tests this fixture port speaks worker metadata, not Roster's schema.
        self.write_prefs(unifiedRouterPort=(router or self.other).server_port)
        (agent / 'config.yml').write_text('retry:\n  enabled: false\n  modelFallback: false\n')
        self.stderr = home / 'stderr.log'
        env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(scratch),
                   PI_CODING_AGENT_DIR=str(agent), PI_BASH_NO_LOGIN='1', PI_AUTO_QA='0', CI='1',
                   PATH=f'{Path(OMP).parent}:/usr/bin:/bin:/usr/sbin:/sbin',
                   HTTPS_PROXY='http://127.0.0.1:1', HTTP_PROXY='http://127.0.0.1:1',
                   NO_PROXY='127.0.0.1,localhost', OTEL_SDK_DISABLED='true')
        # Load as installed, not via -e: a broken package manifest or an
        # undiscoverable link must fail even when index.ts works in isolation.
        link = await asyncio.create_subprocess_exec(OMP, 'plugin', 'link', str(plugin), cwd=work, env=env,
                                                    stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        out, err = await asyncio.wait_for(link.communicate(), 20)
        self.assertEqual(link.returncode, 0, (out, err))
        self.ids = itertools.count(1)
        command = [str(ROOT / 'scripts/roster'), 'start', 'omp', '--port', str(router.server_port), '--'] if through_cli else [OMP]
        with self.stderr.open('w') as log:
            self.proc = await asyncio.create_subprocess_exec(
                *command, '--mode', 'rpc', '--no-session', '--offline', '--no-title', '--no-lsp',
                '--no-skills', '--no-context-files',
                '--no-rules', f'--tools={tools}', '--system-prompt', 'Answer the user.',
                cwd=work, env=env, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                stderr=log, limit=2**21, start_new_session=True)
        self.addAsyncCleanup(self.stop_host)

    def write_prefs(self, **prefs):
        self.prefs.write_bytes(plistlib.dumps(prefs))

    async def stop_host(self):
        self.proc.stdin.close()
        try:
            await asyncio.wait_for(self.proc.wait(), 3)
        except asyncio.TimeoutError:
            os.killpg(self.proc.pid, signal.SIGKILL)
            await self.proc.wait()

    async def request(self, kind, *, until=None, **args):
        """Wait for both the command acknowledgement and its observable completion."""
        key = str(next(self.ids))
        self.proc.stdin.write((json.dumps(dict(type=kind, id=key, **args)) + '\n').encode())
        await self.proc.stdin.drain()

        async def receive():
            response = event = None
            while response is None or (until and event is None):
                line = await self.proc.stdout.readline()
                self.assertTrue(line, f'omp exited during {kind}: {self.stderr.read_text()[-2000:]}')
                frame = json.loads(line)
                if frame.get('type') == 'response' and frame.get('id') == key:
                    self.assertTrue(frame['success'], frame.get('error'))
                    response = frame
                if until and until(frame, key):
                    event = frame
            return event or response.get('data')

        try:
            return await asyncio.wait_for(receive(), 20)
        except asyncio.TimeoutError:
            self.fail(f'omp timed out during {kind} {args}: {self.stderr.read_text()[-2000:]}')

    async def roster_models(self):
        response = await self.request('get_available_models')
        return {m['id']: m for m in response['models'] if m['provider'] == 'roster'}

    async def models(self):
        return {key: (m['name'], m['contextWindow'], m['maxTokens'])
                for key, m in (await self.roster_models()).items()}

    async def refresh(self, level='info'):
        notice = await self.request('prompt', message='/roster', until=lambda f, _:
                                    f['type'] == 'extension_ui_request' and f.get('method') == 'notify')
        self.assertEqual(notice['notifyType'], level, notice['message'])
        return notice['message']

    async def prompt(self, text, **kwargs):
        return await self.request('prompt', message=text, until=lambda f, k:
                                  f['type'] == 'prompt_result' and f.get('id') == k, **kwargs)

    async def send_image(self, worker):
        image = dict(type='image', mimeType='image/png', data=PNG)
        result = await self.prompt('Describe this pixel.', images=[image])
        self.assertEqual(result['status'], 'completed', result)
        contents = [m['content'] for m in worker.chats[-1]['messages'] if m['role'] == 'user']
        images = [part['image_url']['url'] for part in contents[-1] if part['type'] == 'image_url']
        self.assertEqual(len(images), 1)
        # omp may resize and re-encode the fixture as WebP before the provider sees it.
        if images[0].startswith('data:image/webp;base64,'):
            data = base64.b64decode(images[0].split(',', 1)[1], validate=True)
            self.assertEqual(data[:4], b'RIFF')
            self.assertEqual(data[8:12], b'WEBP')
            self.assertEqual(int.from_bytes(data[4:8], 'little'), len(data) - 8)
        else:
            self.assertEqual(images[0], 'data:image/png;base64,' + PNG)

    def assert_plain_request(self, body):
        self.assertFalse({'enable_thinking', 'preserve_thinking', 'reasoning_effort', 'reasoning', 'thinking',
                          'reasoning_budget_tokens', 'thinking_budget_tokens', 'chat_template_kwargs'} & body.keys())
        for message in body['messages']:
            self.assertFalse({'reasoning_content', 'reasoning'} & message.keys())
            if isinstance(message.get('content'), list):
                self.assertNotIn('image_url', [part['type'] for part in message['content']])

    async def test_router_capabilities_are_per_row_and_independent_of_aliases(self):
        router = self.daemon('Unified', 8192)
        router.metadata = [
            dict(advertised('deepseek', 32768), roster_name='Same name', capabilities=['completion'],
                 roster_capabilities={'vision': True, 'thinking': True}),
            dict(advertised('qwen', 32768), roster_name='Same name', capabilities=['multimodal', 'thinking'],
                 roster_capabilities={'vision': False}),
            dict(advertised('legacy', 32768), roster_name='Qwen4', capabilities=['multimodal', 'thinking']),
        ]
        await self.start_host(tools='', router=router)
        models = await self.roster_models()
        self.assertEqual(models['deepseek']['input'], ['text', 'image'])
        self.assertTrue(models['deepseek']['reasoning'])
        for key in ('qwen', 'legacy'):
            self.assertEqual(models[key]['input'], ['text'])
            self.assertFalse(models[key]['reasoning'])
        await self.request('set_model', provider='roster', modelId='deepseek')
        await self.request('set_thinking_level', level='high')
        router.reasoning = 'Private prior reasoning.'
        await self.send_image(router)
        self.assertIs(router.chats[-1]['chat_template_kwargs']['enable_thinking'], True)
        router.metadata[0]['roster_capabilities']['vision'] = False
        failure = await self.prompt('Do not replay the image to a downgraded route.')
        self.assertEqual(failure['status'], 'error', failure)
        self.assertIn('/roster', failure['error']['message'])
        self.assertEqual(len(router.chats), 1)
        await self.request('set_model', provider='roster', modelId='qwen')
        self.assertEqual((await self.prompt('Use the text model.'))['status'], 'completed')
        self.assert_plain_request(router.chats[-1])
        self.assertNotIn('Private prior reasoning.', str(router.chats[-1]['messages']))
        self.assertEqual(set(router.gets), {'/v1/models'})

    async def test_direct_features_follow_loaded_props_not_advertising(self):
        await self.start_host(tools='')
        template = '{%- if enable_thinking is defined and enable_thinking -%}...{% endif %}'
        self.qwen.metadata[0].update(capabilities=['multimodal', 'thinking'],
                                     roster_capabilities={'vision': True, 'thinking': True})
        self.qwen.props = dict(modalities={'vision': False}, chat_template_caps={'supports_thinking': False},
                               chat_template=template)
        self.hub.metadata[0]['capabilities'] = ['completion']
        self.hub.props = dict(modalities={'vision': True}, chat_template=template)
        await self.refresh()
        models = await self.roster_models()
        self.assertEqual(models['qwen']['input'], ['text'])
        self.assertFalse(models['qwen']['reasoning'])
        self.assertEqual(models[HUB_PICKER_ID]['input'], ['text', 'image'])
        self.assertTrue(models[HUB_PICKER_ID]['reasoning'])
        await self.request('set_model', provider='roster', modelId='qwen')
        self.assertEqual((await self.prompt('Plain text.'))['status'], 'completed')
        self.assert_plain_request(self.qwen.chats[-1])
        await self.request('set_model', provider='roster', modelId=HUB_PICKER_ID)
        await self.request('set_thinking_level', level='high')
        await self.send_image(self.hub)
        self.assertIs(self.hub.chats[-1]['enable_thinking'], True)
        self.hub.props = dict(modalities={'vision': 'true'}, chat_template_caps={'supports_reasoning_effort': True},
                              chat_template='enable_thinking {# {{ enable_thinking }} #} {{ not_enable_thinking }}')
        self.qwen.props = dict(modalities={'vision': True}, chat_template_caps={'supports_thinking': False})
        failure = await self.prompt('Do not send stale capabilities.')
        self.assertEqual(failure['status'], 'error', failure)
        self.assertIn('/roster', failure['error']['message'])
        self.assertEqual(len(self.hub.chats), 1)
        await self.refresh()
        models = await self.roster_models()
        self.assertEqual(models[HUB_PICKER_ID]['input'], ['text'])
        self.assertFalse(models[HUB_PICKER_ID]['reasoning'])
        self.assertEqual(models['qwen']['input'], ['text', 'image'])
        self.assertFalse(models['qwen']['reasoning'])

    async def test_installed_models_on_configured_router(self):
        router = self.daemon('Unified', 8192)
        router.metadata = [dict(advertised(HUB, 8192), roster_name='Library / Cold Model')]
        await self.start_host(router=router)
        selector = 'Library-Cold-Model-cafe1234'
        self.assertEqual(await self.models(), {selector: ('Library / Cold Model', 8192, 4096)})
        for status in ('stopped', 'loading', 'ready', 'sleep'):
            router.metadata[0]['roster_status'] = status
            self.assertIn(f'Library / Cold Model ({status})', await self.refresh())
            self.assertEqual(await self.models(), {selector: (f'Library / Cold Model ({status})', 8192, 4096)})
        await self.request('set_model', provider='roster', modelId=selector)
        self.assertEqual(router.chats, [], 'Listing, refreshing and selecting must not send an inference request')
        self.assertEqual(set(router.gets), {'/v1/models'})
        self.assertEqual(self.qwen.gets + self.hub.gets, [], 'A healthy router replaces per-worker discovery')
        self.assertEqual((await self.prompt('First turn'))['status'], 'completed')
        self.assertEqual([body['model'] for body in router.chats], [HUB])
        self.assertEqual(self.hub.chats, [])

        router.redirect = f'http://127.0.0.1:{self.qwen.server_port}/v1/chat/completions'
        self.assertEqual((await self.prompt('Private turn'))['status'], 'error')
        self.assertEqual(self.qwen.chats, [], 'A replacement listener cannot redirect the conversation')
        router.redirect = None

        # A stale selection cannot send to the old port after explicitly disabling
        # routing. /roster should now offer just the verified direct workers.
        before = router.gets.copy()
        self.write_prefs(unifiedRouterEnabled=False, unifiedRouterPort=router.server_port)
        failure = await self.prompt('Router is off')
        self.assertEqual(failure['status'], 'error', failure)
        self.assertIn('/roster', failure['error']['message'])
        await self.refresh()
        self.assertEqual(set(await self.models()), {'qwen', HUB_PICKER_ID})
        self.assertEqual(router.gets, before)
        self.assertEqual(len(router.chats), 1)

        # A reachable router with no installations is authoritative.
        router.metadata = []
        self.write_prefs(unifiedRouterEnabled=True, unifiedRouterPort=router.server_port)
        await self.refresh()
        self.assertEqual(await self.models(), {})

    async def test_cli_auto_selects_installed_wire_id_without_guessing_picker_name(self):
        router = self.daemon('Unified', 8192)
        router.metadata = [dict(advertised(HUB, 65536), roster_name='Local coding model', roster_status='stopped')]
        await self.start_host(tools='', router=router, through_cli=True)
        self.assertIn(HUB, await self.models())
        self.assertEqual(router.chats + self.hub.chats, [])
        self.assertEqual((await self.prompt('First CLI turn'))['status'], 'completed')
        self.assertEqual([body['model'] for body in router.chats], [HUB])
        self.assertEqual(self.hub.chats, [])

    async def test_tool_free_plugin_turn(self):
        await self.start_host(tools='')
        await self.request('set_model', provider='roster', modelId=HUB_PICKER_ID)
        self.assertEqual((await self.prompt('Say hello.'))['status'], 'completed')
        self.assertEqual((await self.request('get_last_assistant_text'))['text'], self.hub.reply)
        body, = self.hub.chats
        self.assertFalse(body.get('tools'), 'A text-only session must not offer report_issue or other tools')

    async def test_thinking_follows_omp_and_reasoning_returns_with_history(self):
        await self.start_host(tools='')
        self.hub.reasoning = 'The folder was already checked.'
        await self.request('set_model', provider='roster', modelId=HUB_PICKER_ID)
        await self.request('set_thinking_level', level='high')
        self.assertEqual((await self.prompt('First turn.'))['status'], 'completed')
        self.assertEqual((await self.request('get_last_assistant_text'))['text'], self.hub.reply)
        self.assertEqual((await self.prompt('Second turn.'))['status'], 'completed')
        await self.request('set_thinking_level', level='off')
        self.assertEqual((await self.prompt('Third turn.'))['status'], 'completed')
        first, second, third = self.hub.chats
        for body, thinking in [(first, True), (second, True), (third, False)]:
            self.assertIs(body['enable_thinking'], thinking)
            self.assertIs(body['chat_template_kwargs']['enable_thinking'], thinking)
        # A model that cannot read why it acted repeats the action: each turn's reasoning goes back.
        self.assertEqual([m.get('reasoning_content') for m in second['messages'] if m['role'] == 'assistant'],
                         [self.hub.reasoning])
        self.assertEqual([m.get('reasoning_content') for m in third['messages'] if m['role'] == 'assistant'],
                         [self.hub.reasoning] * 2)

    @staticmethod
    def drifting_reasoning():
        # Vary the order and insert a new line on every pass. No contiguous cycle.
        lines = ['Recheck the source.', 'Review the same result.', 'Check the other branch.',
                 'Compare these values.', 'Review the preceding step.']
        return ''.join('\n'.join(lines[i % 5:] + lines[:i % 5]) + f'\nIteration {i}\n' for i in range(60))

    async def test_drifting_thinking_restarts_once_without_poisoning_history(self):
        router = self.daemon('Unified', 524288)
        router.metadata = [dict(advertised(HUB, 524288), roster_name='Local model', roster_status='ready',
                                roster_capabilities={'vision': False, 'thinking': True})]
        await self.start_host(tools='', router=router, through_cli=True)
        await self.request('set_thinking_level', level='high')
        loop = self.drifting_reasoning()
        router.replies = [
            [({'reasoning_content': loop[i:i+137]}, None) for i in range(0, len(loop), 137)]
            + [({'content': 'Discarded answer.'}, None), ({}, 'stop')],
        ]
        router.reasoning = 'The results are sufficient.'
        self.assertEqual((await self.prompt('Compare these values.'))['status'], 'completed')
        self.assertEqual((await self.request('get_last_assistant_text'))['text'], router.reply)
        first, recovery = router.chats
        self.assertEqual(first['messages'], recovery['messages'])
        self.assertTrue(first['enable_thinking'] and recovery['enable_thinking'])
        self.assertNotIn('reasoning_budget_tokens', first)
        self.assertEqual(recovery['reasoning_budget_tokens'], 256)
        self.assertEqual(recovery['max_tokens'], first['max_tokens'])
        self.assertEqual((await self.prompt('Continue.'))['status'], 'completed')
        follow_up = router.chats[-1]
        self.assertNotIn('reasoning_budget_tokens', follow_up)
        self.assertEqual([(m['content'], m.get('reasoning_content')) for m in follow_up['messages']
                          if m['role'] == 'assistant'], [(router.reply, router.reasoning)])

    async def test_replay_excludes_only_looping_thoughts_and_never_restarts_visible_work(self):
        await self.start_host(tools='')
        await self.request('set_model', provider='roster', modelId=HUB_PICKER_ID)
        await self.request('set_thinking_level', level='high')
        loop = self.drifting_reasoning()
        healthy = ''.join(f'Inspect section {i} of the same document.\n' for i in range(150))
        self.hub.replies = [[({'reasoning_content': healthy}, None), ({'content': 'Already answered.'}, None),
                             ({'reasoning_content': loop}, None), ({}, 'stop')]]
        self.assertEqual((await self.prompt(loop))['status'], 'completed')
        self.assertEqual(len(self.hub.chats), 1)
        self.assertEqual((await self.prompt('Next turn.'))['status'], 'completed')
        history = self.hub.chats[-1]['messages']
        self.assertTrue(any(m['role'] == 'user' and 'Iteration 59' in str(m['content']) for m in history))
        answer, = [m for m in history if m['role'] == 'assistant']
        self.assertEqual(answer['content'], 'Already answered.')
        self.assertEqual(answer['reasoning_content'].strip(), healthy.strip())

    async def test_loop_on_recovery_stops_instead_of_retrying_forever(self):
        await self.start_host(tools='')
        await self.request('set_model', provider='roster', modelId=HUB_PICKER_ID)
        await self.request('set_thinking_level', level='high')
        self.hub.reasoning = self.drifting_reasoning()
        failure = await self.prompt('Answer once.')
        self.assertEqual(failure['status'], 'error', failure)
        self.assertIn('thinking off', failure['error']['message'])
        self.assertEqual(len(self.hub.chats), 2)

    async def test_started_tool_survives_loop_without_reexecution(self):
        await self.start_host()
        await self.request('set_model', provider='roster', modelId=HUB_PICKER_ID)
        await self.request('set_thinking_level', level='high')
        (self.table.parent / 'workspace' / 'sample.txt').write_text('The answer is indigo.')
        call = {'index': 0, 'id': 'read_once', 'type': 'function',
                'function': {'name': 'read', 'arguments': json.dumps({'path': 'sample.txt', 'i': 'Reading sample'})}}
        self.hub.replies = [[({'tool_calls': [call]}, None),
                             ({'reasoning_content': self.drifting_reasoning()}, None), ({}, 'tool_calls')]]
        self.assertEqual((await self.prompt('Read the sample.'))['status'], 'completed')
        first, second = self.hub.chats
        self.assertNotIn('reasoning_budget_tokens', second)
        action, result = second['messages'][-2:]
        self.assertNotIn('reasoning_content', action)
        self.assertEqual(action['tool_calls'][0]['id'], result['tool_call_id'])
        self.assertIn('The answer is indigo.', str(result['content']))

    async def test_matching_model_names_and_short_keys(self):
        await self.start_host()
        second = 'hub-cafe1234' + 'b' * 56
        self.other.metadata = self.hub.metadata
        self.jobs(**{HUB: self.hub, second: self.other})
        await self.refresh()
        self.assertEqual(set(await self.models()), {HUB_PICKER_ID + 'a', HUB_PICKER_ID + 'b'})
        for suffix, worker in [('b', self.other), ('a', self.hub)]:
            await self.request('set_model', provider='roster', modelId=HUB_PICKER_ID + suffix)
            self.assertEqual((await self.prompt('Which worker?'))['status'], 'completed')
            self.assertEqual((await self.request('get_last_assistant_text'))['text'], worker.reply)
            body, = worker.chats
            self.assertEqual(body['model'], 'Importer/Long-Context')

    async def test_discover_route_move_refresh_and_stop(self):
        await self.start_host()
        # A failing metadata endpoint must not hide ready or sleeping siblings.
        self.assertEqual(await self.models(), {'qwen': ('Qwen small.gguf (ready)', 8192, 4096),
                                               HUB_PICKER_ID: ('Importer/Long-Context (sleep)', 117964, 32768)})
        await self.request('set_model', provider='roster', modelId=HUB_PICKER_ID)
        self.assertEqual((await self.prompt('Which server answered?'))['status'], 'completed')
        self.assertEqual((await self.request('get_last_assistant_text'))['text'], self.hub.reply)
        body, = self.hub.chats
        self.assertEqual(body['model'], 'Importer/Long-Context')
        self.assertIn('read', [t['function']['name'] for t in body['tools']])
        self.assertIs(body['stream'], True)
        self.assertEqual(self.qwen.chats, [])

        # The old listener remains live. A stale selection cannot send to it OR
        # silently switch ports. It must prompt the operator to rediscover first.
        self.other.metadata = [advertised('Replacement', 32768)]
        self.jobs(**{HUB: self.other})
        failure = await self.prompt('Still the same server?')
        self.assertEqual(failure['status'], 'error', failure)
        self.assertIn('/roster', failure['error']['message'])
        self.assertEqual(self.hub.chats, [body])
        self.assertEqual(self.other.chats, [])

        self.assertIn('1 Roster model', await self.refresh())
        self.assertEqual(await self.models(), {'Replacement-cafe1234': ('Replacement (ready)', 29491, 14745)})
        await self.request('set_model', provider='roster', modelId='Replacement-cafe1234')
        self.assertEqual((await self.prompt('Now which server answered?'))['status'], 'completed')
        self.assertEqual((await self.request('get_last_assistant_text'))['text'], self.other.reply)
        self.assertEqual([p['model'] for p in self.other.chats], ['Replacement'])

        # Unavailable controller vs. available controller with no verified routes.
        self.table.unlink()
        self.assertIn('Cannot inspect Roster', await self.refresh('error'))
        self.other.metadata = [advertised('One', 32768), advertised('Two', 32768)]
        self.jobs(**{HUB: self.other})
        await self.refresh()
        self.assertEqual(await self.models(), {})
        self.jobs(qwen=self.qwen)
        await self.refresh()
        self.assertEqual(await self.models(), {'qwen': ('Qwen small.gguf (ready)', 8192, 4096)})


if __name__ == '__main__':
    unittest.main()
