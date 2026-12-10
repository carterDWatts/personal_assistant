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
