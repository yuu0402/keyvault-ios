#!/usr/bin/env python3
"""One isolated command for v1/live, v2 synthetic, sync and v5 regressions."""
import os
from pathlib import Path
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
env = dict(os.environ, PYTHONPATH=str(root), PYTHONDONTWRITEBYTECODE="1")
failed = False
for suite in (["-m", "unittest", "discover", "-s", "tests", "-v"], ["v2/test_core.py"], ["v2-sync/test_sync.py"]):
    print(sys.executable, "-B", *suite, flush=True)
    failed |= subprocess.run([sys.executable, "-B", *suite], cwd=root, env=env).returncode != 0
sys.exit(int(failed))
