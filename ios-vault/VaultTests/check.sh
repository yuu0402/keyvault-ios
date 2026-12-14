#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/../.."
v=ios-vault/VaultTests
out=$(mktemp -d)
core=(ios-vault/Vault/Core/{Models,Logic,Service,Local}.swift)
swiftc $core "$v/Checks.swift" -o "$out/checks"
PYTHONPATH=mac-vault:mac-vault/tests /usr/bin/python3 -B -c '
from test_v7 import Directory
from provider_directory import snapshot
from contextlib import redirect_stdout
import io,json
from v5_api import OnlineService, LocalService
from unittest.mock import patch
from vault import HttpError
case=Directory()
try:
    case.setUp()
    with redirect_stdout(io.StringIO()):
        snapshot(case.store, case.records, True)
    print(json.dumps(case.api.call("GET","/v2/overview",case.auth,{})))
    real = OnlineService(case.store, None, case.api.send, case.api.switch, case.api.reader)
    assert real.notifier is None and LocalService(case.store).notifier is None
    with patch("v5_api.threading.Thread") as thread:
        real.start()
        try:
            real.call("POST", "/v2/check-all",case.auth,{})
        except HttpError as e:
            assert e.status == 409
        else:
            raise AssertionError("batch route active")
        thread.assert_not_called()
        real.balance_scheduler = True
        real.start()
        thread.assert_called_once()
        assert thread.call_args.kwargs["name"] == "balance-watcher"
        thread.return_value.start.assert_called_once()
    case.api.send.assert_not_called()
finally:
    case.doCleanups()
' | "$out/checks"
swiftc $core "$v/Board.swift" "$v/Fixtures.swift" -o "$out/board"
"$out/board"
swiftc $core "$v/Review.swift" -o "$out/review"
swiftc $core "$v/Wall.swift" "$v/Fixtures.swift" -o "$out/wall"
swiftc $core "$v/LocalChecks.swift" -o "$out/local"
"$out/local"
"$out/wall"
"$out/review"
/usr/bin/python3 -B mac-vault/tests/sync_verdicts.py --check
swiftc $core "$v/VerdictChecks.swift" -o "$out/verdicts"
PYTHONPATH=mac-vault:mac-vault/tests /usr/bin/python3 -B mac-vault/tests/wire_verdicts.py | "$out/verdicts" mac-vault/tests/verdicts.json
swiftc $core "$v/Count.swift" -o "$out/count"
[[ "$(printf '[]' | "$out/count")" == '[]' ]]
echo "All Swift logic checks passed."
