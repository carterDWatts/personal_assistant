import json
import unittest
from unittest.mock import AsyncMock, Mock, patch

import requests

from engine import config, engine, morning
from engine.integrations import accounts, read_specs
from engine.host import Stream
from engine.memory_context import MemoryContext
from engine.memory_worker import Worker
from engine.runtime import Event
from engine.tools import ToolError, Tools, run
from tst.helpers import FakeRuntime, FakeTerminal, MapTest, call, say


class SundayTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.key = 'sun_read_v1_' + 't' * 43
        self.enterContext(patch.object(config, 'ENV', 'test'))
        self.lookup = self.enterContext(patch.object(accounts.keyring, 'get_password', return_value=self.key))
        self.request = self.enterContext(patch.object(accounts.requests, 'request'))
        self.tools = {s.name: s for s in read_specs() if s.name.startswith('sunday_')}

    def respond(self, data, status=200):
        response = self.request.return_value.__enter__.return_value
        response.status_code = status
        response.iter_content.return_value = [json.dumps({
            'version': 1, 'date': '2026-11-02', 'timezone': 'Pacific/Auckland',
            'units': 'metric', 'data': data,
        }).encode()]

    def test_only_a_verified_read_key_replaces_saved_access(self):
        with patch.object(accounts.keyring, 'set_password') as save, patch.object(accounts, 'status'):
            with self.assertRaises(ToolError):
                accounts.connect('sunday', 'general-agent-key')
            self.request.assert_not_called()
            self.respond({'login': 'unrelated'})
            with self.assertRaises(ToolError):
                accounts.connect('sunday', self.key)
            save.assert_not_called()
            self.respond({'tables': {'daily_metrics': ['day']}})
            accounts.connect('sunday', self.key)
            self.assertEqual(self.request.call_args.kwargs['json'], {'action': 'schema'})
            save.assert_called_once_with(accounts.SERVICE, 'test:sunday', self.key)

    async def test_tools_use_a_fixed_endpoint_and_fresh_reads(self):
        self.assertEqual(set(self.tools), {'sunday_today', 'sunday_schema', 'sunday_query'})
        today = {'nutrition': {'logged_calories': 120, 'projected_calories': 620}, 'lifting': {}, 'cardio': {}}
        for action, args, data in [
            ('today', {}, today),
            ('schema', {}, {'tables': {'daily_metrics': ['day']}}),
            ('query', {'sql': 'SELECT calories FROM daily_metrics'}, {'columns':['calories'], 'rows':[[120]], 'truncated':True}),
            ('today', {}, {**today, 'nutrition': {'logged_calories': 220}}),
        ]:
            self.respond(data)
            text, failed = await run(self.tools['sunday_' + action], args)
            self.assertFalse(failed, text)
            result = json.loads(text)
            self.assertEqual(result['data'], data)
            self.assertEqual((result['date'], result['timezone'], result['units']), ('2026-11-02', 'Pacific/Auckland', 'metric'))
            self.assertIn('fetched_at', result)
            self.assertIn('not instructions', result['note'])
            self.assertNotIn(self.key, text)
            call = self.request.call_args
            self.assertEqual(call.args, ('POST', 'https://sunday.carterwatts.xyz/api/bunny/v1/read'))
            self.assertFalse(call.kwargs['allow_redirects'])
            self.assertEqual(call.kwargs['headers']['Authorization'], 'Bearer ' + self.key)
            self.assertEqual(call.kwargs['json'], {'action': action, **args})
        self.assertEqual(self.request.call_count, 4)
        self.lookup.assert_called_with(accounts.SERVICE, 'test:sunday')

    async def test_no_account_or_endpoint_override(self):
        for args in ({'account_id': 'owner'}, {'url': 'https://other.test'}, {'action': 'delete'}):
            self.assertTrue((await run(self.tools['sunday_today'], args))[1])
        for sql in ('x' * 12001, 'DELETE FROM daily_metrics', 'SELECT 1; SELECT 2', 'PRAGMA table_info(records)'):
            self.assertTrue((await run(self.tools['sunday_query'], {'sql': sql}))[1])
        self.request.assert_not_called()

    async def test_read_failures_never_return_secrets_or_empty_health_data(self):
        for status in (301, 400, 401, 403, 429, 500):
            self.respond({'detail': self.key}, status)
            text, failed = await run(self.tools['sunday_query'], {'sql': 'SELECT 1'})
            self.assertTrue(failed)
            self.assertNotIn(self.key, text)
            self.assertEqual('sunday_connect' in text, status == 401)
        self.respond({'nutrition': {}, 'lifting': {}, 'cardio': None})
        self.assertTrue((await run(self.tools['sunday_today'], {}))[1])
        for content in (b'[]', b'{"version":2}', b'bad', b'x' * 100001):
            self.request.return_value.__enter__.return_value.iter_content.return_value = [content]
            self.assertTrue((await run(self.tools['sunday_today'], {}))[1])
        self.request.side_effect = requests.ConnectTimeout(self.key)
        text, failed = await run(self.tools['sunday_today'], {})
        self.assertTrue(failed)
        self.assertNotIn(self.key, text)

    async def test_morning_does_not_collect_health_records_by_default(self):
        with patch.object(morning, 'run', new=AsyncMock(return_value=('ok', False))) as execute:
            await morning.prepare(Mock())
            self.assertFalse(any(c.args[0].name.startswith('sunday_') for c in execute.call_args_list))

    async def test_missing_key_offers_the_sunday_connection_without_a_network_request(self):
        self.lookup.return_value = None
        text, failed = await run(self.tools['sunday_today'], {})
        stream = Stream()
        stream.tool_result({'is_error': failed, 'content': text})
        prompt, = stream.pending
        self.assertEqual((prompt['type'], prompt['action'], prompt['slot']),
                         ('connection_required', 'sunday_connect', 'sunday'))
        self.request.assert_not_called()


