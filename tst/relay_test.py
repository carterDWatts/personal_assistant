import asyncio
import uuid
from unittest.mock import patch, AsyncMock

import psycopg

from engine.db import Map, jsonb
from engine.host import Host
from engine.relay import Relay, LeaseLost
from engine.runtime import Event
from tst.helpers import MapTest, FakeRuntime, say


class relay_test(MapTest):
    def test_background_speech_never_reaches_chat_audio_or_memory(self):
        from engine.voice.intent import BACKGROUND
        async def check():
            relay_map = Map(self.map.url)
            relay = Relay(relay_map)
            relay.acquire()
            relay.capabilities({'speech': True})
            runtime = FakeRuntime([
                [say("What time?")],
                [Event("text", text=piece) for piece in ("  [[", "background", "]]")] + [say(BACKGROUND)],
                [Event("text", text="At "), Event("text", text="six."), say("At six.")],
            ])
            host = Host(relay, self.map, lambda:runtime)
            audio = []
            host.stream.audio = audio.append

            async def speak(text):
                self.client("submit", {"client_message_id":str(uuid.uuid4()), "speech":True, "text":text})
                turn = relay.claim()
                await host.process(turn)
                return self.map.rows("select payload from assistant.events where turn_id=%s order by cursor", (turn["id"],))

            try:
                await speak("Can we meet?")
                audio.clear()
                events = await speak("You're listening to WXYZ. Back after these ads.")
                self.assertIn("Microphone transcript:", runtime.sent[1])
                self.assertEqual(audio, [])
                self.assertEqual([e["payload"]["type"] for e in events], ["start", "voice_ignored", "timing", "end"])
                self.assertEqual(events[-1]["payload"]["status"], "completed")
                await speak("Six.")
                self.assertEqual(audio, ["At ", "six."])
                self.assertEqual([m["content"] for m in self.client("bootstrap")["history"]],
                                 ["Can we meet?", "What time?", "Six.", "At six."])
                self.assertEqual(self.map.value("select count(*) from memory.memory_jobs"), 2)
            finally:
                await host.close_session()
                relay_map.close()
        self.run_async(check())

    def setUp(self):
        super().setUp()
        self.map.execute('truncate assistant.owner,assistant.host cascade')
        self.owner, self.device = uuid.uuid4(), uuid.uuid4()
        self.map.execute('insert into assistant.owner(user_id) values(%s)', (self.owner,))
        self.client('register', {'name': 'Test phone'})
        self.relay = Relay(self.map)

    def tearDown(self):
        if getattr(self, 'map', None):
            self.map.execute('truncate assistant.owner,assistant.host cascade')
        super().tearDown()

    def client(self, action, args=None, owner=None, device=None):
        return self.map.value('select public.assistant_client(%s,%s,%s,%s)',
                              (owner or self.owner, device or self.device, action, jsonb(args or {})))

    def submit(self, text='Hello', message=None):
        return self.client('submit', {'client_message_id': str(message or uuid.uuid4()), 'text': text})

    def test_lock_screen_cannot_fall_through_to_full_chat(self):
        self.relay.acquire()
        data = {'client_message_id': str(uuid.uuid4()), 'mode': 'quick', 'text': 'Start my morning'}
        with self.assertRaisesRegex(psycopg.Error, 'invalid_request'):
            self.client('submit', data)
        self.relay.capabilities({'quick_voice': True})
        receipt = self.client('submit', data)
        self.assertEqual(self.client('submit', data)['turn_id'], receipt['turn_id'])
        for mode in ('talk', 'quick_schedule'):
            with self.assertRaisesRegex(psycopg.Error, 'idempotency_conflict'):
                self.client('submit', {**data, 'mode': mode})

        async def check():
            host = Host(self.relay, self.map, lambda: self.fail('Opened full chat'))
            host.day = {'calendar': {'secret': 'unrelated-event'}}
            audio = []
            host.stream.audio = audio.append
            runtime = FakeRuntime([[say('[[unlock]]')]])
            with patch('engine.voice.quick.CodexRuntime', return_value=runtime) as make:
                await host.process(self.relay.claim())
                make.assert_called_once_with(persistent=False, effort='low')
            self.assertIsNone(runtime.opened['resume'])
            self.assertTrue(runtime.opened['system_prompt'].endswith('null'))
            self.assertFalse(runtime.tools)
            self.assertTrue(runtime.closed)
            self.assertIn('Unlock', audio[0])
            self.assertTrue(self.map.value("select (payload->>'unlock')::boolean from assistant.events where payload->>'type'='quick_result'"))
            self.assertEqual(self.client('bootstrap')['history'], [])
            self.assertEqual(self.map.value('select count(*) from memory.memory_jobs'), 0)
        self.run_async(check())

    def test_reply_gateway_is_private(self):
        for role in ('anon','authenticated'):
            for name in ('assistant_client','assistant_client_before_replies'):
                self.assertFalse(self.map.value("select has_function_privilege(%s,%s,'EXECUTE')",(role,'public.'+name+'(uuid,uuid,text,jsonb)')))
            self.assertFalse(self.map.value("select has_table_privilege(%s,'assistant.reply_deliveries','SELECT')",(role,)))

    def test_offline_reply_is_saved_without_an_alert(self):
        self.map.execute("insert into assistant.push_devices(device_id,token,environment) values(%s,%s,'sandbox')",(self.device,'a'*64))
        async def check():
            relay_map=Map(self.map.url); relay=Relay(relay_map); relay.acquire()
            host=Host(relay,self.map,lambda:FakeRuntime([[say('Your answer is ready.')]]))
            try:
                self.submit()
                await host.process(relay.claim())
                self.assertEqual(self.map.value('select count(*) from assistant.reply_deliveries'),0)
                self.assertEqual(self.client('bootstrap')['history'][-1]['content'],'Your answer is ready.')
            finally:
                await host.close_session(); relay_map.close()
        self.run_async(check())

    def test_speech_cleanup_expires_only_old_audio_in_bounded_batches(self):
        from engine.speech import Speech
        from types import SimpleNamespace
        import time
        old_audio = {'type': 'speech', 'text': 'Keep the transcript', 'url': 'data:audio/wav;base64,AAA='}
        for _ in range(105):
            self.map.execute("insert into assistant.events(user_id,payload,created_at) values(%s,%s,now()-interval '20 minutes')",
                             (self.owner, jsonb(old_audio)))
        fresh = self.map.value("insert into assistant.events(user_id,payload) values(%s,%s) returning cursor",
                               (self.owner, jsonb(old_audio)))
        unrelated = self.map.value("insert into assistant.events(user_id,payload,created_at) values(%s,%s,now()-interval '20 minutes') returning cursor",
                                   (self.owner, jsonb({'type': 'image', 'url': 'https://example.test/image'})))
        async def call(fn, *args): return fn(*args)
        speech = Speech(SimpleNamespace(relay=self.relay, call=call))
        speech.last_cleanup = time.monotonic()
        asyncio.run(speech.cleanup())
        self.assertEqual(self.map.value("select count(*) from assistant.events where payload->>'type'='speech' and payload ? 'url'"), 6)
        self.assertEqual(self.map.value("select count(*) from assistant.events where payload->>'text'='Keep the transcript'"), 106)
        self.assertTrue(self.map.value("select payload ? 'url' from assistant.events where cursor=%s", (fresh,)))
        self.assertTrue(self.map.value("select payload ? 'url' from assistant.events where cursor=%s", (unrelated,)))
        speech.last_audio_cleanup = 0
        asyncio.run(speech.cleanup())
        self.assertEqual(self.map.value("select count(*) from assistant.events where payload->>'type'='speech' and payload ? 'url'"), 1)

    def test_quiet_continuation_requires_latest_completed_offer_on_same_device(self):
        self.relay.acquire()
        original = self.submit()
        turn = self.relay.claim()
        self.relay.publish(turn['id'], [{'type':'morning_pause', 'anchor':'42'}])
        self.assertEqual(self.client('continue_morning', original)['status'], 'skipped')
        self.relay.finish(turn['id'], 'completed')
        other = str(uuid.uuid4())
        self.client('register', {'name':'Other'}, device=other)
        self.assertEqual(self.client('continue_morning', original, device=other)['status'], 'skipped')
        accepted = self.client('continue_morning', original)
        self.assertEqual(accepted['status'], 'queued')
        self.assertEqual(self.client('continue_morning', original)['status'], 'skipped')
        next_turn = self.relay.claim()
        self.assertEqual(next_turn['invocation'], 'morning_continue')
        self.relay.finish(next_turn['id'], 'completed')
        self.assertEqual(self.client('continue_morning', accepted)['status'], 'skipped')

    def test_model_and_speech_selection_are_validated_and_retry_safe(self):
        self.relay.acquire()
        self.relay.capabilities({'models': [{'id': 'codex/test', 'runtime': 'codex', 'model': 'test'}], 'speech': True})
        self.assertTrue(self.client('bootstrap')['capabilities']['speech'])
        args = {'text': 'Hello', 'client_message_id': str(uuid.uuid4()), 'model': 'missing'}
        with self.assertRaisesRegex(psycopg.Error, 'model_unavailable'):
            self.client('submit', args)
        args.update(model='codex/test', speech=True)
        first = self.client('submit', args)
        self.assertEqual(first, self.client('submit', args))
        with self.assertRaisesRegex(psycopg.Error, 'idempotency_conflict'):
            self.client('submit', {**args, 'speech': False})
        turn = self.relay.claim()
        self.assertEqual(turn['model'], 'codex/test')
        self.assertTrue(turn['speech'])
        self.relay.finish(turn['id'], 'completed')
        self.assertTrue(self.relay.publish_speech(turn['id'], {'type': 'speech', 'seq': 1}))
        self.client('cancel', first)
        self.assertFalse(self.relay.publish_speech(turn['id'], {'type': 'speech', 'seq': 2}))

    def test_voice_selection_is_allowlisted_and_retry_safe(self):
        self.relay.acquire()
        self.relay.capabilities({'speech': True, 'voices': [{'id': 'texas', 'name': 'Bill'}]})
        args = {'text': 'Hello', 'client_message_id': str(uuid.uuid4()), 'speech': True, 'voice': 'texas'}
        first = self.client('submit', args)
        self.assertEqual(first, self.client('submit', args))
        with self.assertRaisesRegex(psycopg.Error, 'idempotency_conflict'):
            self.client('submit', {**args, 'voice': 'british'})
        self.assertEqual(self.relay.claim()['voice'], 'texas')
        with self.assertRaisesRegex(psycopg.Error, 'voice_unavailable'):
            self.client('submit', {**args, 'client_message_id': str(uuid.uuid4()), 'voice': 'https://private/audio'})

    def test_inline_audio_expires_without_erasing_reply_text(self):
        from engine.speech import Speech
        from types import SimpleNamespace
        import time
        self.relay.acquire()
        self.submit()
        turn = self.relay.claim()
        self.relay.publish_speech(turn['id'], {'type': 'speech', 'url': 'data:audio/mp4;base64,YXVkaW8=', 'text': 'Hello'})
        self.map.execute("update assistant.events set created_at=now()-interval '11 minutes'")
        async def call(method, *args): return method(*args)
        speech = Speech(SimpleNamespace(relay=self.relay, call=call))
        speech.last_cleanup = time.monotonic()
        asyncio.run(speech.cleanup())
        payload = self.client('events')['events'][-1]['payload']
        self.assertNotIn('url', payload)
        self.assertEqual(payload['text'], 'Hello')

    def test_publication_waiting_for_cancel_does_not_send_audio(self):
        from concurrent.futures import ThreadPoolExecutor
        import time
        self.relay.acquire()
        self.submit()
        turn = self.relay.claim()
        other = Map(self.map.url)
        publisher = Relay(other, self.relay.worker_id)
        try:
            with ThreadPoolExecutor(max_workers=1) as pool:
                with self.map.conn.transaction():
                    self.map.execute('select user_id from assistant.owner for update')
                    pending = pool.submit(publisher.publish_speech, turn['id'], {'type': 'speech', 'seq': 1})
                    # Confirm the publisher actually reached the locked row before cancelling.
                    for _ in range(100):
                        waiting = self.map.value("select cardinality(pg_blocking_pids(%s))>0",
                                                 (other.conn.info.backend_pid,))
                        if waiting: break
                        time.sleep(.01)
                    self.assertTrue(waiting)
                    self.client('cancel', {'turn_id': str(turn['id'])})
                self.assertFalse(pending.result(timeout=3))
            self.assertNotIn('speech', [e['payload']['type'] for e in self.client('events')['events']])
        finally:
            other.close()

    def test_owner_and_revocation_are_enforced(self):
        with self.assertRaisesRegex(psycopg.Error, 'account_denied'):
            self.client('bootstrap', owner=uuid.uuid4())
        with self.assertRaisesRegex(psycopg.Error, 'device_denied'):
            self.client('events', device=uuid.uuid4())
        self.client('revoke', {'device_id': str(self.device)})
        for action in ('bootstrap', 'events', 'register'):
            with self.assertRaisesRegex(psycopg.Error, 'device_denied'):
                self.client(action, {'name': 'Reused device'})

    def test_retry_is_idempotent_and_another_turn_is_busy(self):
        message = uuid.uuid4()
        first = self.submit(message=message)
        self.assertEqual(first, self.submit(message=message))
        with self.assertRaisesRegex(psycopg.Error, 'idempotency_conflict'):
            self.submit('Changed text', message)
        with self.assertRaisesRegex(psycopg.Error, 'conversation_busy'):
            self.submit()
        self.assertEqual(self.map.value('select count(*) from assistant.turns'), 1)

    def test_offline_submit_and_queued_cancel(self):
        self.assertFalse(self.client('bootstrap')['host']['online'])
        turn = self.submit()
        self.assertEqual(turn['status'], 'queued')
        self.client('cancel', turn)
        self.assertEqual(self.client('events')['events'][-1]['payload'], {'type': 'end', 'status': 'cancelled'})
        self.assertTrue(self.relay.acquire())
        self.assertIsNone(self.relay.claim())

    def test_day_panel_uses_owner_timezone_and_emits_only_changes(self):
        async def check():
            self.map.execute("update assistant.owner set timezone='Pacific/Kiritimati'")
            self.map.execute("insert into memory.plans(day,item,origin,created_by)"
                             " values((now() at time zone 'Pacific/Kiritimati')::date,'Go for a walk','user','test')")
            day = self.client('bootstrap')['day']
            self.assertEqual([(p['item'],p['status'],p['section']) for p in day['plans']], [('Go for a walk','planned','current')])
            relay_map = Map(self.map.url)
            relay = Relay(relay_map)
            relay.acquire()
            host = Host(relay, self.map)
            try:
                await host.refresh_day()
                await host.refresh_day()
                events = self.client('events')['events']
                self.assertEqual(len(events), 2)
                self.assertEqual(events[0]['payload'], {'type': 'map', **day})
                self.assertIsNone(events[0]['turn_id'])
                self.map.execute("update memory.plans set status='done'")
                await host.refresh_day()
                self.assertEqual(self.client('events')['events'][-2]['payload']['plans'][0]['status'], 'done')
            finally:
                relay_map.close()
        self.run_async(check())

    def test_takeover_fences_old_worker_and_never_replays_running_turn(self):
        self.submit()
        self.assertTrue(self.relay.acquire())
        turn = self.relay.claim()
        other = Relay(self.map)
        self.assertFalse(other.acquire())
        self.map.execute("update assistant.host set lease_until=now()-interval '1 second'")
        self.assertTrue(other.acquire())
        self.assertIsNone(other.claim())
        with self.assertRaises(LeaseLost):
            self.relay.publish(turn['id'], [{'type': 'delta', 'text': 'stale'}])
        with self.assertRaises(LeaseLost):
            self.relay.heartbeat()
        self.assertEqual(self.client('events')['events'][-1]['payload']['status'], 'failed')

    def test_cancel_wins_completion_race_and_replay_pages(self):
        self.submit()
        self.relay.acquire()
        turn = self.relay.claim()
        self.relay.publish(turn['id'], [{'type': 'delta', 'text': str(i)} for i in range(205)])
        bootstrap = self.client('bootstrap')
        replay = self.client('events', {'after': bootstrap['replay_after']})
        self.assertEqual(replay['events'][0]['payload']['type'], 'start')
        self.assertLess(bootstrap['replay_after'], bootstrap['cursor'])
        self.client('cancel', {'turn_id': str(turn['id'])})
        self.relay.finish(turn['id'], 'completed')
        page = self.client('events')
        self.assertTrue(page['has_more'])
        rest = self.client('events', {'after': page['events'][-1]['cursor']})
        self.assertEqual(rest['events'][-1]['payload']['status'], 'cancelled')
        events = page['events'] + rest['events']
        self.assertEqual(len(events), 207)
        self.assertEqual(len({e['cursor'] for e in events}), 207)
        self.assertEqual(events[0]['conversation_id'], self.client('bootstrap')['conversation_id'])

    def test_public_cannot_call_privileged_gateway_rpc(self):
        self.assertFalse(self.map.value("select has_function_privilege('public',"
                                        " 'public.assistant_client(uuid,uuid,text,jsonb)','execute')"))
        # Mirror the hosted service role, rather than accidentally testing only as postgres.
        with self.map.conn.transaction():
            self.map.execute('set local role service_role')
            self.assertIn('history', self.client('bootstrap'))

    def test_preloaded_session_is_reused_by_first_message(self):
        async def check():
            relay_map = Map(self.map.url)
            relay = Relay(relay_map)
            relay.acquire()
            runtime = FakeRuntime([[say('Hello')]])
            host = Host(relay, self.map, lambda: runtime)
            try:
                await host.prepare_session()
                prepared = host.session
                self.assertIsNotNone(prepared.prepared.sections)
                self.assertEqual(runtime.sent, [])
                # Memory extraction must survive another live conversational turn.
                host.memory_work=asyncio.create_task(asyncio.Event().wait())
                self.submit()
                await host.process(relay.claim())
                self.assertFalse(host.memory_work.done())
                host.memory_work.cancel()
                with self.assertRaises(asyncio.CancelledError): await host.memory_work
                self.assertIs(host.session, prepared)
                self.assertNotIn('session_open_seconds', host.stream.timings)
            finally:
                await host.close_session()
                relay_map.close()
        self.run_async(check())

    @patch('engine.morning.prepare', new_callable=AsyncMock, return_value='Fresh morning sources: test fixture')
    def test_morning_starts_fresh_and_keeps_followup_session(self, prepare):
        async def check():
            relay_map = Map(self.map.url)
            relay = Relay(relay_map)
            relay.acquire()
            runtimes = [FakeRuntime([]), FakeRuntime([[say('Good morning')], [say('Let’s plan')]])]
            host = Host(relay, self.map, lambda: runtimes.pop(0))
            try:
                await host.prepare_session()
                previous = host.session
                result = self.client('submit', {'client_message_id': str(uuid.uuid4()), 'text': 'Let’s plan my day.', 'mode': 'morning'})
                await host.process(relay.claim())
                morning = host.session
                self.assertIsNot(morning, previous)
                self.assertIn('morning session', morning.runtime.opened['system_prompt'])
                self.assertIsNone(morning.runtime.opened['resume'])
                self.assertEqual(len(morning.runtime.sent), 1)
                with self.assertRaises(psycopg.Error):
                    self.client('submit', {'client_message_id': str(self.map.value('select client_message_id from assistant.turns where id=%s', (result['turn_id'],))), 'text': 'Let’s plan my day.', 'mode': 'talk'})
                self.submit()
                await host.process(relay.claim())
                self.assertIs(host.session, morning)
            finally:
                await host.close_session()
                relay_map.close()
        self.run_async(check())

    def test_host_streams_and_reuses_runtime(self):
        async def check():
            relay_map = Map(self.map.url)
            relay = Relay(relay_map)
            relay.acquire()
            runtime = FakeRuntime([[Event('text', text='Hello '), say('Hello there.')], [say('Still here.')]])
            host = Host(relay, self.map, lambda: runtime)
            try:
                for _ in range(2):
                    self.submit()
                    await host.process(relay.claim())
                self.assertEqual(len(runtime.sent), 2)
                self.assertEqual(self.map.value('select count(*) from memory.conversations'), 1)
                self.assertEqual(self.map.value("select count(*) from assistant.turns where status='completed'"), 2)
                events = self.client('events')['events']
                self.assertIn({'type': 'replace', 'text': 'Still here.'}, [e['payload'] for e in events])
                self.assertEqual(self.client('bootstrap')['history'][-1]['content'], 'Still here.')
                self.assertEqual(self.map.value('select count(*) from memory.memory_jobs'), 2)
            finally:
                await host.close_session()
                relay_map.close()
        self.run_async(check())

    def test_short_speech_does_not_wait_for_day_refresh(self):
        async def check():
            from types import SimpleNamespace
            relay_map = Map(self.map.url)
            relay = Relay(relay_map)
            relay.acquire()
            runtime = FakeRuntime([[say('Hello')]])
            host = Host(relay, self.map, lambda: runtime)
            flushed = asyncio.Event()
            async def begin(turn): pass
            async def refresh():
                await asyncio.wait_for(flushed.wait(), .5)
            host.speech = SimpleNamespace(begin=begin, feed=lambda text: None,
                                          finish=lambda status: flushed.set())
            host.refresh_day = refresh
            try:
                self.submit()
                await host.process(relay.claim())
                self.assertTrue(flushed.is_set())
            finally:
                await host.close_session()
                relay_map.close()
        self.run_async(check())

    def test_failed_login_is_terminal_and_does_not_expose_diagnostics(self):
        async def check():
            class Failed(FakeRuntime):
                async def open(self, *args, **kwargs):
                    raise RuntimeError('private credential value')
            relay_map = Map(self.map.url)
            relay = Relay(relay_map)
            relay.acquire()
            self.submit()
            host = Host(relay, self.map, lambda: Failed([]))
            try:
                await host.process(relay.claim())
                events = self.client('events')['events']
                self.assertEqual(events[-1]['payload']['status'], 'failed')
                self.assertNotIn('private credential value', str(events))
                self.assertIsNone(host.session)
            finally:
                await host.close_session()
                relay_map.close()
        self.run_async(check())

    def test_storage_failure_is_reported_without_blaming_subscription(self):
        from engine.runtime.storage import StorageFullError
        async def check():
            class Full(FakeRuntime):
                async def open(self, *args, **kwargs):
                    raise StorageFullError()
            relay_map = Map(self.map.url)
            relay = Relay(relay_map)
            relay.acquire()
            self.submit()
            host = Host(relay, self.map, lambda: Full([]))
            try:
                await host.process(relay.claim())
                events = self.client('events')['events']
                errors = [e['payload'] for e in events if e['payload']['type']=='error']
                self.assertEqual(errors[0]['code'],'storage_full')
                self.assertIn('storage',errors[0]['message'])
                self.assertNotIn('login',errors[0]['message'])
                self.assertEqual(events[-1]['payload']['status'],'failed')
                self.assertIsNone(host.session)
            finally:
                await host.close_session()
                relay_map.close()
        self.run_async(check())

    def test_host_cancels_and_closes_runtime(self):
        async def check():
            class Slow(FakeRuntime):
                async def send(self, text):
                    yield Event('text', text='A partial reply')
                    await asyncio.sleep(60)
            relay_map = Map(self.map.url)
            relay = Relay(relay_map)
            relay.acquire()
            self.submit()
            turn = relay.claim()
            runtime = Slow([])
            host = Host(relay, self.map, lambda: runtime)
            task = asyncio.create_task(host.process(turn))
            try:
                await asyncio.sleep(.2)
                self.client('cancel', {'turn_id': str(turn['id'])})
                await asyncio.wait_for(task, 3)
                self.assertTrue(runtime.closed)
                self.assertEqual(self.client('events')['events'][-1]['payload']['status'], 'cancelled')
            finally:
                task.cancel()
                await host.close_session()
                relay_map.close()
        self.run_async(check())

    def test_clear_preserves_memory_and_restarts_runtime(self):
        async def check():
            self.map.execute("insert into memory.plans(day,item,origin,created_by) values(current_date,'Keep this plan','user','test')")
            relay_map = Map(self.map.url)
            relay = Relay(relay_map); relay.acquire()
            first, second = FakeRuntime([[say('Old reply.')]]), FakeRuntime([[say('Fresh reply.')]])
            runtimes = iter([first, second])
            host = Host(relay, self.map, lambda: next(runtimes))
            try:
                self.submit('Old conversation detail')
                await host.process(relay.claim())
                segment = host.session.segment_id
                original_messages = self.map.value('select count(*) from memory.messages')
                request_id = str(uuid.uuid4())
                cleared = self.client('clear', {'request_id':request_id})
                self.assertEqual(cleared, self.client('clear', {'request_id':request_id}))
                self.assertEqual(cleared, self.client('clear'))
                self.assertEqual(self.client('bootstrap')['history'], [])
                self.assertEqual(self.map.value('select count(*) from memory.messages'), original_messages + 1)
                self.assertEqual(self.map.value('select count(*) from memory.plans'), 1)
                self.assertEqual(self.map.value('select count(*) from memory.memory_jobs'), 1)
                self.assertEqual(self.client('events')['events'][-1]['payload']['type'], 'history')
                self.submit('Hello again')
                await host.process(relay.claim())
                self.assertTrue(first.closed)
                self.assertNotEqual(segment, host.session.segment_id)
                self.assertIsNone(second.opened['resume'])
                self.assertNotIn('Old conversation detail', second.sent[0])
                self.assertIn('Keep this plan', second.sent[0])
                # A late retry must not clear a conversation that has since continued.
                self.assertEqual(cleared, self.client('clear', {'request_id':request_id}))
                self.assertEqual(self.client('bootstrap')['history'][-1]['content'], 'Fresh reply.')
            finally:
                await host.close_session(); relay_map.close()
        self.run_async(check())

    def test_clear_rejects_other_accounts_revoked_devices_and_active_turns(self):
        with self.assertRaisesRegex(psycopg.Error, 'account_denied'):
            self.client('clear', owner=uuid.uuid4())
        with self.assertRaisesRegex(psycopg.Error, 'device_denied'):
            self.client('clear', device=uuid.uuid4())
        self.submit()
        with self.assertRaisesRegex(psycopg.Error, 'conversation_busy'):
            self.client('clear')
        self.relay.acquire(); self.relay.claim()
        with self.assertRaisesRegex(psycopg.Error, 'conversation_busy'):
            self.client('clear')
        self.assertEqual(self.map.value("select count(*) from memory.messages where payload->>'event'='chat_cleared'"), 0)

    def test_imports_require_the_owner_and_registered_device(self):
        args = {'id': str(uuid.uuid4()), 'title':'Notes','kind':'current','runtime':'codex','parts':1,'part':0,'text':'My bicycle is blue.'}
        with self.assertRaisesRegex(psycopg.Error, 'account_denied'):
            self.client('import_part', args, owner=uuid.uuid4())
        with self.assertRaisesRegex(psycopg.Error, 'device_denied'):
            self.client('import_part', args, device=uuid.uuid4())
        self.assertTrue(self.client('import_part', args)['saved'])
        self.assertEqual(self.client('imports')['imports'][0]['title'], 'Notes')

    def test_notification_reference_is_persisted_and_idempotent(self):
        notice=self.map.value("insert into assistant.attention(source,source_id,title,detail) values('test',%s,'A useful update','Context to discuss') returning id",(str(uuid.uuid4()),))
        args={'text':'Tell me about this','client_message_id':str(uuid.uuid4()),'notification':{'kind':'notice','id':str(notice)}}
        result=self.client('submit',args)
        self.assertEqual(self.map.value('select notification from assistant.turns where id=%s',(result['turn_id'],)),args['notification'])
        self.assertEqual(self.client('submit',args)['turn_id'],result['turn_id'])
        with self.assertRaises(psycopg.Error): self.client('submit',{**args,'notification':None})
        from engine.notifications import discussion_context
        self.assertIn('Context to discuss',discussion_context(self.map,args['notification']))

    def test_review_action_is_idempotent_and_not_a_fabricated_user_message(self):
        args={'kind':'review','client_message_id':str(uuid.uuid4())}
        first=self.client('start_routine',args)
        self.assertEqual(first,self.client('start_routine',args))
        with self.assertRaisesRegex(psycopg.Error,'idempotency_conflict'):
            self.client('start_routine',{**args,'kind':'morning'})
        self.relay.acquire()
        turn=self.relay.claim()
        rt=FakeRuntime([[say('How did your outstanding task go?')]])
        async def run_review():
            host=Host(self.relay,self.map,runtime_factory=lambda:rt)
            await host.answer(turn)
            self.assertIn('The user opened a review',rt.opened['system_prompt'])
            self.assertIn('routine_progress',rt.tools)
            await host.close_session()
        self.run_async(run_review())
        self.assertEqual(self.map.value("select count(*) from memory.messages where role='user'"),0)
        self.assertEqual(self.map.value("select count(*) from memory.messages where role='system'"),1)
        self.assertIn('System event (not a user message)',rt.sent[0])
