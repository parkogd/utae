"""JSONL 进度流输出与 stderr 日志隔离。

SPEC 4.1 规定：stdout 严格仅用于逐行输出 JSONL 进度事件供 Flutter 客户端解析，
所有诊断日志统一写入 stderr。
"""

from __future__ import annotations

import logging
import sys
import threading
from typing import TextIO

from core.models import LyricsCandidate, ProgressEvent


def setup_logging(verbose: bool = False) -> None:
    """配置标准 logging 全部输出至 stderr，避免污染 stdout JSONL 流。"""
    level = logging.DEBUG if verbose else logging.INFO
    handler = logging.StreamHandler(sys.stderr)
    handler.setFormatter(
        logging.Formatter("[%(asctime)s] [%(levelname)s] %(name)s: %(message)s", "%H:%M:%S")
    )
    root = logging.getLogger()
    root.handlers.clear()
    root.addHandler(handler)
    root.setLevel(level)


class ProgressReporter:
    """线程安全的 JSONL 进度上报器。"""

    def __init__(self, stream: TextIO | None = None) -> None:
        self._stream = stream or sys.stdout
        self._lock = threading.Lock()

    def emit(
        self,
        job_id: str,
        stage: str,
        progress: float,
        message: str,
        *,
        song_id: str | None = None,
        error: str | None = None,
        notes_may_be_stale: bool | None = None,
        lyrics_duration_mismatch: bool | None = None,
        lyrics_span_ms: int | None = None,
        audio_duration_ms: int | None = None,
        query: str | None = None,
        candidates: list[LyricsCandidate] | None = None,
        source_errors: dict[str, str] | None = None,
    ) -> ProgressEvent:
        """向 stdout 写入一行紧凑 JSON 并立即刷新。"""
        clamped = max(0.0, min(1.0, float(progress)))
        event = ProgressEvent(
            job_id=job_id,
            stage=stage,
            progress=round(clamped, 4),
            message=message,
            song_id=song_id,
            error=error,
            notes_may_be_stale=notes_may_be_stale,
            lyrics_duration_mismatch=lyrics_duration_mismatch,
            lyrics_span_ms=lyrics_span_ms,
            audio_duration_ms=audio_duration_ms,
            query=query,
            candidates=candidates,
            source_errors=source_errors,
        )
        line = event.model_dump_json(exclude_none=True)
        with self._lock:
            self._stream.write(line + "\n")
            self._stream.flush()
        return event
