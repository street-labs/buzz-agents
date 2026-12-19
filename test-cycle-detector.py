#!/usr/bin/env python3
"""Offline tests for the opt-in jev cycle detector in pi_rpc_owner.py.

Run: python3 test-cycle-detector.py
Stubs jev (no model calls, no network) and exercises _cycle_check parsing,
the confidence threshold, and fail-open behavior.
"""
import os
import types
import unittest
from unittest import mock

os.environ.setdefault("PI_CYCLE_CHECK", "1")
import pi_rpc_owner as rpc


class Log:
    def __init__(self):
        self.lines = []

    def write(self, s):
        self.lines.append(s)


def owner():
    return types.SimpleNamespace(turn_calls=[], cycle_hits=0, log=Log())


class CycleCheckTest(unittest.TestCase):
    def test_parsing_jev_choice_output(self):
        o = owner()
        o.turn_calls = ["bash: swift build"] * 12
        fake = mock.Mock(returncode=0, stdout="choice\tyes\tp=0.9654\n\t\n")
        with mock.patch.object(rpc.subprocess, "run", return_value=fake):
            self.assertTrue(rpc.PiOwner._cycle_check(o))

    def test_high_confidence_no_is_not_a_hit(self):
        o = owner()
        o.turn_calls = ["read: %d.swift" % i for i in range(12)]
        fake = mock.Mock(returncode=0, stdout="choice\tno\tp=0.9124\n\t\n")
        with mock.patch.object(rpc.subprocess, "run", return_value=fake):
            self.assertFalse(rpc.PiOwner._cycle_check(o))

    def test_no_below_threshold(self):
        o = owner()
        o.turn_calls = ["bash: swift build"] * 12
        fake = mock.Mock(returncode=0, stdout="choice\tno\tp=0.99\n\t\n")
        with mock.patch.object(rpc.subprocess, "run", return_value=fake):
            self.assertFalse(rpc.PiOwner._cycle_check(o))

    def test_fail_open_on_jev_missing(self):
        o = owner()
        o.turn_calls = ["bash: swift build"] * 12
        with mock.patch.object(rpc.subprocess, "run",
                               side_effect=FileNotFoundError("jev")):
            self.assertFalse(rpc.PiOwner._cycle_check(o))

    def test_fail_open_on_timeout(self):
        o = owner()
        o.turn_calls = ["bash: swift build"] * 12
        with mock.patch.object(rpc.subprocess, "run", side_effect=rpc.subprocess.TimeoutExpired("jev", 20)):
            self.assertFalse(rpc.PiOwner._cycle_check(o))

    def test_fail_open_on_garbage_output(self):
        o = owner()
        o.turn_calls = ["bash: swift build"] * 12
        fake = mock.Mock(returncode=1, stdout="")
        with mock.patch.object(rpc.subprocess, "run", return_value=fake):
            self.assertFalse(rpc.PiOwner._cycle_check(o))

    def test_empty_history_skips_jev(self):
        o = owner()
        with mock.patch.object(rpc.subprocess, "run") as run:
            self.assertFalse(rpc.PiOwner._cycle_check(o))
            run.assert_not_called()


if __name__ == "__main__":
    unittest.main(verbosity=2)
