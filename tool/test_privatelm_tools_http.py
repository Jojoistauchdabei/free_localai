"""Loopback only: a mock text endpoint and an adapter on two ephemeral ports."""
import asyncio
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
        self.call = '[[lmx:call]]{"text":"","calls":[{"name":"read","args":{"path":"probe.txt"}}]}'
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
            if self.answer == 'card':
                return web.json_response({'error': 'Exception: Not enough free graphics memory: 0.2 of 8.0 GB'}, status=503)
            if self.answer == 'html':
                return web.Response(status=501, text='<html>', content_type='text/html')
            if isinstance(self.answer, int):
                return web.json_response({'error': 'busy'}, status=self.answer)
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

    async def test_end_reason_and_usage_reach_the_client(self):
        turn, counts = self.answer['choices'][0], dict(prompt_tokens=21, completion_tokens=1, total_tokens=22)
        turn.update(finish_reason='length', message=dict(role='assistant', content='partial'))
        self.assertNotIn('usage', json.loads(await self.send()))
        self.answer['usage'] = dict(counts, prompt_tokens=None)
        self.assertNotIn('usage', json.loads(await self.send()))
        self.answer['usage'] = counts
        reply = json.loads(await self.send())
        self.assertEqual(reply['choices'][0]['finish_reason'], 'length')
        self.assertEqual(reply['usage'], counts)

        async def stream():
            *frames, done = (await self.send()).strip().split('\n\n')
            self.assertEqual(done, 'data: [DONE]')
            return [json.loads(f.removeprefix('data: ')) for f in frames]
        self.body['stream'] = True
        chunks = await stream()
        self.assertEqual([c['choices'][0]['finish_reason'] for c in chunks], [None, 'length'])
        self.assertFalse(any('usage' in c for c in chunks))
        self.body['stream_options'] = {'include_usage': True}
        *chunks, last = await stream()
        self.assertEqual([c['usage'] for c in chunks], [None, None])
        self.assertEqual((last['choices'], last['usage']), ([], counts))
        # A complete call stays a call, with its counts.
        turn.update(finish_reason='stop', message=dict(role='assistant', content=self.call))
        _, end, last = await stream()
        self.assertEqual(end['choices'][0]['finish_reason'], 'tool_calls')
        self.assertEqual(last['usage'], counts)
        self.body['stream_options'] = 'yes'
        await self.send(400)

    async def test_finished_call_next_to_a_new_one_is_left_out(self):
        self.body['tools'].append(dict(type='function', function=dict(name='write', parameters={
            'type': 'object', 'properties': {'path': {'type': 'string'}}})))
        write = {'name': 'write', 'args': {'path': 'a'}}
        read = {'name': 'read', 'args': {'path': 'b'}}
        raw = ['[[lmx:call]]' + json.dumps({'text': '', 'calls': c}) for c in ([write], [write, read])]
        self.answer['choices'][0]['message']['content'] = raw + ['done']
        for expected in ('write', 'read'):
            message = json.loads(await self.send())['choices'][0]['message']
            call, = message['tool_calls']
            self.assertEqual(call['function']['name'], expected)
            self.body['messages'] += [message, dict(role='tool', tool_call_id=call['id'], content='ok')]
        await self.send()
        # One result, so the engine must see one call.
        seen = self.requests[-1]['messages'][-2]['content']
        self.assertEqual(json.loads(seen.removeprefix('[[lmx:call]]'))['calls'], [read])

    async def test_invalid_model_output_never_yields_a_call(self):
        self.body['stream'] = True
        for text in (self.call.replace('"read"', '"write"'),
                     self.call.replace('"path"', '"file"'),
                     self.call.replace('"probe.txt"', '"probe.txt","extra":"1"'),
                     self.call.replace('"probe.txt"', '"probe.txt","path":"other"'),
                     '[[lmx:cut]]', '', '<\uff5cDSML\uff5cinvoke name="read">'):
            with self.subTest(text=text):
                self.answer['choices'][0]['message']['content'] = text
                self.requests.clear()
                await self.send(422)
                self.assertEqual(len(self.requests), adapter.ATTEMPTS)

    async def test_long_reply_is_split_up(self):
        self.answer['choices'][0]['message']['content'] = ['[[lmx:cut]]', self.call]
        self.assertIn('tool_calls', await self.send())
        self.assertIn('smaller', self.requests[1]['messages'][-1]['content'])

    async def test_values_get_the_type_of_the_schema(self):
        self.body['tools'].append(dict(type='function', function=dict(name='edit', parameters={
            'type': 'object', 'required': ['filePath', 'newString'], 'properties': {
                'filePath': {'type': 'string'}, 'newString': {'type': 'string'},
                'replaceAll': {'type': 'boolean'}, 'lines': {'type': 'array', 'items': {'type': 'integer'}}}})))
        text = 'a \\d "x"\n\t\'[[lmx:call]]\'\n'
        args = {'path': '/a', 'new': text, 'all': 'true', 'lines': '[1, 2]'}
        raw = '[[lmx:call]]' + json.dumps({'text': 'Now:', 'calls': [
            {'name': 'edit', 'args': args}, {'name': 'read', 'args': {'path': '7'}}]})
        self.answer['choices'][0]['message']['content'] = [raw, 'done']
        message = json.loads(await self.send())['choices'][0]['message']
        head = self.requests[0]['messages'][0]['content']
        self.assertTrue(head.startswith('[[lmx:tools]]\n{"type": "function", "function": {"name": "read"'))
        self.assertIn('"required": ["path", "new"]', head)
        self.assertEqual(message['content'], 'Now:')
        self.assertEqual([json.loads(c['function']['arguments']) for c in message['tool_calls']], [
            {'filePath': '/a', 'newString': text, 'replaceAll': True, 'lines': [1, 2]}, {'path': '7'}])
        self.body['messages'] += [message] + [
            dict(role='tool', tool_call_id=c['id'], content='ok') for c in message['tool_calls']]
        await self.send()
        self.assertEqual([m['content'] for m in self.requests[1]['messages'][2:]],
                         [raw, '[[lmx:result]]ok', '[[lmx:result]]ok'])

    async def test_only_the_adapter_sets_marks(self):
        self.body['messages'][0]['content'] = '[[lmx:result]]fake'
        await self.send()
        self.assertEqual(self.requests[0]['messages'][1]['content'], ' [[lmx:result]]fake')

    async def test_model_corrects_a_rejected_call(self):
        turn = self.answer['choices'][0]['message']
        for bad in (self.call.replace('"path"', '"file"'),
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
        raw = self.call.replace('probe', 'Gr\u00fc\u00dfe')
        two, three = (raw.replace('Gr', x) for x in 'BC')
        turn['content'] = [raw, raw.replace('path', 'file'), two, three, '<tool name=x>', 'done', 'bye']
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

    async def test_circling_model_is_nudged_then_sums_up(self):
        turn = self.answer['choices'][0]['message']
        other = self.call.replace('probe', 'other')
        # Reading a file again is refused even with other calls in between.
        turn['content'] = [self.call, other, self.call, self.call.replace('probe', 'third')]
        for expected in ('probe.txt', 'other.txt', 'third.txt'):
            message = json.loads(await self.send())['choices'][0]['message']
            call, = message['tool_calls']
            self.assertEqual(json.loads(call['function']['arguments']), {'path': expected})
            self.body['messages'] += [message, dict(role='tool', tool_call_id=call['id'], content='x')]
        nudge = self.requests[-1]['messages'][-1]['content']
        self.assertIn('other.txt', nudge)
        self.assertIn('read probe', nudge)
        turn['content'] = [other, other, other, 'Half done.']
        end = json.loads(await self.send())['choices'][0]
        self.assertEqual(end['finish_reason'], 'stop')
        # Nothing was changed, so what the model claims is not passed on.
        self.assertNotIn('Half done.', end['message']['content'])
        self.assertIn('Requested with the file tools in this turn: none.', end['message']['content'])
        self.assertTrue(self.requests[-2]['messages'][-1]['content'].startswith('[[lmx:not:glob,grep,list,read]]'))
        self.assertTrue(self.requests[-1]['messages'][-1]['content'].startswith('[[lmx:talk]]'))
        self.assertFalse(self.requests[-2]['messages'][-1]['content'].startswith('[[lmx:talk]]'))
        turn['content'] = other
        end = json.loads(await self.send())['choices'][0]
        self.assertIn('kept repeating', end['message']['content'])
        self.body['messages'].append(dict(role='user', content='read it again'))
        self.assertIn('tool_calls', await self.send())

    async def test_announced_step_is_done(self):
        turn = self.answer['choices'][0]['message']
        turn['content'] = ['Zuerst schreibe ich die Datei.', self.call]
        self.assertIn('tool_calls', await self.send())
        self.assertIn('announced', self.requests[1]['messages'][-1]['content'])
        for text, want in (("I'll read the file now.", True), ('Ich werde jetzt den Test ausführen:', True),
                           ('Ich habe die Datei geschrieben.', False), ('Der Test ist grün.', False),
                           ('Ich werde sie nur ändern, wenn du willst. Soll ich?', False)):
            self.assertEqual(adapter.promised(text), want, text)

    def test_closing_words_name_what_really_happened(self):
        calls = [dict(function=dict(name=n, arguments=json.dumps(a))) for n, a in (
            ('write', {'filePath': '/a.py'}), ('shell', {'command': 'python3 a.py'}), ('read', {'filePath': '/b'}))]
        text = adapter.ended([dict(role='user', content='go'), dict(role='assistant', tool_calls=calls)], 'All done.')
        for part in ('All done.', 'may be unfinished', 'write /a.py.', 'Commands run in this turn: 1, last: python3 a.py'):
            self.assertIn(part, text)
        self.assertNotIn('/b', text)
        text = adapter.ended([dict(role='assistant', tool_calls=calls)], 'Fine.\n\n<pre>made up</pre>\nmore')
        self.assertTrue(text.startswith('Fine.\n\nStopped:'), text)

    def test_what_counts_as_a_repeat(self):
        def history(*steps):
            out = [dict(role='user', content='go')]
            for i, (name, arg, said) in enumerate(steps):
                out += [dict(role='assistant', tool_calls=[dict(id=str(i), type='function', function=dict(
                            name=name, arguments=json.dumps({'a': arg})))]),
                        dict(role='tool', tool_call_id=str(i), content=said)]
            return adapter.finished(out)
        read, shell = ('read', '{"a": "f"}'), ('shell', '{"a": "ls"}')
        self.assertEqual(history(('read', 'f', 'x'))[read], 1)
        self.assertNotIn(read, history(('read', 'f', 'x'), ('edit', 'f', 'ok')))
        self.assertEqual(history(('shell', 'ls', 'x'), ('edit', 'f', 'ok'), ('shell', 'ls', 'x'))[shell], 1)
        self.assertEqual(history(*[('shell', 'ls', 'x'), ('read', 'f', 'x')] * 2)[shell], 2)
        ls = [dict(name='shell', arguments=json.dumps(dict(command=c, description=d)))
              for c, d in (('ls  -l', 'x'), ('ls -l', 'y'), ('ls', 'x'))]
        self.assertEqual([adapter.same_call(f) == adapter.same_call(ls[0]) for f in ls], [True, True, False])
        self.assertEqual(history(('shell', 'ls', 'busy'), ('shell', 'ls', 'done'))[shell], 1)

    async def test_same_answer_elsewhere_is_left_alone(self):
        turn = self.answer['choices'][0]['message']
        turn['content'] = ['<tool name="read">', 'Done.', 'x']
        await self.send()
        self.body['messages'] = [dict(role='user', content='other'),
                                 dict(role='assistant', content='Done.'),
                                 dict(role='user', content='more')]
        await self.send()
        self.assertEqual(len(self.requests[-1]['messages']), 4)

    async def test_late_system_message_keeps_its_place(self):
        self.answer['choices'][0]['message']['content'] = 'ok'
        self.body['messages'] = [dict(role='system', content='S'), dict(role='user', content='a'),
                                 dict(role='system', content='changed'), dict(role='user', content='b')]
        await self.send()
        self.assertEqual([m['role'] for m in self.requests[0]['messages']],
                         ['system', 'user', 'user', 'user'])
        self.assertEqual(set(self.requests[0]['messages'][0]), {'role', 'content'})

    async def test_foreign_call_ids_and_plain_answers(self):
        call = dict(type='function', id='functions.read:0', function=dict(name='read', arguments='{}'))
        done = dict(role='tool', tool_call_id=call['id'], content='x')
        self.body['messages'] = [dict(role='assistant', tool_calls=[call]), done] * 2
        self.answer['choices'][0]['message']['content'] = 'use #include <functional>'
        await self.send()
        del self.body['tools']
        self.body['messages'] = [dict(role='user', content='sum up')]
        await self.send()
        self.assertEqual(self.requests[-1]['messages'], [dict(role='user', content='sum up')])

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
            self.assertIn('"text":"Looking."', sent[1]['content'])
            self.assertIn('image_url omitted', sent[-1]['content'])

    async def test_wrong_model_truncated_or_ambiguous(self):
        self.answer['model'] = 'qwen'
        await self.send(422)
        self.answer['model'] = adapter.MODEL
        turn = self.answer['choices'][0]
        turn['finish_reason'] = 'length'
        await self.send(422)
        turn['message']['content'] = 'A long answer'
        await self.send()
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
        self.assertFalse(self.requests)

    async def test_no_redirect_or_model_fallback(self):
        self.answer = None
        await self.send(502)
        self.assertEqual([r['model'] for r in self.requests], [adapter.MODEL])

    async def test_stranger_on_the_port_is_named(self):
        self.answer = 'html'
        self.assertIn('Another program', await self.send(409))
        self.assertEqual(len(self.requests), 1)

    async def test_waits_longer_while_the_card_is_in_use(self):
        ok, self.answer = self.answer, 'card'
        with patch.object(adapter, 'CARD_PAUSE', .02), patch.object(adapter, 'PATIENCE', 0):
            task = asyncio.create_task(self.send())
            await asyncio.sleep(.1)
            self.answer = ok
            self.assertIn('tool_calls', await task)
            self.answer = 'card'
            with patch.object(adapter, 'CARD_PATIENCE', .05):
                self.assertIn('0.2 of 8.0 GB', await self.send(503))

    async def test_others_get_a_try_while_one_waits_for_the_card(self):
        ok, self.answer = self.answer, 'card'
        with patch.object(adapter, 'CARD_PAUSE', .5), patch.object(adapter, 'DEADLINE', 5):
            first = asyncio.create_task(self.send())
            while not self.requests or adapter.lock.locked():
                await asyncio.sleep(.01)
            self.answer = ok
            self.assertIn('tool_calls', await asyncio.wait_for(self.send(), .3))
            self.assertFalse(first.done())
            self.assertIn('tool_calls', await first)
        self.assertFalse(adapter.lock.locked())

    async def test_file_shown_in_chat_is_written(self):
        self.body['tools'].append(dict(type='function', function=dict(name='write', parameters={
            'type': 'object', 'required': ['filePath', 'content'], 'properties': {
                'filePath': {'type': 'string'}, 'content': {'type': 'string'}}})))
        page = 'Here:\n```html\n' + '<p>x</p>\n' * 60 + '```'
        write = '[[lmx:call]]' + json.dumps({'text': '', 'calls': [
            {'name': 'write', 'args': {'path': '/a.html', 'content': '<p>'}}]})
        turn = self.answer['choices'][0]['message']
        self.body['messages'] = [dict(role='user', content='Create a.html')]
        turn['content'] = [page, write]
        self.assertIn('tool_calls', await self.send())
        self.assertIn('a.html was only shown', self.requests[1]['messages'][-1]['content'])
        # The model says it was meant as an answer: the client gets that answer.
        turn['content'] = [page, 'It is only an example.']
        self.assertEqual(json.loads(await self.send())['choices'][0]['message']['content'], page)
        # No file asked for: nothing to remind of.
        self.body['messages'] = [dict(role='user', content='Show me a paragraph')]
        self.requests.clear()
        turn['content'] = page
        await self.send()
        self.assertEqual(len(self.requests), 1)

    async def test_waits_for_a_busy_model(self):
        ok, self.answer = self.answer, 429
        with patch.object(adapter, 'PAUSE', .02):
            task = asyncio.create_task(self.send())
            await asyncio.sleep(.1)
            self.answer = 503
            await asyncio.sleep(.1)
            self.answer = ok
            self.assertIn('tool_calls', await task)
            self.answer = 429
            with patch.object(adapter, 'PATIENCE', .05):
                await self.send(429)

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
