"""ChatGPT subscription adapter over Codex's local JSON-RPC app server."""

import asyncio
import hashlib
import json
import os
import re
import shutil
import tempfile
from pathlib import Path

from engine import config
from engine.runtime import Event, Metrics, ProviderUnavailable
from engine.tools import run
from engine.runtime.storage import require_space


class CodexRequestError(RuntimeError):
    pass


class CodexRuntime:
    name = "codex"

    def __init__(self, executable=None, model=None, effort=None, persistent=True):
        self.web_search = False
        self.persistent = persistent
        self._temporary = None
        self.state = None
        self.model = model or config.OPENAI_MODEL
        self.effort = effort or config.EFFORT
        self.executable = (executable or os.environ.get("ASSISTANT_CODEX_PATH") or shutil.which("codex")
                           or shutil.which("codex", path="/opt/homebrew/bin:/usr/local/bin")
                           or "/Applications/ChatGPT.app/Contents/Resources/codex")
        self.process = None
        self.session_id = None
        self.resumed = False
        self.context_revision = 0
        self.turn_id = None
        self.interrupt_requested = False
        self.metrics = Metrics()
        self.serial = 0
        self.pending = {}
        self.events = asyncio.Queue()
        self.reader = None
        self.tools = {}
        self.usage_baseline = None
        self.latest_usage = {}
        self.context_tokens = 0
        self.needs_reseed = False
        self.carried_metrics = Metrics()

    async def _write(self, message):
        self.process.stdin.write((json.dumps(message) + "\n").encode())
        await self.process.stdin.drain()

    async def request(self, method, params):
        self.serial += 1
        number = self.serial
        future = asyncio.get_running_loop().create_future()
        self.pending[number] = future
        try:
            await self._write({"id": number, "method": method, "params": params})
            return await asyncio.wait_for(future, 45)
        finally:
            self.pending.pop(number, None)

    async def _read(self):
        try:
            while line := await self.process.stdout.readline():
                message = json.loads(line)
                params = message.get('params', {})
                if params.get('threadId') == self.session_id and (
                    message.get('method') == 'thread/compacted' or
                    (message.get('method') == 'item/completed' and params.get('item', {}).get('type') == 'contextCompaction')
                ):
                    self.context_revision += 1
                if "method" not in message and "id" in message:
                    future = self.pending.get(message["id"])
                    if future and not future.done():
                        if "error" in message:
                            future.set_exception(CodexRequestError(str(message["error"].get("message", "Codex rejected the request"))[:600]))
                        else:
                            future.set_result(message.get("result", {}))
                else:
                    await self.events.put(message)
        finally:
            error = RuntimeError("Codex disconnected. Your saved conversation is still available.")
            for future in self.pending.values():
                if not future.done():
                    future.set_exception(error)
            await self.events.put(error)

    async def open(self, system_prompt, tools, resume=None):
        self.tools = {s.name: s for s in tools}
        if self.persistent:
            state = Path.home() / "Library/Application Support/Personal Assistant" / config.ENV / "codex"
        else:
            require_space(Path(tempfile.gettempdir()))
            self._temporary = tempfile.TemporaryDirectory(prefix="assistant-memory-")
            state = Path(self._temporary.name)
        self.state = state
        require_space(state)
        state.mkdir(parents=True, exist_ok=True, mode=0o700)
        from engine.runtime.storage import trim_logs
        await asyncio.to_thread(trim_logs, state)
        toolsets = state / "toolsets"
        toolsets.mkdir(exist_ok=True, mode=0o700)
        signature = hashlib.sha256(json.dumps([system_prompt, self.web_search, [(t.name, t.description, t.schema) for t in tools]], sort_keys=True).encode()).hexdigest()
        def manifest(session):
            return toolsets / (hashlib.sha256(session.encode()).hexdigest() + ".txt")
        # Codex cannot change dynamic tools on resume. Reseed through Session when they change.
        if resume and (not manifest(resume).exists() or manifest(resume).read_text() != signature):
            resume = None
        # Share the user's login only; do not inherit their plugins, MCP servers or tools.
        login = Path(os.environ.get("CODEX_HOME", str(Path.home() / ".codex"))) / "auth.json"
        target = state / "auth.json"
        if login.is_file() and not target.exists():
            target.symlink_to(login)
        environment = {k: v for k, v in os.environ.items() if k in ("HOME", "PATH", "TMPDIR", "LANG", "USER", "LOGNAME")}
        environment["CODEX_HOME"] = str(state)
        disabled = ["shell_tool", "unified_exec", "apply_patch_freeform", "apps", "plugins", "multi_agent", "collab", "browser_use", "computer_use", "image_generation", "memory_tool", "code_mode", "js_repl", "view_image", "hooks", "codex_hooks", "plugin_hooks", "memories"]
        command = [self.executable, "app-server", "--stdio", "-c", 'forced_login_method="chatgpt"']
        for flag in disabled:
            command += ["-c", f"features.{flag}=false"]
        command += ["-c", "features.skip_host_skill_discovery=true", "-c", 'web_search="live"' if self.web_search else 'web_search="disabled"']
        self.process = await asyncio.create_subprocess_exec(*command, env=environment, cwd=state,
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL, limit=24*1024*1024)
        self.reader = asyncio.create_task(self._read())
        await self.request("initialize", {"clientInfo": {"name": "personal_assistant", "version": "0.1.0"}, "capabilities": {"experimentalApi": True}})
        await self._write({"method": "initialized"})
        account = await self.request("account/read", {"refreshToken": False})
        if (account.get("account") or {}).get("type") != "chatgpt":
            raise RuntimeError("Sign in to Codex with your ChatGPT subscription first. API billing is disabled.")
        params = {"baseInstructions": system_prompt, "cwd": str(state), "approvalPolicy": "never", "sandbox": "read-only",
                  "config": {"web_search": "live" if self.web_search else "disabled"}, "modelProvider": "openai"}
        if self.model:
            params["model"] = self.model
        if resume:
            params["threadId"] = resume
            try:
                result = await self.request("thread/resume", params)
                self.resumed = True
            except CodexRequestError as error:
                if not any(phrase in str(error).lower() for phrase in ("not found", "no rollout", "does not exist", "unable to find")):
                    raise
                params.pop("threadId")
        if not self.resumed:
            params["dynamicTools"] = [{"type": "function", "name": s.name, "description": s.description, "inputSchema": s.schema} for s in tools]
            params["environments"] = []
            result = await self.request("thread/start", params)
        self.session_id = result["thread"]["id"]
        manifest(self.session_id).write_text(signature)

    async def restart(self, system_prompt, tools):
        previous=self.metrics
        web_search=self.web_search
        await self.close()
        self.__init__(self.executable,self.model,self.effort,persistent=self.persistent)
        self.web_search=web_search
        self.carried_metrics=previous
        self.metrics=Metrics(**previous.as_dict())
        await self.open(system_prompt,tools)

    async def send(self, text, images=None, *, effort=None):
        if self.state:
            require_space(self.state)
        try:
            async for event in self._send(text, images, effort): yield event
        finally:
            # An interrupted/failed generator may never consume turn/completed.
            self.turn_id=None
            self.interrupt_requested=False

    async def _send(self, text, images=None, effort=None):
        params = {"threadId": self.session_id, "input": [{"type": "text", "text": text}]+[{"type":"image","url":"data:"+image["mime"]+";base64,"+image["data"]} for image in (images or [])], "environments": [], "effort": effort or self.effort}
        if self.model: params["model"] = self.model
        result = await self.request("turn/start", params)
        self.turn_id = result["turn"]["id"]
        if self.interrupt_requested:
            await self.interrupt()
        started = asyncio.get_running_loop().time()
        while True:
            try:
                message = await asyncio.wait_for(self.events.get(), 90)
            except asyncio.TimeoutError:
                self.needs_reseed=True
                try:
                    await self.interrupt()
                except Exception:
                    await self.close()
                raise RuntimeError("The reply timed out. Reconnect to continue.") from None
            if isinstance(message, Exception):
                raise message
            if asyncio.get_running_loop().time() - started > 300:
                self.needs_reseed=True
                await self.interrupt()
                raise TimeoutError("The reply took too long. Please try again.")
            method, params = message.get("method"), message.get("params", {})
            if "id" in message:
                if method == "item/tool/call" and params.get("threadId") == self.session_id:
                    name = params["tool"]
                    spec = self.tools.get(name)
                    yield Event("tool_use", name=name, payload=params.get("arguments", {}))
                    tool_started = asyncio.get_running_loop().time()
                    answer, failed = await run(spec, params["arguments"]) if spec else ("Unknown tool", True)
                    if name == "website_browser":
                        # The owner may spend several minutes signing in or reviewing a form.
                        started += asyncio.get_running_loop().time() - tool_started
                    from engine.images import tool_content
                    answer, tool_images = tool_content(answer)
                    content=[{"type":"inputText","text":answer}]+[{"type":"inputImage","imageUrl":"data:"+image["mime"]+";base64,"+image["data"]} for image in tool_images]
                    await self._write({"id": message["id"], "result": {"contentItems": content, "success": not failed}})
                    yield Event("tool_result", name=name, payload={"content": answer, "is_error": failed})
                else:
                    await self._write({"id": message["id"], "error": {"code": -32601, "message": "Unsupported request"}})
                continue
            if params.get("threadId") != self.session_id:
                continue
            if params.get("turnId") and params["turnId"] != self.turn_id:
                continue
            if method == "thread/tokenUsage/updated":
                usage = params["tokenUsage"]["total"]
                if self.usage_baseline is None:
                    last = params["tokenUsage"]["last"]
                    self.usage_baseline = {k: usage.get(k, 0) - last.get(k, 0) for k in usage}
                self.latest_usage = usage
                last=params['tokenUsage'].get('last',{})
                self.context_tokens=last.get('totalTokens',last.get('inputTokens',0)+last.get('outputTokens',0))
                for field, key in (("input_tokens", "inputTokens"), ("output_tokens", "outputTokens"), ("cache_read_tokens", "cachedInputTokens"), ("cache_write_tokens", "cacheWriteInputTokens")):
                    setattr(self.metrics, field, getattr(self.carried_metrics,field)+max(0, usage.get(key, 0) - self.usage_baseline.get(key, 0)))
            elif method == "item/agentMessage/delta":
                yield Event("text", text=params["delta"])
            elif method == "item/completed" and params.get("item", {}).get("type") == "agentMessage":
                yield Event("assistant_text", text=params["item"]["text"])
            elif method == "turn/completed" and params["turn"]["id"] == self.turn_id:
                self.turn_id = None
                self.interrupt_requested = False
                if params["turn"].get("status") != "completed":
                    self.needs_reseed=params["turn"].get("status")=="failed"
                    error = params["turn"].get("error") or {}
                    message = error.get("message", "") if isinstance(error, dict) else str(error)
                    status = re.search(r"(?:status|HTTP)\s+(\d{3})\b", message, re.IGNORECASE)
                    if status:
                        raise ProviderUnavailable(f"ChatGPT could not answer (HTTP {status[1]}). Your message is saved. You can switch to Claude while the connection is unavailable.")
                    raise RuntimeError("The reply was interrupted or failed. You can continue the conversation.")
                self.metrics.turns += 1
                yield Event("done", payload=Metrics(turns=1).as_dict())
                return

    async def interrupt(self):
        self.interrupt_requested = True
        if self.turn_id:
            await self.request("turn/interrupt", {"threadId": self.session_id, "turnId": self.turn_id})

    async def close(self):
        if self.process and self.process.returncode is None:
            self.process.terminate()
            try:
                await asyncio.wait_for(self.process.wait(), 5)
            except asyncio.TimeoutError:
                self.process.kill()
                await self.process.wait()
        if self.reader:
            await asyncio.gather(self.reader, return_exceptions=True)
        if self._temporary:
            self._temporary.cleanup()
            self._temporary = None
        return self.metrics
