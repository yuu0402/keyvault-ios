"""iOS 只读合成快照；所有事件、时钟和响应固定，不连接服务。"""
import json

from controller import Authority, Controller, NOW
from core import FakeTransport


def demo():
    transport = FakeTransport()
    book = Controller(Authority(), lambda: NOW, transport, monotonic=lambda: 100)
    try:
        entry, model = "demo-a", "demo-enum"
        initial, first_button = book.offer(entry, model)
        first = book.run(book.confirm(first_button, "probe"))
        cached, second_button = book.offer(entry, model)
        assert first == cached
        repeated = book.run(book.confirm(second_button, "retest"))
        declaration = book.review(entry, "demo-other")
        before = book.reminders(entry, {"new_api_quota": 5})
        operation = book.begin_use(entry, "copy")
        book.complete_use(operation)
        after = book.reminders(entry, {"new_api_quota": 5})
        return dict(schema="vault.demo.v2.1", synthetic=True, generated_at=NOW,
                    calls=len(transport.calls),
                    checks=[initial, first, repeated, declaration],
                    before_copy=before, after_copy=after)
    finally:
        book.close()


if __name__ == "__main__":
    print(json.dumps(demo(), ensure_ascii=False, sort_keys=True, indent=2))
