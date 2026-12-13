"""Local adaptation 2026-12-13. Offline replay adapter. No key, URL, headers, HTTP library or cache."""
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parent
sys.path.append(str(ROOT))
from relay_detector.core.models import ExecutionConfig
from relay_detector.core.scorer import compute_total, effective_verdict
from relay_detector.protocols.anthropic.detectors.consistency import ConsistencyDetector
from relay_detector.protocols.anthropic.detectors.identity import IdentityDetector
from relay_detector.protocols.openai.detectors.model_consistency import ModelConsistencyDetector
from relay_detector.protocols.gemini.detectors.model_info import ModelInfoDetector
from relay_detector.protocols.gemini.detectors.protocol import ProtocolDetector


def alias(name):
    # Remove provider namespace and dated snapshots, never tier or version.
    return re.sub(r"-\d{4}-?\d\d-?\d\d$", "", name.casefold().rsplit("/", 1)[-1])


class Replay:
    def __init__(self, sample):
        self.sample = sample
        self.prompt = None

    async def messages_create(self, **request):
        assert self.prompt is None
        self.prompt = request["messages"][0]["content"]
        response = dict(model=alias(self.sample["id"]),
                        content=[dict(type="text", text=self.sample.get("text", ""))])
        return request, response, {}, 0

    chat_completions_create = messages_create


def run(cls, model, sample):
    client = Replay(sample)
    detector = cls()
    detector.config = ExecutionConfig()
    task = detector.run(client, model)
    try:
        task.send(None)  # Entirely synchronous; no event loop or sockets.
    except StopIteration as done:
        result = done.value
        if result.status in ("pass", "fail") and client.prompt:
            return client.prompt, result
    raise ValueError("unexpected detector state")


def reasoning(text):
    # Execute the MIT probe itself, synchronously against memory instead of its HTTP wrapper.
    src = (ROOT / "reasoning.js").read_text().replace("async run(", "run(").replace("await auditedCall", "auditedCall")
    shim = """
    ObjC.import("Foundation");
    const input = JSON.parse(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(
        $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile, $.NSUTF8StringEncoding)));
    let prompt;
    function auditedCall(ctx, body) {
        prompt = body.messages[0].content;
        return {res:{ok:true}, data:input};
    }
    function extractText(data) { return data; }
    const result = reasoningFingerprint.run({model:"replay"});
    JSON.stringify([prompt,result.passed])
    """
    p = subprocess.run(["/usr/bin/osascript", "-l", "JavaScript", "-e", src + shim],
                       input=json.dumps(text).encode(), capture_output=True, timeout=3, check=True)
    return json.loads(p.stdout)


def evaluate(data):
    model = alias(data["model"])
    claude = model.startswith("claude")
    detector = ConsistencyDetector if claude else ModelInfoDetector if model.startswith("gemini") else ModelConsistencyDetector
    first, second = data.get("samples", [{"id": model}, {"id": model}])
    one, consistency = run(detector, model, first)
    results = [consistency]
    if claude:
        two, identity = run(IdentityDetector, model, second)
        results.append(identity)
        supplement = None
    else:
        two, supplement = reasoning(second.get("text", ""))
        if second.get("shape") is not None:
            shape = ProtocolDetector()
            shape.observe({"model": model}, second["shape"], {}, 0)
            results.append(shape.finalize())
    if "samples" not in data:
        return [one, two]
    # Reuse the same quick model check on the independent second reply.
    _, echo = run(detector, model, second)
    score = compute_total(results)
    return dict(score=round(score), verdict=effective_verdict(score, results),
                brands=identity.details["detected_non_anthropic_brands"] if claude else [],
                checks=[[r.display_name, round(r.score), r.status] for r in results],
                matches=[consistency.details["model_match"], echo.details["model_match"]],
                same=alias(first["id"]) == alias(second["id"]), supplement=supplement)


if __name__ == "__main__":
    print(json.dumps(evaluate(json.load(sys.stdin)), ensure_ascii=False))
