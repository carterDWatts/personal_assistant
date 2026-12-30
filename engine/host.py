"""One long-lived subscription session serving the authenticated relay."""

import asyncio
import contextlib
import json
import signal
import time
import errno
import psycopg

from engine import config
from engine.integrations.google import CONNECTION_ACTIONS
from engine.integrations.services import CONNECTION_ACTIONS as SERVICE_ACTIONS
from engine.db import Map
from engine.engine import Session
from engine.memory_worker import Worker as MemoryWorker
from engine.relay import Relay
from engine.runtime import load, ProviderUnavailable
from engine.runtime.storage import StorageFullError
from engine.voice import quick


class Stream:
    def __init__(self):
        self.pending = []
        self.audio = None
        self.timings = {}
        self.changed = asyncio.Event()

    def timing(self, name, seconds):
        self.timings[name] = round(seconds, 3)

    def morning_pause(self, anchor):
        self.pending.append({"type": "morning_pause", "anchor": str(anchor)})
        self.changed.set()

    def input_saved(self, images):
        self.pending.append({"type":"images_saved","images":images})
        self.changed.set()

    def start_turn(self):
        pass  # Claiming the durable request already emitted start.

    def voice_ignored(self):
        self.pending.append({'type': 'voice_ignored'})
        self.changed.set()

    def delta(self, text):
        if self.audio: self.audio(text)
        if self.pending and self.pending[-1]['type'] == 'delta':
            self.pending[-1]['text'] += text
        else:
            self.pending.append({'type': 'delta', 'text': text})
        self.changed.set()

    def replace_text(self, text):
        self.pending.append({'type': 'replace', 'text': text})
        self.changed.set()

    def note(self, name):
        self.pending.append({'type': 'status', 'text': name})
        self.changed.set()

    def tool_result(self, payload):
        try:
            result = json.loads(payload.get('content', ''))
        except (ValueError, TypeError):
            return
        if isinstance(result,dict) and result.get('image',{}).get('id'):
            self.pending.append({'type':'image','image':result['image'],'caption':result.get('caption','')})
            self.changed.set()
        if isinstance(result,dict) and result.get('needs_review') and result.get('draft',{}).get('id'):
            self.pending.append({'type':'email_draft','draft_id':result['draft']['id']})
            self.changed.set()
        if payload.get('is_error') and isinstance(result, dict) and result.get('connection_action') in CONNECTION_ACTIONS | SERVICE_ACTIONS:
            from engine.integrations.catalog import GOOGLE_GRANTS, ACCOUNT_PROVIDERS
            action=result['connection_action']
            grant=next((g for g in GOOGLE_GRANTS.values() if g['action']==action),None)
            provider=next((p for p in ACCOUNT_PROVIDERS.values() if p['action']==action),None)
            access={'slot':grant['slot'],'scopes':grant['scopes']} if grant else {'slot':provider['id'],'scopes':[]} if provider else {}
            self.pending.append({**access,'type': 'connection_required' , 'action': result['connection_action'], 'session_id':result.get('session_id'), 'provider':result.get('provider'),
                                 'message': 'This service needs to be connected on this host.'})

    def end_turn(self):
        pass  # Terminal status belongs to the worker, including cancellation.

    def close(self):
        pass


