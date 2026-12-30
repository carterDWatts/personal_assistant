"""Conversation lifecycle shared by terminal and desktop clients."""

import time
from engine import config, context
from engine.config import prompt
from engine.conversation import Conversation
from engine.tools import Tools, ToolError, READ_TOOLS
from engine.runtime import Metrics
from engine import memory_worker, plan_calendar
from engine.receipts import PLANS, Receipts
from engine.voice.intent import VoiceInput, VOICE_PROMPT


class Session:
    def __init__(self, map_, runtime, io, device, *, auto_memory=True, before_tool=None, spotify_control=None, device_command=None):
        self.map, self.runtime, self.io = map_, runtime, io
        self.runtime.web_search = True
        self.conv = Conversation(map_, device, runtime.name)
        self.tools = Tools(map_, device)
        self.tools.runtime_name = runtime.name
        self.tools.model = getattr(runtime, "model", None)
        self.segment_id = None
        self.seed = None
        self.ended_by = "user"
        self.seen_message = 0
        self.locked = False
        self.auto_memory = auto_memory
        self.before_tool = before_tool
        self.spotify_control = spotify_control
        self.device_command = device_command
        self.browser_turn = None
        self.voice_input = None
        self.sent_snapshot = None
        self.context_revision = 0
        self.prepared = context.PreparedContext(map_)
        self.driving_morning = False
        self.last_morning_activity = time.monotonic()
        self.pause_anchor = None
        self.read_only = False
        self.morning = False
        self.routine_id = None

    async def dispatch_device(self, args):
        if args.get("action") == "browser":
            from engine.integrations.browser import bind_request
            args = bind_request(args, self.browser_turn, self.map)
        return await self.device_command(args)

    async def open(self, mode="talk", *, begin_morning=True):
        self.segment_id, resume, self.seed = self.conv.resolve(mode)
        from engine.routine import active
        self.routine_id = self.segment_id if mode in ('morning','review') else active(self.map)
        self.morning = self.routine_id is not None
        self.locked = bool(self.map.value("select pg_try_advisory_lock(hashtextextended(%s, 0))", ("conversation:" + str(self.segment_id),)))
        if not self.locked:
            self.segment_id = None
            raise RuntimeError("This conversation is already open on this Mac. Disconnect the other window first.")
        self.seen_message = self.map.value("select coalesce(max(id),0) from memory.messages")
        system = prompt("persona")
        if self.morning:
            kind=self.map.value('select agent from memory.conversations where id=%s',(self.routine_id,))
            self.driving_morning = kind == "morning" and (mode == "morning" or self.map.value(
                "select exists(select 1 from memory.messages where conversation_id=%s"
                " and role in ('user','assistant') and created_at > now()-interval '30 minutes')", (self.routine_id,)))
            system += "\n\n" + prompt('review' if kind=='review' else 'morning')
        specs = self.tools.read_specs(self.spotify_control, self.dispatch_device if self.device_command else None)
        if self.morning:
            from engine.routine import spec
            specs.append(spec(self.tools,self.routine_id))

        from dataclasses import replace
        def guarded(spec):
            if spec.name in PLANS:
                spec = plan_calendar.with_calendar(spec, self.tools, self.before_tool)

            async def call(args):
                if self.before_tool:
                    await self.before_tool()
                if self.voice_input:
                    self.voice_input.accept()
                if self.read_only and spec.name not in READ_TOOLS:
                    raise ToolError("This is a quiet continuation. Use the available evidence and leave actions for the user.")
                return await spec.fn(args)
            return replace(spec, fn=call)
        specs = [guarded(spec) for spec in specs]
        self.system_prompt,self.runtime_specs=system,specs
        self.reference_tools = {spec.name for spec in specs if spec.reference_only}
        await self.runtime.open(system, specs, resume=resume)
        if resume and not getattr(self.runtime, "resumed", True):
            self.seed = self.conv.seed_text(self.conv.tail(30))
        if self.runtime.session_id:
            self.conv.set_runtime_session(self.segment_id, self.runtime.session_id)
        self.prepared.read()
        if self.auto_memory:
            memory_worker.kick(self.runtime.name)
        if mode == "morning" and begin_morning:
            await self.send("Begin the morning session.", role="system")

    async def send(self, text, role="user", *, extra_context="", images=None, notification=None, speech=False):
        # Refresh on every turn, including resumed sessions. Model context is a cache.
        self.pause_anchor = None
        started = time.monotonic()
        if callable(getattr(self.runtime,'restart',None)) and (getattr(self.runtime,'needs_reseed',False) or getattr(self.runtime,'context_tokens',0)>90000):
            await self.runtime.restart(self.system_prompt,self.runtime_specs)
            self.seed=self.conv.seed_text(self.conv.tail(config.SEED_MESSAGES))
            self.sent_snapshot=None
            self.conv.set_runtime_session(self.segment_id,self.runtime.session_id)
        sections = self.prepared.read()
        revision = getattr(self.runtime, 'context_revision', 0)
        if revision != self.context_revision:
            self.sent_snapshot = None
        opening = context.update(self.sent_snapshot, sections)
        from engine.retrieval import block
        opening += "\n\n" + block(self.map, text)
        screen_voice = speech and role == "user" and not images and not notification
        outstanding = plan_calendar.pending(self.map)
        if outstanding:
            from engine.db import dumps
            opening += ("\nUnverified calendar changes. Check against current plans and Google before advancing. "
                        "Never replay a stale request.\n" + dumps(outstanding))
        if self.morning:
            from engine.routine import asks_for_time, handoff, progress, steer
            from engine.db import dumps
            if role == 'user':
                if self.before_tool:
                    await self.before_tool()
                if await steer(self.tools, self.routine_id, text):
                    screen_voice = False
            if self.driving_morning and started - self.last_morning_activity > 1800:
                self.driving_morning = False
            self.last_morning_activity = started
            state = progress(self.map, self.routine_id)
            opening += '\n\nRoutine progress (authoritative; resume here, not at the greeting):\n' + dumps(state)
            if self.driving_morning:
                opening += "\n" + handoff(state)
        recent = self.map.rows(
            "select id, role, content, created_at from memory.messages where id > %s and conversation_id <> %s"
            " and role in ('user','assistant') and content is not null order by id limit 100",
            (self.seen_message, self.segment_id))
        if recent:
            opening += "\n\nNew messages from other sessions:\n" + "\n".join(f"{m['role']}: {m['content']}" for m in recent)
            self.seen_message = recent[-1]["id"]
        if self.seed:
            opening += "\n\n" + self.seed
            self.seed = None
        image_ids=[str(id) for id in (images or [])]
        image_content=[]
        if image_ids:
            import asyncio
            from engine.images import Images
            image_content=await asyncio.to_thread(Images(self.map).contents,image_ids)
            opening += '\nAttached image IDs: '+', '.join(image_ids)
        def save_input():
            mid = self.conv.record(self.segment_id, role, text, {"images":image_ids} if image_ids else None)
            self.tools.message_id = mid
            if role == "user":
                self.browser_turn = (mid, text, notification)
                if saved := getattr(self.io, "message_saved", None):
                    saved(text, mid)

        self.tools.message_id = None
        label = "The user says:" if role == "user" else "System event (not a user message):"
        if screen_voice:
            self.voice_input = VoiceInput(save_input)
            label = VOICE_PROMPT
        else:
            save_input()
        if image_ids and (saved := getattr(self.io, "input_saved", None)):
            saved(image_ids)
        if timing := getattr(self.io, "timing", None):
            timing("context_seconds", time.monotonic() - started)
        receipts = Receipts(self.tools, text, self.driving_morning, bool(outstanding)) if role == "user" else None
        try:
            answer_id = await turn(self.runtime, self.conv, self.tools, self.io, self.segment_id,
                       f"{opening}\n\n{extra_context}\n\n{label}\n{text}", images=image_content,
                       user_request=role == "user", speech=speech, reference_tools=self.reference_tools,
                       voice_input=self.voice_input, receipts=receipts)
            if (self.driving_morning and answer_id and not self.read_only and not asks_for_time(text)
                    and not (receipts and receipts.blocked) and not plan_calendar.pending(self.map)):
                state = progress(self.map, self.routine_id)
                if state['state'] != 'complete':
                    self.pause_anchor = answer_id
                    if notify := getattr(self.io, "morning_pause", None):
                        notify(answer_id)
            self.sent_snapshot = sections if getattr(self.runtime, 'context_revision', 0) == revision else None
            self.context_revision = getattr(self.runtime, 'context_revision', 0)
            return answer_id
        except BaseException:
            self.sent_snapshot = None
            self.ended_by = "error"
            raise
        finally:
            self.voice_input = None
            self.browser_turn = None
            if self.auto_memory:
                memory_worker.kick(self.runtime.name)

    async def continue_morning(self, anchor):
        # A quiet device can only continue the exact reply it just received, once.
        if not anchor or self.pause_anchor != anchor:
            return
        self.pause_anchor = None
        latest = self.map.value(
            "select id from memory.messages where (role in ('assistant','user') and not coalesce((payload->>'proactive')::boolean,false)"
            " or payload->>'event'='chat_cleared') order by id desc limit 1")
        from engine.routine import active, progress
        if plan_calendar.pending(self.map):
            return
        if latest != anchor or active(self.map) != self.routine_id or progress(self.map, self.routine_id)['state'] == 'complete':
            return
        self.read_only = True
        try:
            answer = await self.send("The user left a pause. Leave any unanswered decision open. Move directly to the remaining "
                            "useful morning topics. Finish with one grounded recommendation for today, then leave room "
                            "for the user to rejoin. Do not repeat the question or claim to have taken an action.",
                            role="system", extra_context="This continuation is read-only. Use the supplied agenda and current evidence.")
            if not answer:
                return
            self.driving_morning = False
            self.map.execute("update memory.routine_progress set ended_at=coalesce(ended_at,clock_timestamp()) where conversation_id=%s",
                             (self.routine_id,))
        finally:
            self.read_only = False

    async def close(self):
        metrics = getattr(self.runtime, "metrics", Metrics())
        try:
            metrics = await self.runtime.close()
        finally:
            try:
                if self.segment_id:
                    if self.runtime.session_id:
                        self.conv.set_runtime_session(self.segment_id, self.runtime.session_id)
                    self.conv.close_segment(self.segment_id, self.ended_by, metrics.as_dict())
            finally:
                if self.locked:
                    self.map.execute("select pg_advisory_unlock(hashtextextended(%s, 0))", ("conversation:" + str(self.segment_id),))
                    self.locked = False
                self.io.close()


