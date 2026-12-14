"""Generate the phone's compiled copy of the Mac rule data. No resource lookup or fallback dictionary."""
import json
import sys
from pathlib import Path

base = Path(__file__).resolve().parents[1]
target = base.parent / "ios-vault/Vault/Core/Logic.swift"
source = target.read_text()
start = source.index('    static let rawRules = #')
end = source.index('\n', start)
contents = json.dumps(json.loads((base / 'verdict_rules.json').read_text()), ensure_ascii=False, separators=(',', ':'))
updated = source[:start] + '    static let rawRules = ##"' + contents + '"##' + source[end:]
if '--check' in sys.argv:
    if source != updated:
        raise SystemExit("Run python3 mac-vault/tests/sync_verdicts.py")
else:
    target.write_text(updated)
