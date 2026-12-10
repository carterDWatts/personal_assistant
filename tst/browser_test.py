import unittest
from unittest.mock import AsyncMock, patch

from engine.integrations.browser import specs
from engine.tools import ToolError


class BrowserTools(unittest.IsolatedAsyncioTestCase):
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