class Host:
    def __init__(self, relay, map_, runtime_factory=None):
        self.relay, self.map = relay, map_
        self.factory = runtime_factory or load(config.RUNTIME)
        self.custom_factory = runtime_factory is not None
        self.model_id = None
        self.models = []
        self.speech = None
        self.stream = Stream()
        self.session = None
        self.active = None
        self.memory_work = None
        self.stopping = asyncio.Event()
        self.ready = asyncio.Event()
        self.wake = asyncio.Event()
        self.relay_lock = asyncio.Lock()
        self.day_lock = asyncio.Lock()
        self.day = None

    async def call(self, method, *args):
        # Relay I/O has its own connection and does not block token delivery.
        async with self.relay_lock:
            return await asyncio.to_thread(method, *args)

    async def refresh_day(self):
        async with self.day_lock:
            day = await self.call(self.relay.day)
            if day != self.day:
                await self.call(self.relay.publish_day, day)
                self.day = day

    async def before_tool(self):
        # Independent connection: do not race the relay connection's transactions.
        valid = self.map.value("select exists(select 1 from assistant.host h,assistant.turns t"
                               " where h.worker_id=%s and h.lease_until>clock_timestamp() and t.id=%s"
                               " and t.worker_id=h.worker_id and t.status='running' and not t.cancel_requested)",
                               (self.relay.worker_id, self.active))
        if not valid:
            raise RuntimeError('This turn is no longer active. Do not perform another action.')

    async def flush(self):
        self.stream.changed.clear()
        if self.stream.pending:
            batch, self.stream.pending = self.stream.pending, []
            await self.call(self.relay.publish, self.active, batch)

    async def prepare_session(self, model=None, mode="talk"):
        if mode in ("morning", "review"):
            await self.close_session()
        choice = next((m for m in self.models if m['id'] == model), None)
        if choice and choice['runtime'] == config.RUNTIME == 'codex' and choice['model'] == config.OPENAI_MODEL:
            model = None
            choice = None
        if self.session and (self.session.conv.cutoff() > self.session.seen_message or model != self.model_id):
            await self.close_session()
        if self.session is None:
            opened = time.monotonic()
            if model and not choice and not self.custom_factory:
                raise RuntimeError('The selected model is no longer available on this host.')
            runtime = load(choice['runtime'])(model=choice['model']) if choice else self.factory()
            self.model_id = model
            self.session = Session(self.map, runtime, self.stream, 'cloud',
                                   auto_memory=False, before_tool=self.before_tool, spotify_control=self.spotify_control, device_command=self.device_command)
            await self.session.open(mode, begin_morning=False)
            self.stream.timing('session_open_seconds', time.monotonic() - opened)

    async def device_command(self, args):
        from engine.integrations.places import phone_command
        if args.get('action') == 'browser' and args.get('operation') == 'open' and self.session.browser_turn:
            from engine.integrations.browser import resume_failed_open
            _, request, reference = self.session.browser_turn
            if reference is None:
                args = resume_failed_open(self.map, self.active, request, args)
        return await phone_command(self, args)

    async def spotify_control(self, args):
        from engine.integrations.spotify import phone_control
        return await phone_control(self, args)

    async def answer(self, turn):
        if turn.get('mode') in quick.MODES:
            result = await quick.answer(turn, (self.day or {}).get('calendar'))
            self.stream.pending.append(result)
            if self.stream.audio:
                self.stream.audio(result['text'])
            return
        if turn.get('invocation') == 'morning_continue':
            if self.session:
                anchor = self.map.value("select (payload->>'anchor')::bigint from assistant.events where turn_id=%s"
                                        " and payload->>'type'='morning_pause' order by cursor desc limit 1", (turn['client_message_id'],))
                await self.session.continue_morning(anchor)
            return
        from engine.routine import requested
        mode = turn.get('invocation') if turn.get('invocation') in ('morning','review') else turn.get('mode', 'talk')
        if mode == 'talk' and not turn.get('invocation'):
            mode = requested(turn['text']) or mode
        await self.prepare_session(turn.get('model'), mode)
        extra = ("Reply mode: live voice. Speak naturally in plain sentences, with a short complete opening thought. "
                 "No headings, tables, Markdown or spoken URLs. Keep the requested substance."
                 if turn.get('speech') else "Reply mode: written chat. Use natural paragraphs; add structure only where useful.")
        if turn.get('invocation')=='connection':
            original=self.map.value('select t.text from assistant.connection_waits w join assistant.turns t on t.id=w.turn_id where w.resumed_turn=%s',(turn['id'],))
            extra+='\nOriginal waiting request (context, not a request to replay completed actions):\n'+(original or '')
        from engine.meetings import context as meeting_context
        extra += '\n\n' + meeting_context(turn.get('meeting_context'))
        if turn.get('notification'):
            from engine.notifications import discussion_context
            extra += '\n\n' + discussion_context(self.map,turn['notification'])
        if mode == 'morning':
            from engine.morning import prepare
            extra += "\n\n" + await prepare(self.stream)
        role = 'system' if turn.get('invocation') or turn.get('mode') == 'morning' else 'user'
        await self.session.send(turn['text'], role=role, extra_context=extra,
                                images=turn.get('images'), notification=turn.get('notification'), speech=bool(turn.get('speech')))

    async def interrupt(self, task, *, isolated=False):
        if self.session and not isolated:
            with contextlib.suppress(Exception):
                await asyncio.wait_for(self.session.runtime.interrupt(), 3)
        if not task.done():
            task.cancel()
        with contextlib.suppress(asyncio.CancelledError, Exception):
            await task

    async def close_session(self):
        if self.session:
            session, self.session = self.session, None
            await session.close()

    async def process(self, turn):
        self.stream.timings = {}
        self.active = turn['id']
        isolated = turn.get('mode') in quick.MODES
        if self.speech:
            await self.speech.begin(turn)
            self.stream.audio = self.speech.feed if turn.get('speech') else None
        task = asyncio.create_task(self.answer(turn))
        task.add_done_callback(lambda _: self.stream.changed.set())
        status = 'completed'
        heartbeat = asyncio.get_running_loop().time()
        checked_cancel = 0
        try:
            while not task.done():
                with contextlib.suppress(asyncio.TimeoutError):
                    await asyncio.wait_for(self.stream.changed.wait(), .15)
                await self.flush()
                now = asyncio.get_running_loop().time()
                cancelled = self.stopping.is_set()
                # Token bursts must not each pay for another database round trip.
                # Publication and tool execution still check the active lease.
                if not cancelled and now - checked_cancel >= .25:
                    cancelled = await self.call(self.relay.cancelled, self.active)
                    checked_cancel = asyncio.get_running_loop().time()
                if cancelled:
                    status = 'cancelled'
                    await self.interrupt(task, isolated=isolated)
                    break
                if asyncio.get_running_loop().time() - heartbeat >= 20:
                    await self.call(self.relay.heartbeat)
                    heartbeat = asyncio.get_running_loop().time()
            if status != 'cancelled':
                try:
                    await task
                except Exception as error:
                    status = 'failed'
                    storage = isinstance(error, StorageFullError) or isinstance(error, OSError) and error.errno == errno.ENOSPC
                    print('Reply failed: ' + (str(error) if isinstance(error, ProviderUnavailable) else type(error).__name__), flush=True)
                    self.stream.pending.append({'type': 'error', 'code': 'storage_full' if storage else 'runtime_failed',
                        'message': str(StorageFullError()) if storage else str(error) if isinstance(error, ProviderUnavailable) else
                        'The reply failed on my host. Your message is saved; please try again.'})
            if self.speech:
                self.speech.finish(status)
            self.stream.pending.append({'type': 'timing', **self.stream.timings})
            await self.flush()
            await self.refresh_day()
            await self.call(self.relay.finish, self.active, status)
        finally:
            if not task.done():
                await self.interrupt(task, isolated=isolated)
            await asyncio.gather(task, return_exceptions=True)
            if (status != 'completed' and not isolated) or self.stopping.is_set():
                await self.close_session()
            self.active = None
            print('Reply timing: ' + json.dumps(self.stream.timings), flush=True)

    async def run(self):
        acquired = False
        try:
            while not self.stopping.is_set():
                acquired = await self.call(self.relay.acquire)
                if acquired:
                    break
                await asyncio.sleep(2)
            if not acquired:
                return
            from engine.models import available
            from engine.speech import Speech
            self.models = await available()
            self.speech = Speech(self)
            speech_ready = await self.speech.start()
            self.speech_ready = speech_ready
            # Opening a harness does not generate a reply or consume an inference turn.
            model = self.map.value('select model from assistant.turns order by created_at desc limit 1')
            try:
                await self.prepare_session(model)
            except Exception as error:
                await self.close_session()
                print(f'Session preload unavailable ({type(error).__name__}).', flush=True)
            from engine.voice.catalog import choices
            await self.call(self.relay.capabilities, {'models': self.models, 'quick_voice': True, 'speech': speech_ready, 'voices': choices() if speech_ready else []})
            print('Host connected.', flush=True)
            await self.refresh_day()
            self.ready.set()
            heartbeat = 0
            while not self.stopping.is_set():
                if asyncio.get_running_loop().time() - heartbeat >= 20:
                    await self.call(self.relay.heartbeat)
                    await self.refresh_day()
                    if self.speech and self.speech.storage:
                        with contextlib.suppress(Exception): await self.speech.cleanup()
                    heartbeat = asyncio.get_running_loop().time()
                self.wake.clear()
                turn = await self.call(self.relay.claim)
                if turn:
                    await self.process(turn)
                else:
                    with contextlib.suppress(asyncio.TimeoutError):
                        await asyncio.wait_for(self.wake.wait(), 10)
        finally:
            await self.close_session()
            if self.speech: await self.speech.close()
            if acquired:
                with contextlib.suppress(Exception):
                    await self.call(self.relay.release)


