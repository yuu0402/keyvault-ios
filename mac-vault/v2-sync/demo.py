"""Offline fixtures only. No persistent state or encryption."""
from dataclasses import dataclass, field, replace
from sync_core import EXPORT, INTERVAL, MAX_BYTES, Location, Refused, Sync

HERE = Location("demo-box", EXPORT, "demo-pin:A")
A = b'{"format":"business-export.demo/1","slot":"demo","label":"DEMO-A"}'
B = A.replace(b"DEMO-A", b"DEMO-B")


@dataclass(frozen=True, eq=False)
class _Object:
    pin: str = HERE.pin
    permitted: bool = True
    kind: str = "regular"
    payload: bytes = field(default=A, repr=False)


def _attribute(name):
    # Even replacing an object with identical bytes gives it a new identity.
    def update(reader, value):
        if name == "payload" and type(value) is not bytes:
            raise TypeError("immutable bytes required")
        reader._current = replace(reader._current, **{name: value})

    return property(lambda reader: getattr(reader._current, name), update)


def _noop(phase, attempt):
    pass


class FakeSFTP:
    pin = _attribute("pin")
    permitted = _attribute("permitted")
    kind = _attribute("kind")
    payload = _attribute("payload")

    def __init__(self):
        self._current = _Object()
        self.binds = self.opens = self.closes = self.reads = 0
        self.limit = None
        self.cut_after = None
        self.step = _noop

    def bind(self, target, attempt):
        def start():
            self.binds += 1
            obj = self._current
            if target != HERE or obj.pin != target.pin or obj.kind != "regular":
                raise Refused()
            if not obj.permitted:
                raise PermissionError()
            handle = _Snapshot(self, obj, attempt)
            self.opens += 1
            return handle

        self.step("before_bind", attempt)
        handle = attempt.run(start)
        try:
            self.step("binding", attempt)
            attempt.run(handle._check)
            return handle
        except BaseException:
            # Ownership transfers only after a successful return.
            handle.close()
            raise


class _Snapshot:
    def __init__(self, reader, obj, attempt):
        self._reader = reader
        self._obj = obj
        self._attempt = attempt
        self._closed = self._used = False

    @property
    def location(self):
        return HERE

    def _check(self):
        if self._closed or self._reader._current is not self._obj:
            raise Refused()

    def read_once(self, limit):
        reader = self._reader

        def start():
            self._check()
            if self._used or type(limit) is not int or not 0 < limit <= MAX_BYTES + 1:
                raise Refused()
            self._used = True
            reader.reads += 1
            reader.limit = limit
            return self._obj.payload[:limit]

        reader.step("before_read", self._attempt)
        data = self._attempt.run(start)
        reader.step("reading", self._attempt)
        self._attempt.run(self._check)
        if reader.cut_after is not None and reader.cut_after < len(data):
            # A transport failure is not EOF, even if the prefix parses.
            raise EOFError("incomplete export")
        return data

    def close(self):
        if self._closed:
            return
        self._closed = True
        try:
            self._reader.step("closing", self._attempt)
        finally:
            self._obj = None
            self._reader.closes += 1


class MemorySpy:
    """Copy-on-write fake; no encryption, persistence or cross-process semantics."""
    def __init__(self):
        self.versions = ()
        self.fail = False
        self.stages = 0
        self.step = _noop

    def commit_if_changed(self, target, data, attempt):
        if target != HERE:
            raise Refused()

        def start():
            self.stages += 1
            return self.versions

        self.step("before_stage", attempt)
        previous = attempt.run(start)
        changed = not previous or previous[-1] != data
        staged = previous + (data,) if changed else previous
        self.step("staged", attempt)
        if self.fail:
            raise OSError("staging failure")

        def publish():
            if self.versions is not previous:
                raise Refused()
            self.versions = staged
            return changed

        return attempt.run(publish)


def main():
    reader, store = FakeSFTP(), MemorySpy()
    sync = Sync(reader, store)

    def show(event, result):
        print(f"{event}: {result}; reads={reader.reads}; versions={len(store.versions)}")

    show("manual", sync.poll())
    show("approve", sync.register(HERE, approved=True))
    show("before enable", sync.poll())
    show("enable", sync.enable())
    show("manual", sync.poll())
    show("timer 0", sync.poll(tick=0))
    reader.payload = B
    show("timer 1", sync.poll(tick=1))
    show("timer 300", sync.poll(tick=INTERVAL))
    reader.kind = "parent_link"
    show("parent link", sync.poll())
    reader.kind = "regular"
    reader.pin = "demo-pin:B"
    show("pin changed", sync.poll())
    reader.pin = HERE.pin
    reader.payload = b"{"
    show("broken", sync.poll())
    reader.permitted = False
    show("permission lost", sync.poll())
    sync.revoke()
    show("after revoke", sync.poll())
    print(f"handles: opened={reader.opens}; closed={reader.closes}")


if __name__ == "__main__":
    main()
