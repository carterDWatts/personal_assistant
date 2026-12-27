import io
import unittest
import numpy as np
from engine.runtime import Event
from engine.tools import ToolError
from engine.voice.intent import VoiceInput, BACKGROUND
from engine.voice.recognize import Recognizer, read_exact, live_text


class VoiceIntentTests(unittest.IsolatedAsyncioTestCase):
    async def test_match_requires_the_whole_response_and_passes_normal_text_immediately(self):
        saved = []
        gate = VoiceInput(lambda: saved.append(True))
        async def stream():
            yield Event("text", "[[")
            yield Event("text", "backstory]]")
            self.assertTrue(gate.accepted)
            yield Event("text", " follows")
        self.assertEqual([e.text async for e in gate.screen(stream())], ["[[backstory]]", " follows"])
        self.assertEqual(saved, [True])

    async def test_ignored_turn_blocks_late_tool_execution_and_output(self):
        gate = VoiceInput(lambda: self.fail("Saved a background pickup"))
        async def stream():
            yield Event("assistant_text", BACKGROUND)
            with self.assertRaises(ToolError):
                gate.accept()
            yield Event("tool_use", name="plans_list")
            yield Event("text", "I'll do it.")
        self.assertEqual([e async for e in gate.screen(stream())], [])
        self.assertTrue(gate.ignored)


class voice_test(unittest.TestCase):
    def test_audio_pipe_handles_fragmented_reads(self):
        class Fragmented(io.BytesIO):
            def read(self, size=-1): return super().read(min(size,2))
        self.assertEqual(read_exact(Fragmented(b'abcdefgh'),8),b'abcdefgh')
        self.assertIsNone(read_exact(io.BytesIO(),8))
        with self.assertRaises(ValueError): read_exact(Fragmented(b'abc'),8)

    def test_invalid_audio_is_rejected_before_decoding(self):
        recognizer=object.__new__(Recognizer)
        for rate,samples in [(0,np.zeros(100)),(999999,np.zeros(100)),(16000,np.array([float('nan')]))]:
            with self.assertRaises(ValueError): recognizer.accept(rate,samples)

    def test_live_corrections_keep_new_words_without_restoring_mistakes(self):
        self.assertEqual(live_text('Pe does this take input now', 'How quickly does this take input?'), 'How quickly does this take input? now')
        self.assertEqual(live_text('How quickly does this take in put', 'How quickly does this take input?'), 'How quickly does this take input?')
        self.assertEqual(live_text('How quickly', ''), 'How quickly')
