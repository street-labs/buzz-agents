#!/usr/bin/env python3
"""Offline regression tests for live-steering run guards."""
import io
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

import pi_rpc_owner as rpc


def owner():
    o = rpc.PiOwner.__new__(rpc.PiOwner)
    o.texts, o.buf, o.usage, o.errors = [], [], [], []
    o.run_turns = o.run_cost = o.noops = 0
    o.turn_calls = []
    o.cycle_hits = 0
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


def turn(o, content=None, input=100, output=10, cache=1000):
    o.on_event({"type": "turn_end", "message": {
        "model": "z-ai/glm-5.3-flash",
        "usage": {"input": input, "output": output, "cacheRead": cache},
        "content": content or [],
    }})


class SteeringGuardTests(unittest.TestCase):
    def test_call_cap_aborts_and_clears_queued_steering(self):
        o = owner()
        with mock.patch.object(rpc, "PI_MAX_TURNS", 3):
            for _ in range(3):
                turn(o)
        self.assertEqual(o.cap_reason, "3 model calls reached the live-steering run cap")
        self.assertEqual(o.writes, [{"type": "clear_queue"}, {"type": "abort"}])

    def test_cost_cap_includes_cached_tokens(self):
        o = owner()
        with mock.patch.object(rpc, "PI_MAX_COST_USD", 0.001):
            turn(o, cache=200_000)
        self.assertIn("live-steering run cost cap", o.cap_reason)
        self.assertEqual(o.writes[-1], {"type": "abort"})

    def test_noop_cap_resets_after_real_tool_call(self):
        o = owner()
        noop = [{"type": "toolCall", "name": "bash", "arguments": {"command": "true"}}]
        real = [{"type": "toolCall", "name": "read", "arguments": {"path": "x"}}]
        with mock.patch.object(rpc, "PI_MAX_NOOPS", 3):
            turn(o, noop)
            turn(o, noop)
            turn(o, real)
            self.assertIsNone(o.cap_reason)
            turn(o, noop)
            turn(o, noop)
            turn(o, noop)
        self.assertEqual(o.cap_reason, "3 consecutive no-op tool calls")

    def test_cap_notice_is_delivered_once(self):
        o = owner()
        with mock.patch.object(rpc, "PI_MAX_TURNS", 1):
            turn(o)
            turn(o)
        settled = {}
        o.settle = lambda aborted, text, usage, out: settled.update(aborted=aborted, text=text)
        o.on_event({"type": "agent_settled", "aborted": False})
        self.assertTrue(settled["aborted"])
        self.assertIn("Stopped by the live-steering guard", settled["text"])
        self.assertEqual(len(o.writes), 2)


class FinalMessageTests(unittest.TestCase):
    def test_settle_returns_only_final_complete_assistant_message(self):
        o = owner()
        o.on_event({"type": "message_update", "assistantMessageEvent": {
            "type": "text_delta", "delta": "progress"}})
        o.on_event({"type": "message_end", "message": {"role": "assistant", "content": [
            {"type": "text", "text": "progress"}]}})
        o.on_event({"type": "message_update", "assistantMessageEvent": {
            "type": "text_delta", "delta": "final answer"}})
        o.on_event({"type": "message_end", "message": {"role": "assistant", "content": [
            {"type": "text", "text": "final answer"}]}})
        settled = {}
        o.settle = lambda aborted, text, usage, out: settled.update(text=text)
        o.on_event({"type": "agent_settled", "aborted": False})
        self.assertEqual(settled["text"], "final answer")

    def test_aborted_partial_message_uses_buffered_deltas(self):
        o = owner()
        o.on_event({"type": "message_update", "assistantMessageEvent": {
            "type": "text_delta", "delta": "partial"}})
        settled = {}
        o.settle = lambda aborted, text, usage, out: settled.update(text=text)
        o.on_event({"type": "agent_settled", "aborted": True})
        self.assertEqual(settled["text"], "partial")

    def test_completed_messages_stream_live_and_settle_closes_active_flag(self):
        o = owner()
        o.begin_run = lambda: True
        o.on_event({"type": "agent_start"})
        self.assertTrue(os.path.exists(o.live_flag()))
        o.on_event({"type": "message_end", "message": {"role": "assistant", "content": [
            {"type": "text", "text": "progress"}]}})
        with open(o.live_path()) as f:
            events = [__import__("json").loads(line) for line in f]
        self.assertEqual(events[0]["message"]["content"][0]["text"], "progress")
        o.settle = lambda *args: None
        o.on_event({"type": "agent_settled", "aborted": False})
        self.assertFalse(os.path.exists(o.live_flag()))


