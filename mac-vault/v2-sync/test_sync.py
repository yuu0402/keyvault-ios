"""Offline contract tests; no host or user configuration."""
import sys
import unittest
from threading import Event, Lock, Thread
from time import monotonic
from dataclasses import replace

from demo import A, B, HERE, FakeSFTP, MemorySpy
from sync_core import EXPORT, INTERVAL, MAX_BYTES, Attempt, Refused, Sync


class SyncTests(unittest.TestCase):
    def setUp(self):
        self.reader, self.store = FakeSFTP(), MemorySpy()
        self.sync = Sync(self.reader, self.store)

    def tearDown(self):
        self.assertEqual(self.reader.opens, self.reader.closes)

    def start(self):
        self.assertEqual(self.sync.register(HERE, approved=True), "registered")
        self.assertEqual(self.sync.enable(), "enabled")
        self.assertEqual(self.sync.poll(), "changed")
        self.assertEqual(len(self.store.versions), 1)
        self.first = tuple(self.store.versions)

    def preserved(self):
        self.assertEqual(tuple(self.store.versions), self.first)

    def test_requires_manual_approval_and_explicit_enable(self):
        self.assertEqual(self.sync.enable(), "refused")
        for answer in (False, 1, "yes", None):
            self.assertEqual(self.sync.register(HERE, approved=answer), "refused")
        self.assertEqual(self.sync.poll(), "disabled")
        self.assertEqual(self.reader.binds, 0)
        self.assertEqual(self.sync.register(HERE, approved=True), "registered")
        self.assertEqual(self.sync.poll(tick=0), "disabled")
        self.assertEqual(self.reader.reads, 0)
        self.assertEqual(self.sync.register(replace(HERE, alias="second"), approved=True), "refused")
        self.assertEqual(self.reader.binds, 1)

    def test_exact_file_and_alias_no_backend_calls(self):
        invalid = [replace(HERE, path=p) for p in
                   ("", ".", "../x", EXPORT + "/..", EXPORT + "\0", "/isolated/*",
                    EXPORT + ".bak", "/isolated/../isolated/business-export.v1.json",
                    "/isolated//business-export.v1.json", "~/export", "/example/file",
                    "/isolated/%2e%2e/file", "file:///example", EXPORT + "\n")]
        invalid += [replace(HERE, alias=a) for a in
                    ("", "user@box", "a:b", "a.b", "-x", "x\ny", "a/b", "a" * 33, "*")]
        invalid += [replace(HERE, pin=""), replace(HERE, pin="auto"), None]
        for target in invalid:
            with self.subTest(target=target):
                self.assertEqual(self.sync.register(target, approved=True), "refused")
        self.assertEqual(self.reader.binds, 0)

    def test_pin_on_registration_and_every_read(self):
        self.reader.pin = "demo-pin:B"
        self.assertEqual(self.sync.register(HERE, approved=True), "binding_failed")
        self.assertEqual(self.reader.reads, 0)
        self.reader.pin = HERE.pin
        self.start()
        self.reader.pin = "demo-pin:B"
        self.assertEqual(self.sync.poll(), "refused")
        self.assertEqual(self.reader.reads, 1)
        self.preserved()

    def test_reject_wrong_attested_binding_before_payload(self):
        self.start()
        original = self.reader.bind
        for bad in (replace(HERE, alias="other"), replace(HERE, path=EXPORT + "x"),
                    replace(HERE, pin="demo-pin:B")):
            def wrong(target, attempt):
                handle = original(target, attempt)

                class Wrong:
                    location = bad
                    close = handle.close
                    read_once = handle.read_once

                return Wrong()

            self.reader.bind = wrong
            self.assertEqual(self.sync.poll(), "refused")
        self.assertEqual(self.reader.reads, 1)
        self.preserved()

    def test_links_nonfiles_and_permission_revocation(self):
        self.start()
        self.reader.payload = B
        for kind in ("link", "parent_link", "directory", "special", "missing"):
            self.reader.kind = kind
            self.assertEqual(self.sync.poll(), "refused")
        self.reader.kind = "regular"
        self.reader.permitted = False
        self.assertEqual(self.sync.poll(tick=0), "refused")
        self.assertEqual(self.reader.reads, 1)
        self.preserved()

    def test_one_shot_and_change_after_binding(self):
        attempt = Attempt(Lock(), monotonic, monotonic() + 5)
        handle = self.reader.bind(HERE, attempt)
        self.assertEqual(handle.read_once(1), A[:1])
        with self.assertRaises(Refused):
            handle.read_once(1)
        handle.close()
        handle.close()
        self.assertEqual(self.reader.closes, 1)
        for key, val in (("pin", "demo-pin:B"), ("kind", "link"), ("permitted", False),
                         ("payload", B), ("payload", A)):
            reader = FakeSFTP()
            handle = reader.bind(HERE, attempt)
            setattr(reader, key, val)
            with self.assertRaises(Refused):
                handle.read_once(10)
            self.assertEqual(reader.reads, 0)
            handle.close()
            self.assertEqual(reader.opens, reader.closes)
        closed = self.reader.bind(HERE, attempt)
        closed.close()
        with self.assertRaises(Refused):
            closed.read_once(1)

    def test_bad_shape_corruption_and_bounded_size(self):
        self.start()
        invalid = (b"", b"{", b"\xff", b"null", b"[]", B + b"{}",
                   B.replace(b'"demo"', b"false"), B.replace(b"DEMO-B", b"unknown"),
                   B.replace(b"demo/1", b"demo/2"), B[:-1] + b',"x":null}',
                   B[:-1] + b',"slot":"demo"}', b"[" * 1600 + b"]" * 1600,
                   B.ljust(MAX_BYTES + 1), B.ljust(MAX_BYTES * 3))
        for payload in invalid:
            self.reader.payload = payload
            self.assertEqual(self.sync.poll(), "invalid_export")
            self.assertEqual(self.reader.limit, MAX_BYTES + 1)
            self.preserved()
        self.reader.payload = B.ljust(MAX_BYTES)
        self.assertEqual(self.sync.poll(), "changed")

    def test_only_semantic_changes_and_no_echo(self):
        self.start()
        self.reader.payload = b' {"label":"DEMO-A", "slot":"demo","format":"business-export.demo/1"}'
        self.assertEqual(self.sync.poll(), "unchanged")
        self.preserved()
        self.reader.payload = B
        self.assertEqual(self.sync.poll(), "changed")
        self.assertEqual(self.sync.poll(), "unchanged")
        self.assertEqual(len(self.store.versions), 2)
        self.assertNotIn("DEMO-", repr(self.store.versions))

    def test_transient_read_and_atomic_store_failure(self):
        self.start()
        self.reader.payload = B
        original = self.reader.bind

        def broken(target, attempt):
            raise OSError("do not surface this")

        self.reader.bind = broken
        self.assertEqual(self.sync.poll(), "read_failed")
        self.preserved()
        self.reader.bind = original
        self.store.fail = True
        self.assertEqual(self.sync.poll(), "store_failed")
        self.preserved()
        self.store.fail = False
        self.assertEqual(self.sync.poll(), "changed")

    def test_timer_and_manual_share_checks(self):
        self.start()
        for tick in (-1, True, 1.0):
            self.assertEqual(self.sync.poll(tick=tick), "invalid_tick")
        self.assertEqual(self.sync.poll(tick=0), "unchanged")
        self.reader.payload = B
        self.assertEqual(self.sync.poll(tick=INTERVAL - 1), "not_due")
        self.assertEqual(self.reader.reads, 2)
        self.assertEqual(self.sync.poll(tick=INTERVAL), "changed")
        self.sync.disable()
        self.assertEqual(self.sync.poll(), "disabled")
        self.assertEqual(self.sync.poll(tick=2 * INTERVAL), "disabled")
        self.assertEqual(self.reader.reads, 3)

    def pause(self, phase, call, *, cooperative=False):
        entered, resume = Event(), Event()
        result = []

        def step(where, attempt):
            if where != phase:
                return
            entered.set()
            if cooperative:
                attempt.wait_for(resume)
            elif not resume.wait(3):
                raise AssertionError("test barrier not released")

        self.reader.step = self.store.step = step
        thread = Thread(target=lambda: result.append(call()), daemon=True)
        thread.start()
        self.addCleanup(thread.join, 4)
        self.addCleanup(resume.set)
        self.assertTrue(entered.wait(2), phase)

        def finish(expected, *, release=True):
            if release:
                resume.set()
            thread.join(2)
            self.assertFalse(thread.is_alive(), phase)
            self.assertEqual(result, [expected], phase)
            self.assertEqual(self.reader.opens, self.reader.closes, phase)

        return finish

    def test_registration_does_not_block_revoke_and_releases(self):
        register = lambda: self.sync.register(HERE, approved=True)
        finish = self.pause("binding", register, cooperative=True)
        self.assertEqual(register(), "busy")
        self.assertEqual(self.sync.enable(), "refused")
        self.sync.revoke()
        finish("cancelled", release=False)
        self.assertEqual(self.reader.reads, 0)
        self.assertEqual(self.reader.closes, 1)
        self.assertEqual(self.sync.enable(), "refused")

    def test_revoke_before_bind_prevents_registration_io(self):
        finish = self.pause("before_bind", lambda: self.sync.register(HERE, approved=True))
        self.sync.revoke()
        finish("cancelled")
        self.assertEqual(self.reader.binds, 0)

    def test_revoke_during_read_fences_commit_and_future_calls(self):
        self.start()
        self.reader.payload = B
        finish = self.pause("reading", self.sync.poll)
        self.assertEqual(self.sync.poll(), "busy")
        self.sync.revoke()
        self.assertEqual(self.reader.reads, 2)
        finish("cancelled")
        self.assertEqual(self.sync.poll(), "revoked")
        self.assertEqual(self.sync.poll(tick=0), "revoked")
        self.assertEqual(self.sync.enable(), "refused")
        self.assertEqual(self.sync.register(HERE, approved=True), "refused")
        self.preserved()

    def test_disable_then_reenable_does_not_revive_inflight_read(self):
        self.start()
        finish = self.pause("binding", self.sync.poll)
        self.sync.disable()
        self.sync.enable()
        finish("cancelled")
        self.assertEqual(self.reader.reads, 1)
        self.preserved()
        self.assertEqual(self.sync.poll(), "unchanged")

    def test_revoke_each_start_boundary_and_final_publish(self):
        for phase, binds, reads, stages in (
                ("before_bind", 2, 1, 1), ("binding", 3, 1, 1),
                ("before_read", 3, 1, 1), ("closing", 3, 2, 1),
                ("before_stage", 3, 2, 1), ("staged", 3, 2, 2)):
            with self.subTest(phase=phase):
                self.setUp()
                self.start()
                self.reader.payload = B
                finish = self.pause(phase, self.sync.poll)
                self.assertEqual(self.sync.poll(), "busy")
                self.sync.revoke()
                finish("cancelled")
                self.assertEqual((self.reader.binds, self.reader.reads, self.store.stages),
                                 (binds, reads, stages))
                self.preserved()

    def test_replaced_object_during_read_even_if_changed_back(self):
        self.start()
        self.reader.payload = B
        finish = self.pause("reading", self.sync.poll)
        self.reader.payload = A
        self.reader.payload = B
        finish("refused")
        self.preserved()

    def test_real_monotonic_wait_times_out_and_releases(self):
        self.sync = Sync(self.reader, self.store, timeout=0.25)
        finish = self.pause("binding", lambda: self.sync.register(HERE, approved=True),
                            cooperative=True)
        finish("timeout", release=False)
        self.assertEqual(self.reader.closes, 1)
        self.assertEqual(self.sync.enable(), "refused")
        self.reader.step = lambda *args: None
        self.assertEqual(self.sync.register(HERE, approved=True), "registered")

    def test_one_deadline_across_bind_read_close_and_stage(self):
        now = [100.0]
        self.sync = Sync(self.reader, self.store, clock=lambda: now[0], timeout=4)
        self.start()
        self.reader.payload = B
        remaining = []

        def advance(phase, attempt):
            if phase in ("binding", "reading", "closing", "staged"):
                remaining.append(attempt.remaining())
                now[0] += 1

        self.reader.step = self.store.step = advance
        self.assertEqual(self.sync.poll(tick=0), "timeout")
        self.assertEqual(remaining, [4, 3, 2, 1])
        self.preserved()

    def test_timeout_at_each_boundary_preserves_old_version(self):
        now = [0]
        self.sync = Sync(self.reader, self.store, clock=lambda: now[0], timeout=1)
        self.start()
        self.reader.payload = B
        for phase in ("before_bind", "binding", "before_read", "reading",
                      "closing", "before_stage", "staged"):
            with self.subTest(phase=phase):
                finish = self.pause(phase, self.sync.poll)
                now[0] += 1
                finish("timeout")
                self.preserved()

    def test_partial_transfer_and_failed_staging_never_publish(self):
        self.start()
        self.reader.payload = B + b"   "
        self.reader.cut_after = len(B)
        self.assertEqual(self.sync.poll(), "read_failed")
        self.assertEqual(self.store.stages, 1)
        self.preserved()
        self.reader.cut_after = None
        self.store.fail = True
        finish = self.pause("staged", self.sync.poll)
        self.preserved()
        finish("store_failed")
        self.preserved()
        self.store.fail = False
        self.assertEqual(self.sync.poll(), "changed")

    def test_open_read_and_close_errors_release_once(self):
        self.start()
        self.reader.payload = B
        for phase in ("binding", "reading", "closing"):
            def fail(where, attempt):
                if where == phase:
                    raise OSError("synthetic failure")

            self.reader.step = fail
            count = self.reader.opens
            self.assertEqual(self.sync.poll(), "read_failed")
            self.assertEqual(self.reader.closes, count + 1)
            self.preserved()


if __name__ == "__main__":
    def offline(event, args):
        if event.startswith(("socket.", "subprocess.", "os.exec", "os.spawn", "os.system")):
            raise AssertionError("offline only")

    sys.addaudithook(offline)
    unittest.main(verbosity=2)