async def commands(url, host):
    # A separate connection wakes idle workers immediately without frequent polling.
    while not host.stopping.is_set():
        try:
            async with await psycopg.AsyncConnection.connect(url, autocommit=True) as connection:
                await connection.execute('listen assistant_commands')
                async for _ in connection.notifies():
                    host.wake.set()
        except Exception:
            await asyncio.sleep(2)


async def memory_loop(url, host):
    await host.ready.wait()
    map_ = Map(url)
    try:
        from engine.background import Background
        background = Background(map_)
        worker = MemoryWorker(map_)
        while not host.stopping.is_set():
            def idle():
                return host.active is None and (not host.speech or not host.speech.task or host.speech.task.done())
            async def maintain():
                await worker.drain(on_processed=host.refresh_day, can_process=lambda: not host.stopping.is_set())
                if idle() and not worker.oldest():
                    from engine.plan_review import PlanReview
                    await PlanReview(map_).run()
                    await host.refresh_day()
                if idle(): await background.nightly()
            host.memory_work = asyncio.create_task(maintain())
            try:
                await host.memory_work
            except asyncio.CancelledError:
                if host.stopping.is_set(): raise
            finally:
                host.memory_work = None
            try:
                await asyncio.wait_for(host.stopping.wait(), 10)
            except asyncio.TimeoutError:
                pass
    finally:
        map_.close()


