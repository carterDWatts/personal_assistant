import json
import os
import unittest
from unittest.mock import AsyncMock, Mock, patch

from engine.integrations.browser import bind_request, change_scope, resume_failed_open, specs
from engine.tools import ToolError


class BrowserTools(unittest.IsolatedAsyncioTestCase):
    def test_request_binds_the_selected_reminder_and_turn(self):
        args = {'operation':'open', 'url':'https://example.com/settings', 'task':'Manage account', 'session':'abc'}
        source = Mock()
        source.row.return_value = None
        source.value.return_value = "Cancel unused Example subscription"
        selected = {'kind':'reminder', 'id':'selected'}
        bound = bind_request(args, (15, 'can you', selected), source)
        self.assertTrue(bound['user_requested'])
        self.assertEqual(bound['change_scope'], 'renewal')
        source.value.assert_called_once()
        self.assertEqual(source.value.call_args.args[1], ('selected',))
        self.assertEqual(bind_request(args, (16, 'can you', None), source)['change_scope'], '')
        self.assertNotEqual(bound['session'], bind_request(args, (16, 'can you', None), source)['session'])
        with self.assertRaises(ToolError):
            bind_request(args, None, source)

    def test_short_reply_to_an_offer_in_plain_chat(self):
        args = {'operation':'open','url':'https://example.com','task':'Open settings','session':'abc'}
        source = Mock()
        source.row.return_value = {'role':'assistant','content':'It renews tomorrow. Would you like me to cancel your Example subscription?'}
        self.assertEqual(bind_request(args, (10, 'yes please', None), source)['change_scope'], 'renewal')
        source.row.return_value = {'role':'assistant','content':'You said you might cancel your Example subscription.'}
        self.assertEqual(bind_request(args, (10, 'yes', None), source)['change_scope'], '')
        self.assertEqual(bind_request(args, (10, 'yes', {'kind':'notice','id':'other'}), source)['change_scope'], '')

    def test_retry_recovers_the_selected_reminder_only_after_failed_opens(self):
        site = 'https://example.com/settings'
        args = {'operation':'open','url':site,'change_scope':''}
        source = Mock()
        source.value.return_value = 'Cancel unused Example subscription'
        original = {'text':'can you','notification':{'kind':'reminder','id':'selected'},
                    'urls':[site],'failed_opens':True}
        source.rows.return_value = [{'text':'try please','notification':None,'urls':[site],'failed_opens':True}, original]
        self.assertEqual(resume_failed_open(source, 'turn', 'try please', args)['change_scope'], 'renewal')
        for change in [{'failed_opens':False}, {'urls':['https://other.com']}, {'text':'look at my settings','notification':None}]:
            source.rows.return_value = [{**original, **change}, original]
            self.assertEqual(resume_failed_open(source, 'turn', 'retry', args)['change_scope'], '')
        source.reset_mock()
        self.assertIs(resume_failed_open(source, 'turn', 'try buying tickets', args), args)
        source.rows.assert_not_called()

    def test_scope_comes_from_request_and_target(self):
        site = 'https://example.com/settings'
        self.assertEqual(change_scope('Please turn off auto-renewal on Example', site), 'renewal')
        self.assertEqual(change_scope('Change Example settings for delivery day to Friday', site), 'settings')
        for text in ["Don't cancel my Example subscription", "How do I cancel my Example subscription?",
                     "Cancel Example subscription if there is no fee", "Cancel Acme membership"]:
            self.assertEqual(change_scope(text, site), '')
        self.assertEqual(change_scope('Cancel Example subscription','https://example.somewhere.com/'), '')

    async def test_device_session_binds_open_and_later_actions(self):
        command = AsyncMock(return_value={'snapshot':'revision'})
        browser, = specs(command)
        with patch('engine.integrations.web.destination') as public:
            await browser.fn({'operation':'open','url':'https://example.com','task':'Update my booking'})
            public.assert_called_once()
        owner = command.call_args.args[0]['session']
        await browser.fn({'operation':'act','snapshot':'revision','steps':[{'control':2}]})
        self.assertEqual(command.call_args.args[0]['session'], owner)
        self.assertEqual(command.call_args.args[0]['action'], 'browser')
        self.assertEqual(specs(None), [])

    async def test_incomplete_action_never_reaches_device(self):
        command = AsyncMock()
        browser, = specs(command)
        with self.assertRaises(ToolError):
            await browser.fn({'operation':'act','steps':[{'control':1}]})
        command.assert_not_called()

    async def test_browser_failure_distinguishes_open_from_uncertain_write(self):
        from engine.tools import run
        device = AsyncMock(side_effect=ToolError('This browser request is no longer active.'))
        browser, = specs(device)
        with patch('engine.integrations.web.destination'):
            text, failed = await run(browser, {'operation':'open','url':'https://example.com','task':'Check the account'})
        self.assertTrue(failed)
        self.assertFalse(json.loads(text)['page_observed'])
        text, failed = await run(browser, {'operation':'act','snapshot':'s','steps':[{'control':2}]})
        self.assertTrue(failed)
        self.assertEqual(json.loads(text)['outcome'], 'unverified')
        device.side_effect = ToolError('The action was not approved or control changed.')
        text, failed = await run(browser, {'operation':'act','snapshot':'s','steps':[{'control':2}]})
        self.assertTrue(failed)
        self.assertEqual(text,str(device.side_effect))

    @unittest.skipUnless(os.environ.get('ASSISTANT_LIVE_RECOVERY_TEST')=='1', 'Opt-in subscription test')
    async def test_model_finds_an_independent_source_after_device_failure(self):
        from dataclasses import replace
        from engine import config
        from engine.integrations import read_specs
        from engine.runtime.codex import CodexRuntime

        browser, = specs(AsyncMock(side_effect=ToolError('This browser request is no longer active.')))
        catalog = {spec.name:spec for spec in read_specs()}
        search = AsyncMock(return_value=[{'id':'a123','subject':'Updated pickup time for order BX82'}])
        async def read(args):
            if args['message_id'] != 'a123':
                raise ToolError('Unknown message')
            return {'subject':'Updated pickup time for order BX82','body':'We moved pickup to 4:35 PM today. This replaces the original time.'}
        tools = [browser, replace(catalog['google_mail_search'], fn=search), replace(catalog['google_mail_read'], fn=read)]
        runtime = CodexRuntime(persistent=False)
        try:
            await runtime.open(config.prompt('persona'), tools)
            calls, replies = [], []
            with patch('engine.integrations.web.destination'):
                async for event in runtime.send('Start with my order page at https://example.com/orders. '
                        'What time should I leave to arrive at the revised pickup time for order BX82? It takes me 25 minutes to drive there.',
                        effort=config.WRITTEN_EFFORT):
                    if event.kind == 'tool_use':
                        calls.append(event.name)
                    if event.kind == 'assistant_text':
                        replies.append(event.text)
            self.assertIn('website_browser', calls)
            self.assertEqual(calls.count('website_browser'), 1, calls)
            self.assertIn('google_mail_read', calls)
            self.assertRegex(' '.join(replies), r'(?:4|16):10')
        finally:
            await runtime.close()