class RuntimeConfigTests(unittest.TestCase):
    def test_fingerprint_changes_with_key_without_exposing_it(self):
        with mock.patch.dict(os.environ, {"PPQ_API_KEY": "secret-old"}):
            old = rpc.runtime_fingerprint()
            self.assertNotIn("secret-old", old)
        with mock.patch.dict(os.environ, {"PPQ_API_KEY": "secret-new"}):
            self.assertNotEqual(old, rpc.runtime_fingerprint())

    def test_model_change_recycles_live_thread_owner(self):
        class FakeOwner:
            harness = "pi"

            def __init__(self, daemon, odir, session_id, work_dir, model, prompt, log):
                self.model = model
                self.proc = mock.Mock()
                self.proc.poll.return_value = None
                self.shutdown = mock.Mock()

        with tempfile.TemporaryDirectory() as state:
            daemon = rpc.Daemon(state, 1800, 8)
            with mock.patch.dict(rpc.OWNERS, {"pi": FakeOwner}), mock.patch("builtins.open", mock.mock_open()):
                odir = os.path.join(state, "owner")
                first, _ = daemon.get_owner(odir, {"harness": "pi", "model": "ppq/old"})
                second, started = daemon.get_owner(odir, {"harness": "pi", "model": "ppq/new"})
            self.assertTrue(started)
            self.assertIsNot(first, second)
            first.shutdown.assert_called_once()
            self.assertEqual(second.model, "ppq/new")

    def test_key_change_recycles_daemon_without_a_model_call(self):
        with tempfile.TemporaryDirectory() as state:
            env = dict(os.environ, PPQ_API_KEY="secret-old")
            old = subprocess.Popen(
                [sys.executable, os.path.abspath(rpc.__file__), "daemon", "--state-dir", state],
                env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                deadline = time.time() + 10
                while True:
                    try:
                        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                            sock.connect(os.path.join(state, "rpc-owner.sock"))
                        break
                    except OSError:
                        if time.time() >= deadline:
                            raise
                        time.sleep(0.05)
                with mock.patch.dict(os.environ, {"PPQ_API_KEY": "secret-new"}):
                    rpc.spawn_daemon(state)
                    expected = rpc.runtime_fingerprint()
                self.assertEqual(old.wait(timeout=10), 0)
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                    sock.connect(os.path.join(state, "rpc-owner.sock"))
                    runtime = rpc.socket_request(sock, {"action": "runtime"})
                self.assertEqual(runtime["runtime_fingerprint"], expected)
            finally:
                if old.poll() is None:
                    old.kill()
                try:
                    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                        sock.connect(os.path.join(state, "rpc-owner.sock"))
                        rpc.socket_request(sock, {"action": "shutdown"})
                    deadline = time.time() + 10
                    while os.path.exists(os.path.join(state, "rpc-owner.sock")) and time.time() < deadline:
                        time.sleep(0.05)
                except OSError:
                    pass


class PendingCountTests(unittest.TestCase):
    def test_stale_inbox_entries_do_not_wedge_pending(self):
        o = owner()
        o.inbox = os.path.join(o.odir, "inbox")
        os.makedirs(o.inbox)
        for mid, state in (("old1", "accepted"), ("old2", "included_in_run"), ("old3", "completed")):
            rpc.write_json(os.path.join(o.inbox, mid + ".json"), {"msg_id": mid, "state": state})
        self.assertEqual(o.pending_count(), 0)
        rpc.write_json(os.path.join(o.inbox, "new1.json"), {"msg_id": "new1", "state": "discovered"})
        self.assertEqual(o.pending_count(), 1)
        o.active = True
        o.pending_ids = ["live1"]
        self.assertEqual(o.pending_count(), 2)

    def test_deliver_tracks_live_message_in_pending_ids(self):
        o = owner()
        o.inbox = os.path.join(o.odir, "inbox")
        os.makedirs(o.inbox)
        o.active = True
        o.run_id = "run1"
        rpc.write_json(os.path.join(o.inbox, "m1.json"), {"msg_id": "m1", "state": "discovered"})
        o.send = lambda text, routing, running: (True, None)
        ok, err = o.deliver("m1", "hi", "steer")
        self.assertTrue(ok, err)
        self.assertEqual(o.pending_ids, ["m1"])
        self.assertEqual(rpc.read_json(os.path.join(o.inbox, "m1.json"))["state"], "included_in_run")


if __name__ == "__main__":
    unittest.main()