async def run(mode, map_, runtime, io, device):
    session = Session(map_, runtime, io, device)
    try:
        await session.open(mode)
        while (text := io.read()) is not None:
            if text.strip():
                await session.send(text)
    except BaseException:
        session.ended_by = "error"
        raise
    finally:
        await session.close()


async def turn(runtime, conv, tools, io, segment_id, text, images=None, *, user_request=False,
               speech=False, reference_tools=(), voice_input=None, receipts=None):
    tools.reference_read = False
    completed, pending = [], ""
    shown_images, email_drafts = [], []
    answer_id = None
    failed = True
    io.start_turn()
    started = time.monotonic()
    first_text = True
    try:
        options = {"images": images} if images else {}
        if user_request and runtime.name == "codex":
            options["effort"] = config.VOICE_EFFORT if speech else config.WRITTEN_EFFORT
        events = (receipts.screen(runtime, text, options, voice_input) if receipts
                  else runtime.send(text, **options))
        async for ev in events:
            if first_text and ev.kind in ("text", "assistant_text") and ev.text:
                first_text = False
                if timing := getattr(io, "timing", None):
                    timing("model_first_text_seconds", time.monotonic() - started)
            if ev.kind == "text":
                pending += ev.text
                io.delta(ev.text)
            elif ev.kind == "assistant_text":
                completed.append(ev.text)
                if not pending:
                    io.delta(ev.text)
                pending = ""
            elif ev.kind == "tool_use":
                io.note(ev.name)
                # A rejected copy to record_save must not save the same data in the audit log.
                private = ev.name in reference_tools or (tools.reference_read and ev.name == "record_save")
                details = {} if private else {"input": ev.payload}
                conv.record(segment_id, "tool", None, {"call": ev.name, **details})
            elif ev.kind == "tool_result":
                if ev.name in reference_tools:
                    error = bool((ev.payload or {}).get("is_error"))
                    tools.reference_read |= not error
                    conv.record(segment_id, "tool", None, {"result_for": ev.name, "is_error": error})
                    if error and (notify := getattr(io, "tool_result", None)):
                        notify(ev.payload or {})
                    continue
                import json
                try:
                    receipt=json.loads((ev.payload or {}).get('content',''))
                    if isinstance(receipt,dict) and receipt.get('image',{}).get('id'):
                        shown_images.append(receipt['image']['id'])
                    if isinstance(receipt,dict) and receipt.get('needs_review') and receipt.get('draft',{}).get('id'):
                        email_drafts.append(receipt['draft']['id'])
                except (ValueError,TypeError): pass
                conv.record(segment_id, "tool", None, {"result_for": ev.name, **(ev.payload or {})})
                if notify := getattr(io, "tool_result", None):
                    notify(ev.payload or {})
        failed = False
    finally:
        if voice_input:
            if voice_input.ignored:
                if ignored := getattr(io, "voice_ignored", None):
                    ignored()
            else:
                # A cancellation or provider failure is not a decision to ignore.
                voice_input.accept()
        if pending:
            completed.append(pending)
        if completed or shown_images or email_drafts:
            final_text = "\n\n".join(completed) or ("I’ve prepared the email for your review." if email_drafts else "Image")
            payload = {"interrupted": failed, "images":list(dict.fromkeys(shown_images)), "email_drafts":list(dict.fromkeys(email_drafts))}
            if tools.reference_read:
                payload["reference_only"] = True
            answer_id = conv.record(segment_id, "assistant", final_text, payload)
            if replace := getattr(io, "replace_text", None):
                replace(final_text)
        if runtime.session_id:
            conv.set_runtime_session(segment_id, runtime.session_id)
        io.end_turn()
    return answer_id
