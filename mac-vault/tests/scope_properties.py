"""Deterministic metamorphic tests. Inputs, not Python verdicts, are replayed by Swift."""
import copy
import itertools
import json
import re

import usable

SPACES = ("", " ", "   ", "\u3000")
OBJECTS = (
    "语音识别", "批量推理功能", "GPT-4o 模型", "quartz.3-mini", "vendor/Zeta_7B",
    "无名对象", "/v1/audio/speech", "/v1/custom/any", "write access required",
    "requires a new role", "需要导出权限", "其他用途正常", "其他请求不受影响",
    "仍可使用", "read-only", "for custom-operation", "for exporting files",
)
# Deliberately independent of the production regex. A new positive with no
# predicate must fail this test, not silently vanish from the property domain.
PRED = re.compile(
    r"永久撤销|撤销|撤消|删除|吊销|作废|暂停|停用|禁用|冻结|被封禁|失效|无效|不正确|不存在|过期|错误|"
    r"no longer valid|not valid|not found|does not exist|no such|invalid|incorrect|revoked|deleted|"
    r"expired|suspended|disabled|deactivated|paused|frozen", re.I)
PAUSE = re.compile(r"暂停|停用|禁用|冻结|被封禁|suspended|disabled|deactivated|paused|frozen", re.I)
SUBJECT = r"(?:密钥|令牌|钥匙|凭据|\b(?:api[ _-]?)?(?:key|token)\b)"
SPOKEN = re.compile(
    rf"(?P<subject>{SUBJECT})(?:\s+(?:is|was|has been|has|is valid, but|valid, but)\s+|\s*"
    r"(?:(?:仅在|对).{1,16}?)?(?:已被|已暂时|已|被)?)"
    rf"(?P<predicate>{PRED.pattern})", re.I)
PREPOSED = re.compile(rf"(?:invalid|incorrect|expired|revoked|无效的?)\s*{SUBJECT}(?!\s+(?:count|limit|budget))", re.I)


def leaves(x, path=()):
    if isinstance(x, dict):
        for k, v in x.items():
            if k not in ("code", "type", "status", "status_code", "error_code"):
                yield from leaves(v, path + (k,))
    elif isinstance(x, list):
        for i, v in enumerate(x):
            yield from leaves(v, path + (i,))
    elif isinstance(x, str):
        yield path, x


def replace(body, path, text):
    out = copy.deepcopy(body)
    target = out
    for key in path[:-1]:
        target = target[key]
    target[path[-1]] = text
    return out


def stripped(text):
    # Keep a real key subject and its own predicate. No predicate is invented
    # for a bare permission code or a refusal concerning only a group/model.
    first = PREPOSED.search(text)
    if first:
        return first.group(), "dead"
    clause = SPOKEN.search(text)
    if not clause:
        return None
    verb = clause["predicate"]
    return clause["subject"] + " " + verb, "paused" if PAUSE.fullmatch(verb) else "dead"


def layouts(body, path, text, extra):
    """Move the same evidence, preserving the meaning. Never concatenate fields into a new predicate."""
    for left, right in ((extra, text), (text, extra)):
        for join in ("，", "。", ". ", "\n"):
            yield replace(body, path, left + join + right)
        yield {"message":left, "detail":right}
        yield {"message":left, "error":{"message":right}}
        yield {"errors":[left, {"detail":{"message":right}}]}
        yield {"error":{"message":{"message":left}}, "errors":[{"message":right}]}
        yield {"message":[{"message":left}, {"message":right}]}
        yield {"data":[{"id":"test-model"}], "message":left, "errors":[{"detail":right}]}


def generate(table):
    cases = []
    groups = []
    positives = inverses = moved = 0
    codes = {code for rule in usable.RULES["rules"] if rule["kind"] in ("dead", "paused")
             for code in rule["codes"]}
    for row in table:
        body, name, status = row["body"], row["name"], row["status"]
        if not isinstance(body, dict) or status in (0,408,429) or status >= 500:
            continue
        if usable.evidence(body)[1] & codes:
            continue
        if row["expect"] in ("dead", "paused"):
            anchors = [(path, text, PRED.search(text)) for path, text in leaves(body) if PRED.search(text)]
            assert anchors, name
            positives += 1
            for path, text, hit in anchors:
                for where, gap, obj in itertools.product((hit.end(), len(text)), SPACES, OBJECTS):
                    raw = text[:where] + gap + obj + text[where:]
                    cases.append([name, status, replace(body, path, raw), "not-red"])
                for extra in ("执行写入时", "On POST", "访问音频时", "此令牌可用于查询。执行写入时",
                              "This token works with GET. On POST", "通用对话正常。访问音频时",
                              "It still works.", "此密钥仍可用", "read-only", "目的不明"):
                    start = len(cases)
                    for doc in layouts(body, path, text, extra):
                        cases.append([name, status, doc, "not-red"])
                    groups.append([start, len(cases)])
                    moved += len(cases) - start
                # Remove only the additional information: exactly the original document must be red.
                cases.append([name, status, body, row["expect"]])
                inverses += 1
        elif row["expect"] in ("limited", "unconfirmed"):
            for _, text in leaves(body):
                core = stripped(text)
                if not core or core[0].lower() == text.lower():
                    continue
                # A transport outage is not a restricted key.
                if "upstream" in text.lower() or "维护" in text:
                    continue
                cases.append([name, status, {"message":core[0]}, core[1]])
                inverses += 1
    assert positives and inverses
    mutations = len(cases) - inverses
    assert moved == positives * 10 * 20
    assert mutations - moved >= positives * 2 * len(SPACES) * len(OBJECTS)
    unique = set()
    failures = []
    results = []
    for name, status, body, expected in cases:
        kind, why = usable.read_verdict(status, body)
        results.append((kind,why))
        cause = usable.classify(status, " ".join(usable.evidence(body)[0]), found=usable.codes(body), document=body)
        assert (cause in usable.FATAL) == (expected != "not-red"), (name, cause, expected)
        unique.add(json.dumps([status,body], sort_keys=True))
        if not (kind in ("limited", "unconfirmed") if expected == "not-red" else kind == expected):
            failures.append((name, kind, expected))
    assert not failures, (len(failures), failures[:5])
    for start, end in groups:
        assert len(set(results[start:end])) == 1, (cases[start][0],start,results[start:end])
    return {"cases":cases, "groups":groups, "moved":moved, "positives":positives, "mutations":mutations, "inverses":inverses, "distinct":len(unique)}


if __name__ == "__main__":
    from pathlib import Path
    result = generate(json.loads(Path(__file__).with_name("verdicts.json").read_text()))
    print({k:v for k,v in result.items() if k not in ("cases","groups")})
