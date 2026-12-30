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
        call = result('[[lmx:call]]{"text":"","calls":[{"name":"read","args":{"path":"a"}}]}',self.schemas,'auto')
        self.body['messages'].extend([dict(role='assistant',**call),
            dict(role='tool',tool_call_id=call['tool_calls'][0]['id'],content='ok')])
        self.assertEqual(prepare(self.body)[0][-1]['content'], '[[lmx:result]]ok')
        self.body['tool_choice'] = 'required'
        self.assertIn('Call the tool read now', prepare(self.body)[0][-1]['content'])

    def test_invalid_calls(self):
        for call in ('{"name":"delete","args":{}}', '{"name":"read","args":{"file":"a"}}',
                     '{"name":"read","args":{}}', None):
            text = '[[lmx:call]]{"text":"","calls":[%s]}' % call if call else 'not a call'
            with self.assertRaises(ValueError):
                result(text,self.schemas,'required')

    def test_unknown_result(self):
        self.body['messages'].append(dict(role='tool',tool_call_id='fake',content='ok'))
        with self.assertRaises(KeyError):
            prepare(self.body)

    def test_none(self):
        self.body['tool_choice']='none'
        self.assertFalse(prepare(self.body)[1])
