#!/usr/bin/env python3
"""Offline regression tests for live-steering queue accounting."""
import io
import os
import tempfile
import threading
import unittest

import pi_rpc_owner as rpc


def owner():
    o = rpc.PiOwner.__new__(rpc.PiOwner)
    o.lock = threading.RLock()
    o.active = False
    o.pending_ids = []
    o._tmp = tempfile.TemporaryDirectory()
    o.odir = o._tmp.name
    o.log = io.StringIO()
    return o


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
