"""Single approved export, no transport or storage implementation."""
import json
import re
from math import isfinite
from time import monotonic
from dataclasses import dataclass, field
from threading import Lock
from typing import Protocol

EXPORT = "/isolated/business-export.v1.json"
MAX_BYTES = 4096
INTERVAL = 300


@dataclass(frozen=True)
class Location:
    alias: str
    path: str
    pin: str

    def valid(self) -> bool:
        return (type(self.alias) is str
                and re.fullmatch(r"[a-z][a-z0-9-]{0,31}", self.alias) is not None
                and type(self.path) is str and self.path == EXPORT
                and type(self.pin) is str
                and re.fullmatch(r"demo-pin:[A-Z]", self.pin) is not None)


@dataclass(frozen=True)
class Export:
    # This revision only accepts non-secret fixture labels.
    label: str = field(repr=False)


class Cancelled(Exception):
    """The lifetime of this particular registration or poll ended."""


class Attempt:
    """One absolute deadline. Only short, nonblocking actions may run under the gate."""

    def __init__(self, lock, clock, deadline):
        self._lock = lock
        self._clock = clock
        self._deadline = deadline
        self._cancelled = False

    def _remaining_locked(self):
        if self._cancelled:
            raise Cancelled()
        left = self._deadline - self._clock()
        if not left > 0:
            raise TimeoutError()
        return left

    def remaining(self):
        with self._lock:
            return self._remaining_locked()

    def run(self, action):
        """Linearize a mock I/O start or final atomic publication with revocation."""
        with self._lock:
            self._remaining_locked()
            return action()

    def wait_for(self, event):
        """Cooperative fake wait; never hold the state lock while waiting."""
        while not event.wait(min(0.01, self.remaining())):
            pass
        self.remaining()


class BoundFile(Protocol):
    location: Location

    def read_once(self, limit: int) -> bytes:
        """Same verified session and confined regular file; cap at limit bytes."""
        ...

    def close(self) -> None:
        """Always release, even after cancellation or expiry. Must be idempotent."""
        ...


class TrustedReader(Protocol):
    def bind(self, target: Location, attempt: Attempt) -> BoundFile:
        """Verify before access. No payload read, fallback, shell or listing."""
        ...


class EncryptedStore(Protocol):
    def commit_if_changed(self, target: Location, data: Export, attempt: Attempt) -> bool:
        """Atomically compare and seal. False for unchanged, raise without mutation."""
        ...


class Refused(Exception):
    """Reader rejected the binding or file."""


def _unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate field")
    return result


def _parse(raw: bytes) -> Export:
    if type(raw) is not bytes or not 0 < len(raw) <= MAX_BYTES:
        raise ValueError("size or type")
    obj = json.loads(raw.decode("utf-8"), object_pairs_hook=_unique)
    if (type(obj) is not dict or obj.keys() != {"format", "slot", "label"}
            or obj["format"] != "business-export.demo/1"
            or obj["slot"] != "demo" or obj["label"] not in ("DEMO-A", "DEMO-B")):
        raise ValueError("schema")
    return Export(obj["label"])


class Sync:
    """One lifetime registration. Poll calls never overlap."""

    def __init__(self, reader: TrustedReader, store: EncryptedStore, *,
                 timeout=5.0, clock=monotonic):
        if type(timeout) not in (int, float) or not 0 < timeout <= 60 or not isfinite(timeout):
            raise ValueError("invalid timeout")
        self._timeout = timeout
        self._clock = clock
        self._reader = reader
        self._store = store
        self._lock = Lock()
        self._target = None
        self._revoked = False
        self._enabled = False
        self._active = None
        self._due = 0

    def _begin_locked(self, deadline):
        self._active = Attempt(self._lock, self._clock, deadline)
        return self._active

    def _cancel_locked(self):
        if self._active is not None:
            self._active._cancelled = True

    def _finish(self):
        with self._lock:
            self._cancel_locked()
            self._active = None

    def _fetch(self, target, attempt, *, read):
        attempt.remaining()
        handle = self._reader.bind(target, attempt)
        try:
            attempt.remaining()
            if type(handle.location) is not Location or handle.location != target:
                raise Refused()
            if read:
                return handle.read_once(MAX_BYTES + 1)
        finally:
            handle.close()

    def register(self, target: Location, *, approved: bool = False) -> str:
        deadline = self._clock() + self._timeout
        if approved is not True or type(target) is not Location or not target.valid():
            return "refused"
        with self._lock:
            if self._revoked or self._target is not None:
                return "refused"
            if self._active is not None:
                return "busy"
            attempt = self._begin_locked(deadline)
        try:
            self._fetch(target, attempt, read=False)
            attempt.run(lambda: setattr(self, "_target", target))
            return "registered"
        except Cancelled:
            return "cancelled"
        except TimeoutError:
            return "timeout"
        except Exception:
            return "binding_failed"
        finally:
            self._finish()

    def enable(self) -> str:
        with self._lock:
            if self._revoked or self._target is None:
                return "refused"
            self._enabled = True
            return "enabled"

    def disable(self) -> None:
        with self._lock:
            self._enabled = False
            self._cancel_locked()

    def revoke(self) -> None:
        with self._lock:
            self._enabled = False
            self._revoked = True
            self._target = None
            self._cancel_locked()

    def poll(self, *, tick=None) -> str:
        """Manual if tick is None, otherwise caller-supplied monotonic seconds."""
        deadline = self._clock() + self._timeout
        with self._lock:
            if self._revoked:
                return "revoked"
            if not self._enabled:
                return "disabled"
            if self._active is not None:
                return "busy"
            if tick is not None:
                if type(tick) is not int or tick < 0:
                    return "invalid_tick"
                if tick < self._due:
                    return "not_due"
                self._due = tick + INTERVAL
            attempt = self._begin_locked(deadline)
            target = self._target
        failure = "read_failed"
        try:
            raw = self._fetch(target, attempt, read=True)
            attempt.remaining()
            try:
                record = _parse(raw)
            except (ValueError, RecursionError):
                return "invalid_export"
            failure = "store_failed"
            attempt.remaining()
            changed = self._store.commit_if_changed(target, record, attempt)
            return "changed" if changed else "unchanged"
        except Cancelled:
            return "cancelled"
        except TimeoutError:
            return "timeout"
        except (Refused, PermissionError):
            return "refused"
        except Exception:
            return failure
        finally:
            self._finish()
