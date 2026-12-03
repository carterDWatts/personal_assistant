"""Streaming recognition for the authenticated watch gateway. PCM stays in memory."""
import asyncio
import base64
import copy
import json
import time
from contextlib import asynccontextmanager
from uuid import UUID

import numpy as np
from starlette.applications import Starlette
from starlette.requests import Request
from starlette.responses import JSONResponse
from starlette.routing import Route
from engine.voice.recognize import Recognizer


class Stream:
    def __init__(self, model):
        # The ONNX graphs are immutable. Each microphone owns independent decoder streams.
        self.recognizer = copy.copy(model)
        self.recognizer.reset()
        self.partial = ""
        self.seq = 0
        self.last = {}
        self.seen = time.monotonic()

    def accept(self, seq, pcm):
        self.seen = time.monotonic()
        if seq == self.seq and seq > 0:
            return self.last
        if seq != self.seq + 1:
            raise ValueError("sequence")
        final = ""
        if pcm:
            samples = np.frombuffer(pcm, dtype='<i2').astype(np.float32) / 32768
            for event in self.recognizer.accept(16000, samples):
                if event["type"] == "final":
                    final = event["text"]
                    self.partial = ""
                else:
                    self.partial = event["text"]
        self.seq, self.last = seq, {"text": final or self.partial, "final": bool(final)}
        return self.last


@asynccontextmanager
async def lifespan(app):
    app.state.model = Recognizer()
    app.state.sessions = {}
    app.state.lock = asyncio.Lock()
    async def expire():
        while True:
            await asyncio.sleep(15)
            async with app.state.lock:
                now = time.monotonic()
                for key in list(app.state.sessions):
                    if now - app.state.sessions[key].seen > 45:
                        del app.state.sessions[key]
    cleanup = asyncio.create_task(expire())
    try:
        yield
    finally:
        cleanup.cancel()
        await asyncio.gather(cleanup, return_exceptions=True)


async def audio(request: Request):
    state = request.app.state
    try:
        payload = await request.json()
        device, session = (str(UUID(payload[k])) for k in ("device", "session"))
        key = (device, session)
        async with state.lock:
            sessions = state.sessions
            action = payload["action"]
            if action == "start":
                if key not in sessions:
                    for other in list(sessions):
                        if other[0] == device:
                            del sessions[other]
                    if len(sessions) >= 4:
                        return JSONResponse({}, status_code=429)
                    sessions[key] = Stream(state.model)
                return JSONResponse({"ready": True})
            if action == "end":
                sessions.pop(key, None)
                return JSONResponse({})
            if action != "audio":
                raise ValueError("action")
            if key not in sessions:
                return JSONResponse({"needsStart": True})
            encoded, seq = payload["pcm"], payload["seq"]
            if not isinstance(encoded, str) or len(encoded) > 53336 or type(seq) is not int or seq <= 0:
                raise ValueError("packet")
            pcm = base64.b64decode(encoded, validate=True)
            if len(pcm) % 2 or len(pcm) > 40000:
                raise ValueError("samples")
            return JSONResponse(await asyncio.to_thread(sessions[key].accept, seq, pcm))
    except (KeyError, ValueError, TypeError, AttributeError, json.JSONDecodeError):
        return JSONResponse({"error": "invalid_packet"}, status_code=400)


app = Starlette(routes=[Route("/", audio, methods=["POST"])], lifespan=lifespan)
