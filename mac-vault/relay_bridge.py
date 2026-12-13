"""Manual relay tests only. The isolated engine never handles credentials or transport."""
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys

from v5_state import now, relay, testable

ROOT = Path(__file__).resolve().parent / "relay_engine"
POLICY = """(version 1)(allow default)(deny network*)(deny file-write*)
(deny file-read-data (subpath "/Users"))
(allow file-read-data (subpath (param "ENGINE")) (subpath (param "LIB")))"""
TREE = "a55df8083fab34559ca777f89f342f45f3e2a4b85d0eaf03f5e4595e3dc131e0"


def replay(**data):
    files = sorted(ROOT.rglob("*"))
    if ROOT.is_symlink() or any(f.is_symlink() for f in files):
        raise ValueError
    digests = [(str(f.relative_to(ROOT)), sha256(f.read_bytes()).hexdigest()) for f in files if f.is_file()]
    if sha256(json.dumps(digests).encode()).hexdigest() != TREE:
        raise ValueError
    proc = subprocess.run(
        ["/usr/bin/sandbox-exec", "-D", "ENGINE=" + str(ROOT),
         "-D", "LIB=" + str(Path(sys.base_prefix).resolve()), "-p", POLICY,
         str(Path(sys.executable).resolve()), "-I", "-B", "-S", str(ROOT / "quick.py")],
        cwd="/", env={"PATH": "/usr/bin:/bin"}, capture_output=True, check=True,
        input=json.dumps(data).encode(), timeout=5)
    return json.loads(proc.stdout)


def identify(row, call, model, safe, complete):
    if (not testable(row) or not relay(row) or getattr(call, "scheduled", False)
            or not model or model not in row["models"] or not safe(model)):
        raise ValueError
    evidence = []
    out = dict(model=model, engine="Veridrop ef4c075", checked_at=now(), evidence=evidence,
               first_ms=None, latency_ms=0)

    def finish(verdict, summary):
        if not evidence:
            evidence.append(summary)
        out.update(verdict=verdict, summary=summary)
        row["fingerprints"] = [p for p in row.get("fingerprints", []) if p["model"] != model] + [out]
        call.identity = out

    try:
        prompts = replay(model=model)
        if not (isinstance(prompts, list) and len(prompts) == 2 and
                all(isinstance(x, str) and 0 < len(x) < 300 and safe(x) for x in prompts)):
            raise ValueError
        samples = []
        for i, prompt in enumerate(prompts):
            call.stream = i == 0
            call.guard.first_ms = None
            call.shape = None
            answer = complete(call, model, prompt, 60 if not i else 64 if "claude" in model.lower() else 40, safe)
            out["latency_ms"] += answer["latency_ms"]
            if not i:
                out["first_ms"] = call.guard.first_ms
            code = out["status"] = call.status[-1]
            if getattr(call, "accepted", False) and not answer["ok"]:
                return finish("insufficient", "Veridrop · 回答为空或字段不完整，未判定")
            if not answer["ok"] or not answer["reply"].strip():
                detail = "连接或流中断" if not code else "无完整回答" if code == 200 else "HTTP %d" % code
                return finish("unavailable", "Veridrop · 第 %d 次调用 · %s" % (i+1, detail))
            if answer["finish"] not in ("stop", "end_turn", "stop_sequence") or not answer["model_reported"]:
                return finish("insufficient", "Veridrop · 输出截断或缺少型号，未判定")
            sample = {"id": answer["model_reported"]}
            if i:
                sample.update(text=answer["reply"][:1024], shape=call.shape)
            samples.append(sample)
        result = replay(model=model, samples=samples)
        evidence.append("Veridrop 快测 · %d/100 · %s" % (result["score"], "、".join(
            "%s %d" % (label, score) for label, score, _ in result["checks"])))
        evidence.append("请求 %s · 两次回报 %s" % (model, " / ".join(s["id"] for s in samples)))
        if result["supplement"] is not None:
            evidence.append("claude-detector · 推理题" + ("通过" if result["supplement"] else "未通过"))
        evidence.append("仅核对短探针；型号可被改写，未验证长上下文或思维签名。")
        if result["brands"] and result["checks"][-1][2] == "fail":
            evidence.append("身份回答出现其他品牌：" + "、".join(result["brands"][:3]))
            return finish("swapped", "Veridrop · 身份冲突，提及 " + result["brands"][0])
        if not all(result["matches"]):
            if not any(result["matches"]) and result["same"]:
                out["candidate"] = samples[0]["id"]
                return finish("downgraded", "两次回报 " + out["candidate"] + "，疑似换型或降级")
            return finish("suspect", "Veridrop · 两次型号回报与请求不一致")
        if result["verdict"] != "passed" or any(s != "pass" for _, _, s in result["checks"]):
            return finish("insufficient", "Veridrop · " + result["checks"][-1][0] + "未通过")
        if result["supplement"] is False:
            return finish("insufficient", "型号吻合，claude-detector 推理题未通过")
        return finish("match", "Veridrop %d 分 · " % result["score"] +
                      ("型号与身份吻合" if result["supplement"] is None else "型号吻合，推理题通过"))
    except (ValueError, OSError, subprocess.SubprocessError, KeyError, TypeError):
        return finish("insufficient", "本机检测引擎异常，未判定")
