import asyncio
import unittest
from unittest.mock import patch

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

import privatelm_tools as adapter


class SlowLocal(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.release = asyncio.Event()
        self.closed = asyncio.Event()

        async def generate(req):
            self.payload = await req.json()
            try:
                await self.release.wait()
                return web.json_response(dict(model=adapter.MODEL, choices=[dict(
                    index=0, finish_reason='stop', message=dict(role='assistant', content='OK'))]))
            finally:
                self.closed.set()

        upstream = web.Application()
        upstream.router.add_post('/v1/chat/completions', generate)
        server = TestServer(upstream, host='127.0.0.1', port=0)
        self.addAsyncCleanup(server.close)
        await server.start_server()
        for key, value in [('URL', str(server.make_url('/v1'))), ('HEARTBEAT', .02),
                           ('DEADLINE', 2), ('lock', asyncio.Lock())]:
            self.enterContext(patch.object(adapter, key, value, create=True))
        app = web.Application()
        app.router.add_post('/chat', adapter.chat)
        self.client = TestClient(TestServer(app, host='127.0.0.1', port=0))
        self.addAsyncCleanup(self.client.close)
        await self.client.start_server()
        self.body = dict(model=adapter.MODEL, stream=True, messages=[
            dict(role='user', content=' synthetic' * 2048)])

    async def test_header_before_answer(self):
        r = await asyncio.wait_for(self.client.post('/chat', json=self.body), .5)
        self.assertTrue((await r.content.readline()).startswith(b':'))
        self.release.set()
        text = await r.text()
        self.assertIn('"content": "OK"', text)
        self.assertEqual(text.count('[DONE]'), 1)

    async def test_disconnect(self):
        r = await asyncio.wait_for(self.client.post('/chat', json=self.body), .5)
        r.close()
        await asyncio.wait_for(self.closed.wait(), .5)
        self.assertFalse(adapter.lock.locked())

    async def test_deadline(self):
        adapter.DEADLINE = .12
        r = await self.client.post('/chat',json=self.body)
        text = await r.text()
        self.assertIn('timeout',text)
        self.assertNotIn('[DONE]',text)
        self.assertNotIn('tool_calls',text)

    async def test_budget(self):
        self.release.set()
        for limit in [True, 0, -1, 1.2, 262144]:
            r = await self.client.post('/chat',json=dict(self.body,max_tokens=limit))
            self.assertEqual(r.status,400)

    async def test_history_and_limit(self):
        self.release.set()
        messages = [dict(role=('user', 'assistant')[i % 2], content=str(i))
                    for i in range(23)]
        r = await self.client.post('/chat', json=dict(
            self.body, messages=messages, stream=False, max_completion_tokens=17))
        self.assertEqual(r.status, 200)
        self.assertEqual(self.payload['messages'], messages)
        self.assertEqual(self.payload['max_tokens'], 17)

    async def test_queue_is_inside_deadline(self):
        adapter.DEADLINE = .1
        async with adapter.lock:
            r = await self.client.post('/chat', json=dict(self.body, stream=False))
            self.assertEqual(r.status, 504)
            self.assertFalse(hasattr(self, 'payload'))
