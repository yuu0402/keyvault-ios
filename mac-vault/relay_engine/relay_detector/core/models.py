"""Local adaptation 2026-12-13: stdlib Quick subset — see DESIGN.md §4.2."""

from __future__ import annotations

from datetime import datetime
from enum import Enum
from typing import Any, Literal

from dataclasses import dataclass


class Mode(str, Enum):
    QUICK = "quick"
    STANDARD = "standard"
    FULL = "full"


DetectorStatus = Literal["pass", "fail", "skip", "error"]
Verdict = Literal["passed", "marginal", "failed"]


@dataclass
class ExecutionConfig:
    mode: Mode = Mode.QUICK


@dataclass
class DetectorResult:
    name: str
    display_name: str
    status: DetectorStatus
    score: float
    weight: float
    details: dict[str, Any]
    duration_ms: int | None = None
    error: str | None = None
