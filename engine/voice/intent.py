"""Let the conversational model pass on an open-mic pickup in the same turn."""

from engine.runtime import Event
from engine.tools import ToolError


BACKGROUND = "[[background]]"
VOICE_PROMPT = f"""This is an open microphone. Decide whether the next transcript is meant for you before using tools or speaking.
Use the conversation, especially your last question. Only if the context clearly indicates incidental speech (a side conversation addressed to someone else, media playback, your own echo, or recognition noise), return exactly {BACKGROUND} and nothing else. Take no action and disregard that transcript in later turns.
Assume the speaker is talking to you when unsure. Short answers, interruptions, corrections, quoted speech, new topics and rough dictation can all be intentional. Never require a wake word. If the request is unclear, ask before acting.

Microphone transcript:"""


class VoiceInput:
    """Delay the user row and its memory job until the first reply or tool call."""

    def __init__(self, save):
        self.save = save
        self.accepted = False
        self.ignored = False

    def accept(self):
        if self.ignored:
            raise ToolError("This microphone pickup was ignored. Take no action.")
        if not self.accepted:
            self.accepted = True
            self.save()

    async def screen(self, events):
        # Both runtimes stream deltas followed by the complete text. Only hold
        # back a possible control token, never the opening words of a reply.
        prefix = ""
        async for event in events:
            if self.ignored:
                continue
            if not self.accepted:
                if event.kind == "text":
                    prefix += event.text
                    if BACKGROUND.startswith(prefix.strip()):
                        continue
                    event = Event("text", text=prefix)
                elif event.kind == "assistant_text":
                    if event.text.strip() == BACKGROUND:
                        self.ignored = True
                        continue
                elif event.kind == "done" and prefix.strip() == BACKGROUND:
                    self.ignored = True
                    continue
                self.accept()
                if prefix and event.kind not in ("text", "assistant_text"):
                    yield Event("text", text=prefix)
            yield event
