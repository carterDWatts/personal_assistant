import asyncio
import unittest
from engine.runtime.codex import CodexRuntime
from engine.runtime import ProviderUnavailable
from engine.tools import ToolSpec


class codex_test(unittest.IsolatedAsyncioTestCase):
    async def test_saved_astra_selection_routes_to_the_current_model(self):
        from unittest.mock import AsyncMock, patch
        from engine import models

        runtime = AsyncMock()
        runtime.request.return_value = {"data": [
            {"model": "gpt-6-astra"}, {"model": "gpt-6.2-astra", "displayName": "GPT-6.2-Astra"},
            {"model": "another-model"}, {"model": "hidden-model", "hidden": True},
        ]}
        with patch.object(models, "CodexRuntime", return_value=runtime):
            choices = [m for m in await models.available() if m["runtime"] == "codex"]
        self.assertEqual([(m["id"], m["model"], m["name"]) for m in choices], [
            ("codex/gpt-6-astra", "gpt-6.2-astra", "GPT-6.2-Astra"),
            ("codex/another-model", "another-model", "another-model"),
        ])

    async def test_provider_failure_exposes_status_without_raw_payload(self):
        runtime = CodexRuntime(); runtime.session_id = 'thread'
        async def request(method, params): return {'turn': {'id': 'turn'}}
        runtime.request = request
        await runtime.events.put({'method': 'turn/completed', 'params': {'threadId': 'thread', 'turn': {
            'id': 'turn', 'status': 'failed', 'error': {'message': 'unexpected status 404 Not Found: private diagnostic payload'}}}})
        with self.assertRaises(ProviderUnavailable) as caught:
            async for _ in runtime.send('Hello'): pass
        self.assertIn('HTTP 404', str(caught.exception))
        self.assertNotIn('private diagnostic', str(caught.exception))
        self.assertTrue(runtime.needs_reseed)

    async def test_compaction_invalidates_cached_context(self):
        import json
        runtime = CodexRuntime()
        runtime.session_id = 'thread'
        class Process:
            stdout = asyncio.StreamReader()
        runtime.process = Process()
        runtime.process.stdout.feed_data((json.dumps({'method':'thread/compacted','params':{'threadId':'thread'}})+'\n').encode())
        runtime.process.stdout.feed_eof()
        await runtime._read()
        self.assertEqual(runtime.context_revision, 1)

    async def test_streaming_tool_round_trip(self):
        runtime = CodexRuntime(model="selected-model")
        runtime.session_id = 'thread'
        written = []
        async def request(method, params):
            self.assertEqual(params.get('model'), 'selected-model')
            return {'turn': {'id':'turn'}}
        async def write(message): written.append(message)
        async def tool(args): return {'answer': args['value']}
        runtime.request, runtime._write = request, write
        runtime.tools = {'lookup': ToolSpec('lookup','Lookup',{'type':'object','properties':{'value':{'type':'integer'}},'required':['value']},tool)}
        events = [
            {'id':20,'method':'item/tool/call','params':{'threadId':'thread','tool':'lookup','arguments':{'value':7}}},
            {'method':'item/agentMessage/delta','params':{'threadId':'thread','delta':'Seven.'}},
            {'method':'item/completed','params':{'threadId':'thread','item':{'type':'agentMessage','text':'Seven.'}}},
            {'method':'turn/completed','params':{'threadId':'thread','turn':{'id':'turn','status':'completed'}}},
        ]
        for event in events: await runtime.events.put(event)
        received = [event async for event in runtime.send('lookup')]
        self.assertEqual([e.kind for e in received],['tool_use','tool_result','text','assistant_text','done'])
        self.assertTrue(written[0]['result']['success'])
        self.assertEqual(written[0]['id'],20)

    async def test_effort_is_scoped_to_one_turn(self):
        runtime = CodexRuntime(effort="low")
        runtime.session_id = "thread"
        efforts = []
        async def request(method, params):
            efforts.append(params["effort"])
            return {"turn":{"id":"turn"}}
        runtime.request = request
        for options in ({"effort":"high"}, {"effort":"medium"}, {}):
            await runtime.events.put({"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"turn","status":"completed"}}})
            async for _ in runtime.send("Hello", **options):
                pass
        self.assertEqual(efforts, ["high","medium","low"])

    async def test_bad_arguments_do_not_execute_tool(self):
        runtime = CodexRuntime(); runtime.session_id = 'thread'
        called=[];written=[]
        async def tool(args): called.append(args)
        async def request(method,params):return {'turn':{'id':'turn'}}
        async def write(message):written.append(message)
        runtime.request,runtime._write=request,write
        runtime.tools={'lookup':ToolSpec('lookup','Lookup',{'type':'object','required':['id'],'properties':{'id':{'type':'integer'}}},tool)}
        await runtime.events.put({'id':1,'method':'item/tool/call','params':{'threadId':'thread','tool':'lookup','arguments':{}}})
        await runtime.events.put({'method':'turn/completed','params':{'threadId':'thread','turn':{'id':'turn','status':'failed'}}})
        with self.assertRaises(RuntimeError):
            async for _ in runtime.send('test'):pass
        self.assertEqual(called,[])
        self.assertFalse(written[0]['result']['success'])

    async def test_disconnect_fails_pending_requests(self):
        runtime=CodexRuntime()
        class Process:
            stdout=asyncio.StreamReader()
        runtime.process=Process()
        future=asyncio.get_running_loop().create_future();runtime.pending[1]=future
        runtime.process.stdout.feed_eof()
        await runtime._read()
        with self.assertRaises(RuntimeError):await future
        self.assertIsInstance(await runtime.events.get(),RuntimeError)

    async def test_interrupt_during_turn_start_is_not_lost(self):
        runtime = CodexRuntime(); runtime.session_id = 'thread'
        requested = []
        async def request(method, params):
            requested.append(method)
            if method == 'turn/start':
                await runtime.interrupt()
                return {'turn': {'id': 'turn'}}
            return {}
        runtime.request = request
        await runtime.events.put({'method':'turn/completed','params':{'threadId':'thread','turn':{'id':'turn','status':'interrupted'}}})
        with self.assertRaises(RuntimeError):
            async for _ in runtime.send('test'): pass
        self.assertEqual(requested, ['turn/start', 'turn/interrupt'])
        self.assertFalse(runtime.interrupt_requested)

    async def test_timeout_does_not_interrupt_the_next_turn(self):
        runtime=CodexRuntime();runtime.session_id='thread'
        requests=[];number=0
        async def request(method,params):
            nonlocal number
            requests.append(method)
            if method=='turn/start':
                number+=1;return {'turn':{'id':str(number)}}
            return {}
        class TimeoutQueue:
            async def get(self):raise asyncio.TimeoutError()
        runtime.request=request;runtime.events=TimeoutQueue()
        with self.assertRaisesRegex(RuntimeError,'timed out'):
            async for _ in runtime.send('First'):pass
        self.assertFalse(runtime.interrupt_requested)
        self.assertTrue(runtime.needs_reseed)
        self.assertIsNone(runtime.turn_id)
        runtime.events=asyncio.Queue()
        await runtime.events.put({'method':'turn/completed','params':{'threadId':'thread','turn':{'id':'2','status':'completed'}}})
        async for _ in runtime.send('Next'):pass
        self.assertEqual(requests,['turn/start','turn/interrupt','turn/start'])

    async def test_restart_preserves_search_policy(self):
        from unittest.mock import AsyncMock,patch
        runtime=CodexRuntime();runtime.web_search=True
        with patch.object(CodexRuntime,'close',new_callable=AsyncMock),patch.object(CodexRuntime,'open',new_callable=AsyncMock):
            await runtime.restart('system',[])
        self.assertTrue(runtime.web_search)
        self.assertFalse(CodexRuntime().web_search)
