#!/usr/bin/env python3
"""Offline regression tests for the NO OUTPUT settle guard in pi_rpc_owner.py."""
import io
import tempfile
import threading
import unittest

import pi_rpc_owner as rpc


def owner():
    o = rpc.PiOwner.__new__(rpc.PiOwner)
    o.texts, o.buf, o.usage, o.errors = [], [], [], []
    o.run_turns = o.run_cost = o.noops = 0
    o.cap_reason = None
    o.session_id = "sid"
    o.lock = threading.RLock()
    o.active = False
    o.pending_ids = []
    o._tmp = tempfile.TemporaryDirectory()
    o.odir = o._tmp.name
    o.log = io.StringIO()
    o.writes = []
    o.write = lambda rec: o.writes.append(rec) or (True, None)
    return o


def assistant(o, text):
    o.on_event({"type": "message_end", "message": {"role": "assistant", "content": [
        {"type": "text", "text": text}]}})


class NoOutputGuardTests(unittest.TestCase):
    def test_silent_no_output_detection(self):
        self.assertTrue(rpc.is_silent_no_output("NO OUTPUT"))
        self.assertTrue(rpc.is_silent_no_output("no output."))
        self.assertTrue(rpc.is_silent_no_output("[[WATCHER: fresh]]\nNO OUTPUT"))
        self.assertFalse(rpc.is_silent_no_output("final answer"))
        self.assertFalse(rpc.is_silent_no_output("no outputs"))
        self.assertFalse(rpc.is_silent_no_output(""))

    def test_trailing_no_output_keeps_earlier_report(self):
        o = owner()
        for text in ("@builder review up on org/repo#1: 1 blocking finding", "NO OUTPUT"):
            assistant(o, text)
        settled = {}
        o.settle = lambda aborted, text, usage, out: settled.update(text=text)
        o.on_event({"type": "agent_settled", "aborted": False})
        self.assertEqual(settled["text"], "@builder review up on org/repo#1: 1 blocking finding")

    def test_no_output_alone_stays_silent(self):
        o = owner()
        assistant(o, "NO OUTPUT")
        settled = {}
        o.settle = lambda aborted, text, usage, out: settled.update(text=text)
        o.on_event({"type": "agent_settled", "aborted": False})
        self.assertEqual(settled["text"], "NO OUTPUT")

    def test_normal_final_text_untouched(self):
        o = owner()
        for text in ("progress note", "final answer"):
            assistant(o, text)
        settled = {}
        o.settle = lambda aborted, text, usage, out: settled.update(text=text)
        o.on_event({"type": "agent_settled", "aborted": False})
        self.assertEqual(settled["text"], "final answer")


if __name__ == "__main__":
    unittest.main()
