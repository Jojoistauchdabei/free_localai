"""Run from repository root with PYTHONPATH=tool and aiohttp installed."""
import json
import unittest
import test_privatelm_tools_http as fixture
import privatelm_tools as adapter


class Probe(fixture.AdapterTests):
    async def test_cap(self):
        self.answer['choices'][0].update(finish_reason='length', message={'role': 'assistant', 'content': 'partial'})
        self.answer['usage'] = dict(prompt_tokens=21, completion_tokens=1, total_tokens=22)
        print(await self.send())
        self.body.update(stream=True, stream_options={'include_usage': True})
        print(await self.send())

    async def test_mixed(self):
        def call(name):
            return {'function': {'name': name, 'arguments': json.dumps({'path': 'fixture.txt'})}}
        delta = {'tool_calls': [call('write'), call('read')]}
        adapter.check_repeat(delta, {adapter.same_call(delta['tool_calls'][0]['function']): 1})
        print('remaining', [c['function']['name'] for c in delta['tool_calls']])


if __name__ == '__main__':
    unittest.main(defaultTest=['Probe.test_cap', 'Probe.test_mixed'])