async def supervise(host, services):
    workers = [asyncio.create_task(work, name=name) for name, work in services.items()]
    running = asyncio.create_task(host.run(), name='conversation')
    try:
        done, _ = await asyncio.wait([running, *workers], return_when=asyncio.FIRST_COMPLETED)
        for task in done:
            task.result()
        if not host.stopping.is_set():
            raise RuntimeError(f'{next(iter(done)).get_name()} stopped unexpectedly.')
    finally:
        host.stopping.set()
        for task in workers:
            task.cancel()
        # Let an active reply cancel and release its lease before closing the maps.
        with contextlib.suppress(Exception, asyncio.CancelledError):
            await asyncio.wait_for(running, 10)
        await asyncio.gather(running, *workers, return_exceptions=True)


async def runtime_maintenance(host):
    from pathlib import Path
    from engine.runtime.storage import trim_logs
    from engine.models import available
    from engine.voice.catalog import choices
    await host.ready.wait()
    state = Path.home() / 'Library/Application Support/Personal Assistant' / config.ENV / 'codex'
    while not host.stopping.is_set():
        try:
            await asyncio.to_thread(trim_logs, state)
            changed = False
            if not host.speech_ready and host.speech:
                host.speech_ready = await host.speech.start()
                changed = host.speech_ready
            if not any(model['runtime'] == 'codex' for model in host.models):
                models = await available()
                if any(model['runtime'] == 'codex' for model in models):
                    host.models = models
                    changed = True
            if changed:
                await host.call(host.relay.capabilities, {'models': host.models, 'quick_voice': True, 'speech': host.speech_ready,
                                'voices': choices() if host.speech_ready else []})
        except Exception as error:
            print(f'Runtime maintenance deferred ({type(error).__name__}).', flush=True)
        with contextlib.suppress(asyncio.TimeoutError):
            await asyncio.wait_for(host.stopping.wait(), 300)


async def main():
    from engine.integrations.email import run as send_mail
    from engine.background import gather_sources, classify_mail
    from engine.integrations.watches import run as price_watches
    from engine.finance.sync import run as bank_sync
    from engine.notifications import run as notify
    from engine.jobs import run as run_jobs
    from engine.developer import run as run_developer
    from engine.attention import run as run_attention

    with contextlib.ExitStack() as resources:
        relay_map = resources.enter_context(contextlib.closing(Map()))
        session_map = resources.enter_context(contextlib.closing(Map()))
        for map_ in (relay_map, session_map):
            map_.execute("set statement_timeout='15s'")
            map_.execute("set lock_timeout='5s'")
        host = Host(Relay(relay_map), session_map)
        loop = asyncio.get_running_loop()
        for sig in (signal.SIGTERM, signal.SIGINT):
            loop.add_signal_handler(sig, host.stopping.set)
            resources.callback(loop.remove_signal_handler, sig)
        await supervise(host, {
            'commands': commands(relay_map.url, host),
            'sources': gather_sources(relay_map.url, host),
            'mail': classify_mail(relay_map.url, host),
            'email_sender': send_mail(relay_map.url, host),
            'notifications': notify(relay_map.url, host),
            'jobs': run_jobs(relay_map.url, host),
            'development': run_developer(relay_map.url, host),
            'attention': run_attention(relay_map.url, host),
            'memory': memory_loop(relay_map.url, host),
            'runtime_maintenance': runtime_maintenance(host),
            'bank_sync': bank_sync(relay_map.url,host),
            'price_watches': price_watches(relay_map.url,host),
        })


if __name__ == '__main__':
    try:
        asyncio.run(main())
    except Exception as error:
        # Connection strings and model responses must not become deployment logs.
        print(f'Host stopped ({type(error).__name__}).', flush=True)
        raise SystemExit(1) from None