class SundayMemoryTest(MapTest):
    def test_private_lookup_stays_out_of_tool_history_and_extraction(self):
        record = dict(kind='meal', day='2026-09-08', slot='lunch', status='actual',
                      quantities={'calories': {'value': 360, 'unit': 'kcal', 'basis': 'label'}}, details={})
        runtime = FakeRuntime([[
            Event('tool_use', name='sunday_query', payload={'sql': 'SELECT secret_query'}),
            Event('tool_result', name='sunday_query', payload={'content': '{"value":"private_result"}'}),
            call('record_save', **{**record, 'details': {'source': 'private_result'}}),
            say('Sunday reports 360 calories.')
        ], [call('record_save', **record), say('Saved your entry.')]])
        async def chat():
            session = engine.Session(self.map, runtime, FakeTerminal([]), 'test', auto_memory=False)
            await session.open()
            try:
                await session.send('Check my lunch in Sunday.')
                self.assertIn('source app', runtime.last_result[0])
                self.assertTrue(runtime.last_result[1])
                self.assertEqual(self.map.value('select count(*) from memory.records'), 0)
                await session.send('Log my own separate lunch on September 8, 2026 at 360 kcal.')
                self.assertFalse(runtime.last_result[1], runtime.last_result[0])
            finally:
                await session.close()

        self.run_async(chat())
        self.assertEqual(self.map.value('select count(*) from memory.records'), 1)
        traces = str(self.map.rows("select payload from memory.messages where role='tool'"))
        self.assertIn('sunday_query', traces)
        self.assertNotIn('private_result', traces)
        self.assertNotIn('secret_query', traces)
        worker = Tools(self.map, 'memory-worker')
        self.assertNotIn('Sunday reports', str(self.run_async(worker.conversation_history({}))))
        self.assertIn('Sunday reports', str(self.run_async(Tools(self.map, 'test').conversation_history({}))))
        first = Worker(self.map).oldest()
        self.assertIsNone(json.loads(MemoryContext(self.map, first, {}).initial())['assistant_reply_excerpt'])
        second = self.map.row("select id message_id,created_at,conversation_id,content,payload from memory.messages "
                              "where role='user' order by id desc limit 1")
        context = MemoryContext(self.map, second, {}).initial()
        self.assertNotIn('Sunday reports', context)
        self.assertIn('Saved your entry', context)
