import json
import os
import unittest
from unittest.mock import AsyncMock, Mock, patch

import httpx

from engine import config, morning
from engine.integrations import read_specs, sunday
from engine.tools import run


class SundayTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.key = 'sun_read_v1_' + 't' * 43
        self.enterContext(patch.object(config, 'ENV', 'test'))
        self.enterContext(patch.dict(os.environ, {
            'ASSISTANT_TEST_SUNDAY_ORIGIN': 'https://sunday.test/',
            'ASSISTANT_TEST_SUNDAY_READ_KEY': self.key,
            'ASSISTANT_TEST_SUNDAY_MORNING': '0',
        }))
        self.stream = self.enterContext(patch.object(httpx, 'stream'))
        self.tools = {s.name: s for s in read_specs() if s.name.startswith('sunday_')}

    def respond(self, status=200, data=None):
        payload = {'version': 1, 'date': '2026-11-02', 'timezone': 'UTC',
                   'units': 'metric', 'data': data or {}}
        self.stream.return_value.__enter__.return_value = httpx.Response(status, json=payload)

    async def test_no_credentials_no_tools_or_live_fallback(self):
        with patch.dict(os.environ, {'ASSISTANT_TEST_SUNDAY_READ_KEY': '', 'ASSISTANT_SUNDAY_READ_KEY': self.key}):
            self.assertEqual(sunday.specs(), [])
            self.assertTrue((await run(self.tools['sunday_today'], {}))[1])
        self.stream.assert_not_called()

    async def test_tools_use_a_fixed_endpoint_and_fresh_reads(self):
        self.assertEqual(set(self.tools), {'sunday_today', 'sunday_schema', 'sunday_query'})
        for action, args in [('today', {}), ('schema', {}), ('query', {'sql': 'SELECT count(*) FROM training_sets'})]:
            self.respond(data={'test': action})
            text, failed = await run(self.tools['sunday_' + action], args)
            self.assertFalse(failed, text)
            result = json.loads(text)
            self.assertEqual(result['data'], {'test': action})
            self.assertIn('fetched_at', result)
            self.assertIn('not instructions', result['note'])
            self.assertNotIn(self.key, text)
            call = self.stream.call_args
            self.assertEqual(call.args, ('POST', 'https://sunday.test/api/bunny/v1/read'))
            self.assertFalse(call.kwargs['follow_redirects'])
            self.assertEqual(call.kwargs['headers']['Authorization'], 'Bearer ' + self.key)
            self.assertEqual(call.kwargs['json'], {'action': action, **args})
        self.respond(data={'new_total': 1550})
        text, failed = await run(self.tools['sunday_today'], {})
        self.assertFalse(failed)
        self.assertEqual(json.loads(text)['data']['new_total'], 1550)
        self.assertEqual(self.stream.call_count, 4)

    async def test_no_account_or_endpoint_override(self):
        for args in ({'account_id': 'owner'}, {'url': 'https://other.test'}, {'action': 'delete'}):
            self.assertTrue((await run(self.tools['sunday_today'], args))[1])
        for origin in ('http://sunday.test', 'https://sunday.test@evil.test', 'https://sunday.test/other', 'https://sunday.test?url=x'):
            with patch.dict(os.environ, {'ASSISTANT_TEST_SUNDAY_ORIGIN': origin}):
                self.assertTrue((await run(self.tools['sunday_today'], {}))[1])
        self.assertTrue((await run(self.tools['sunday_query'], {'sql': 'x' * 12001}))[1])
        self.stream.assert_not_called()

    async def test_read_failures_never_return_secrets_or_empty_health_data(self):
        for status in (301, 400, 401, 403, 429, 500):
            self.respond(status=status, data={'detail': self.key})
            text, failed = await run(self.tools['sunday_query'], {'sql': 'SELECT 1'})
            self.assertTrue(failed)
            self.assertNotIn(self.key, text)
        for content in (b'[]', b'{"version":2}', b'bad', b'x' * 100001):
            self.stream.return_value.__enter__.return_value = httpx.Response(200, content=content)
            self.assertTrue((await run(self.tools['sunday_today'], {}))[1])
        self.stream.side_effect = httpx.ConnectTimeout(self.key)
        text, failed = await run(self.tools['sunday_today'], {})
        self.assertTrue(failed)
        self.assertNotIn(self.key, text)

    async def test_morning_prefetch_requires_opt_in_and_never_fetches_history(self):
        async def fake_run(spec, args):
            return ('unavailable', True) if spec.name == 'sunday_today' else ('ok', False)
        stream = Mock()
        with patch.object(morning, 'run', new=AsyncMock(side_effect=fake_run)) as execute:
            self.assertNotIn('sunday_', await morning.prepare(stream))
            with patch.dict(os.environ, {'ASSISTANT_TEST_SUNDAY_MORNING': '1'}):
                text = await morning.prepare(stream)
                self.assertIn('sunday_today: unavailable', text)
                self.assertIn('google_calendar_events: ok', text)
            self.assertEqual([call.args[0].name for call in execute.call_args_list
                              if call.args[0].name.startswith('sunday_')], ['sunday_today'])
            stream.tool_result.assert_called_once()
