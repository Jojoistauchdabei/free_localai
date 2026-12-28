"""Loopback only: a mock text endpoint and an adapter on two ephemeral ports."""
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

import privatelm_tools as adapter


class AdapterTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.requests = []
        self.call = '{"tool":"read","arguments":{"path":"probe.txt"}}'
        self.answer = dict(model=adapter.MODEL, choices=[dict(
            index=0, finish_reason='stop', message=dict(role='assistant', content=self.call))])
        self.body = dict(model=adapter.MODEL, messages=[dict(role='user', content='read probe')],
                         tools=[dict(type='function', function=dict(name='read', parameters={
                             'type': 'object', 'required': ['path'], 'additionalProperties': False,
                             'properties': {'path': {'type': 'string'}}}))])

        async def mock(req):
            self.requests.append(await req.json())
            if self.answer is None:
                raise web.HTTPTemporaryRedirect(location='/v1/other')
            answer = json.loads(json.dumps(self.answer))
            for choice in answer['choices']:
                if isinstance(choice['message']['content'], list):
                    choice['message']['content'] = self.answer['choices'][0]['message']['content'].pop(0)
            return web.json_response(answer)

        upstream = web.Application()
        upstream.router.add_post('/v1/chat/completions', mock)
        upstream.router.add_post('/v1/other', mock)
        server = TestServer(upstream, host='127.0.0.1', port=0)
        self.addAsyncCleanup(server.close)
        await server.start_server()
        self.enterContext(patch.object(adapter, 'URL', str(server.make_url('/v1'))))
        app = web.Application()
        app.router.add_post('/v1/chat/completions', adapter.chat)
        self.client = TestClient(TestServer(app, host='127.0.0.1', port=0))
        self.addAsyncCleanup(self.client.close)
        await self.client.start_server()

    async def send(self, status=200, raw=None):
        response = await self.client.post('/v1/chat/completions',
            data=raw or json.dumps(self.body), headers={'Content-Type':'application/json'})
        text = await response.text()
        self.assertEqual(response.status, status, text)
        if status != 200:
            self.assertEqual(set(json.loads(text)), {'error'})
        return text

    async def test_read_and_result(self):
        with tempfile.TemporaryDirectory() as root:
            probe = Path(root) / 'probe.txt'
            probe.write_text('fixture')
            turn = json.loads(await self.send())['choices'][0]
            self.assertEqual(turn['finish_reason'], 'tool_calls')
            call, = turn['message']['tool_calls']
            self.assertRegex(call['id'], r'^call_[0-9a-f]{20}$')
            self.assertEqual(call['function']['name'], 'read')
            self.assertEqual(json.loads(call['function']['arguments']), {'path': probe.name})
            self.assertNotIn('tools', self.requests[0])
            self.body['messages'].extend([turn['message'], dict(
                role='tool', tool_call_id=call['id'], content=probe.read_text())])
            self.answer['choices'][0]['message']['content'] = 'done'
            reply = json.loads(await self.send())['choices'][0]
            self.assertEqual(reply['finish_reason'], 'stop')
            self.assertIn('fixture', self.requests[-1]['messages'][-1]['content'])

    async def test_stream(self):
        self.body['stream'] = True
        first, end, done = (await self.send()).strip().split('\n\n')
        call, = json.loads(first.removeprefix('data: '))['choices'][0]['delta']['tool_calls']
        self.assertEqual(call['function']['name'], 'read')
        self.assertEqual(json.loads(end.removeprefix('data: '))['choices'][0]['finish_reason'], 'tool_calls')
        self.assertEqual(done, 'data: [DONE]')

    async def test_invalid_model_output_never_yields_a_call(self):
        self.body['stream'] = True
        for text in (self.call[:-1], self.call + self.call, 'Example: ' + self.call,
                     '```json\n' + self.call + '\n```', self.call.replace('"read"', '"write"'),
                     self.call.replace('"read"', '"write","tool":"read"'),
                     self.call.replace('"path"', '"path":"other","path"'),
                     self.call.replace('"probe.txt"', 'null'),
                     self.call.replace('"probe.txt"', '"probe.txt","extra":1'),
                     self.call[:-1] + ',"id":"spoof"}'):
            with self.subTest(text=text):
                self.answer['choices'][0]['message']['content'] = text
                self.requests.clear()
                await self.send(422)
                self.assertEqual(len(self.requests), adapter.ATTEMPTS)

    async def test_model_corrects_a_rejected_call(self):
        turn = self.answer['choices'][0]['message']
        for bad in ('```json\n' + self.call + '\n```', self.call.replace('"path"', '"file"'),
                    self.call.replace('"read"', '"open"'),
                    'Looking.\n<tool name="read">\n{"path":"probe.txt"}\n</tool>'):
            with self.subTest(bad=bad):
                self.requests.clear()
                turn['content'] = [bad, self.call]
                call, = json.loads(await self.send())['choices'][0]['message']['tool_calls']
                self.assertEqual(json.loads(call['function']['arguments']), {'path': 'probe.txt'})
                first, second = (r['messages'] for r in self.requests)
                self.assertEqual(second[:-2], first)
                self.assertEqual(second[-2]['content'], bad)
                self.assertIn('Protocol error', second[-1]['content'])

    async def test_each_prompt_extends_the_previous_one(self):
        # Otherwise the engine reads the whole history again on every step.
        turn = self.answer['choices'][0]['message']
        raw = '{ "tool": "read", "arguments": {"path": "Gr\u00fc\u00dfe.txt"} }'
        turn['content'] = [raw, 'Sure: ' + raw, raw, raw, 'done "tool": x', 'done', 'bye']
        for step in range(3):
            message = json.loads(await self.send())['choices'][0]['message']
            call, = message['tool_calls']
            self.body['messages'] += [message, dict(
                role='tool', tool_call_id=call['id'], content=f'data {step}')]
        message = json.loads(await self.send())['choices'][0]['message']
        self.assertEqual(message['content'], 'done')
        self.body['messages'] += [message, dict(role='user', content='thanks')]
        await self.send()
        sent = [r['messages'] for r in self.requests]
        self.assertEqual(len(sent), 7)
        for old, new in zip(sent, sent[1:]):
            self.assertEqual(new[:len(old)], old)
            self.assertEqual(new[len(old)]['role'], 'assistant')
        self.assertEqual(sent[1][2]['content'], raw)

    async def test_changed_call_is_not_replayed(self):
        message = json.loads(await self.send())['choices'][0]['message']
        message['tool_calls'][0]['function']['arguments'] = '{"path":"other"}'
        self.body['messages'] += [message, dict(
            role='tool', tool_call_id=message['tool_calls'][0]['id'], content='x')]
        self.answer['choices'][0]['message']['content'] = 'done'
        await self.send()
        self.assertIn('other', self.requests[-1]['messages'][2]['content'])

    async def test_finished_calls_from_other_tool_sets_are_context(self):
        self.answer['choices'][0]['message']['content'] = 'done'
        for name, args in (('write', '{"path":"p"}'), ('read', '{"path":1}')):
            self.body['messages'] = [
                dict(role='assistant', content='Looking.', tool_calls=[dict(
                    type='function', id='abc', function=dict(name=name, arguments=args))]),
                dict(role='tool', tool_call_id='abc', content=[
                    dict(type='text', text='data'), dict(type='image_url', image_url={})])]
            await self.send()
            sent = self.requests[-1]['messages']
            self.assertEqual(sent[1]['content'], 'Looking.')
            self.assertIn('image_url omitted', sent[-1]['content'])

    async def test_wrong_model_truncated_or_ambiguous(self):
        self.answer['model'] = 'qwen'
        await self.send(422)
        self.answer['model'] = adapter.MODEL
        turn = self.answer['choices'][0]
        turn['finish_reason'] = 'length'
        await self.send(422)
        turn['finish_reason'] = 'stop'
        self.answer['choices'].append(turn)
        await self.send(422)

    async def test_invalid_history_rejected_before_inference(self):
        call = dict(type='function', id='abc', function=dict(name='read', arguments='{"path":"p"}'))
        result = dict(role='tool', tool_call_id='abc', content='data')
        for bad in ([call, call], [dict(call, id='')], [dict(call, type='other')],
                    [dict(call, function=dict(name='read', arguments='[]'))],
                    [dict(call, function=dict(name='read', arguments='{"path":1,"path":"x"}'))]):
            self.body['messages'] = [dict(role='assistant', tool_calls=bad), result]
            await self.send(400)
        self.body['messages'] = [dict(role='assistant', tool_calls=[call]), result] * 2
        await self.send(400)
        self.assertFalse(self.requests)

    async def test_no_redirect_or_model_fallback(self):
        self.answer = None
        await self.send(502)
        self.assertEqual([r['model'] for r in self.requests], [adapter.MODEL])

    async def test_choice_none_cannot_call(self):
        self.body['tool_choice'] = 'none'
        await self.send(422)

    async def test_invalid_requests(self):
        await self.send(400, '{"model":false,' + json.dumps(self.body)[1:])
        self.body['tool_choice'] = dict(type='bogus', function=dict(name='read'))
        await self.send(400)
        del self.body['tool_choice']
        self.body['tools'][0]['function']['name'] = 'bad name'
        await self.send(400)
        self.assertFalse(self.requests)
