import unittest
from privatelm_tools import prepare, result


class ToolTests(unittest.TestCase):
    def setUp(self):
        self.body = {'messages':[{'role':'user','content':'read a file'}],
                     'tools':[{'type':'function','function':{'name':'read','parameters':{
                         'type':'object','properties':{'path':{'type':'string'}},
                         'required':['path'],'additionalProperties':False}}}]}
        _, self.schemas, _ = prepare(self.body)

    def test_roundtrip(self):
        call = result('{"tool":"read","arguments":{"path":"a"}}',self.schemas,'auto')
        self.body['messages'].extend([dict(role='assistant',**call),
            dict(role='tool',tool_call_id=call['tool_calls'][0]['id'],content='ok')])
        prompt = prepare(self.body)[0][-1]['content']
        self.assertIn('tool_result', prompt)
        self.assertIn('final answer in plain text', prompt)
        self.assertNotIn('Copy the full absolute file path', prompt)
        self.body['tool_choice'] = 'required'
        self.assertIn('Copy the full absolute file path', prepare(self.body)[0][-1]['content'])

    def test_invalid_calls(self):
        for text in ['{"tool":"delete","arguments":{}}',
                     '{"tool":"read","arguments":{"path":1}}',
                     '{"tool":"read","arguments":{}}','not a call']:
            with self.assertRaises(ValueError):
                result(text,self.schemas,'required')

    def test_unknown_result(self):
        self.body['messages'].append(dict(role='tool',tool_call_id='fake',content='ok'))
        with self.assertRaises(KeyError):
            prepare(self.body)

    def test_none(self):
        self.body['tool_choice']='none'
        self.assertFalse(prepare(self.body)[1])
