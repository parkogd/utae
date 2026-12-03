"""全链路离线 Mock E2E 测试：验证 6 步流水线、JSONL 进度流纯净度与产物 Schema 合规性。"""

from __future__ import annotations

import io
import json
from pathlib import Path

import pytest

from core.aligner import WhisperWord
from core.lyrics_fetcher import FetchedLyrics
from core.models import (
    DeepSeekConfig,
    EngineConfig,
    JobSpec,
    LineItem,
    LyricsConfig,
    SongData,
    TTSConfig,
    TokenItem,
    VocabItem,
)
from core.progress import ProgressReporter
from core.separator import SeparationResult
from main import run_batch_jobs
from tests.conftest import write_sine_wav


class _MockSeparator:
    def __init__(self) -> None:
        self.unloaded = False

    def separate(self, input_audio, output_dir, **kwargs):
        out = Path(output_dir)
        out.mkdir(parents=True, exist_ok=True)
        v = out / "vocals.opus"
        i = out / "instrumental.opus"
        v.write_bytes(b"OggS-mock-vocals")
        i.write_bytes(b"OggS-mock-inst")
        if cb := kwargs.get("on_progress"):
            cb(1.0, "Mock 分离完成")
        return SeparationResult(
            vocals_opus=v,
            instrumental_opus=i,
            vocals_wav_for_whisper=None,
            duration_ms=4000,
        )

    def unload(self) -> None:
        self.unloaded = True


class _MockAligner:
    def __init__(self) -> None:
        self.unloaded = False

    def transcribe_vocals(self, vocals_audio, **kwargs):
        return [
            WhisperWord(text="しずむように", start_ms=500, end_ms=2000),
            WhisperWord(text="とけてゆくように", start_ms=2100, end_ms=3800),
        ]

    def unload(self) -> None:
        self.unloaded = True


@pytest.mark.asyncio
async def test_full_pipeline_offline_e2e(tmp_path: Path, monkeypatch) -> None:
    audio_file = write_sine_wav(tmp_path / "song.wav", duration_sec=4.0)
    data_dir = tmp_path / "Utae_Data"

    mock_sep = _MockSeparator()
    mock_aligner = _MockAligner()

    monkeypatch.setattr("main.DemucsSeparator", lambda *a, **kw: mock_sep)
    monkeypatch.setattr("main.VocalAligner", lambda *a, **kw: mock_aligner)

    async def fake_llm(drafts, **kwargs):
        lines = [
            LineItem(
                id=drafts[0].id,
                start_ms=drafts[0].start_ms,
                end_ms=drafts[0].end_ms,
                original=drafts[0].original,
                translation_natural="如同沉沦一般",
                translation_literal="像沉下去一样",
                grammar_notes=["〜ように：比喻"],
                tts_file=f"tts/{drafts[0].id}.opus",
                tokens=[
                    TokenItem(
                        surface="沈む",
                        reading="しずむ",
                        romaji="shizumu",
                        start_ms=drafts[0].start_ms,
                        end_ms=drafts[0].end_ms,
                        vocab_id="v_001",
                        is_ateji=False,
                        rhythm_tags=[],
                    )
                ],
            )
        ]
        vocab = {
            "v_001": VocabItem(
                lemma="沈む",
                reading="しずむ",
                pos="动词",
                meaning_in_context="沉沦",
                tts_file="tts/v_001.opus",
            )
        }
        return lines, vocab

    async def fake_tts(lines, vocab, tts_dir, config, **kwargs):
        out = Path(tts_dir)
        out.mkdir(parents=True, exist_ok=True)
        for vid in vocab:
            (out / f"{vid}.opus").write_bytes(b"OggS-v")
        for ln in lines:
            (out / f"{ln.id}.opus").write_bytes(b"OggS-l")
        return {"total": len(vocab) + len(lines), "succeeded": len(vocab) + len(lines), "failed": 0}

    monkeypatch.setattr("main.analyze_lyrics_with_llm", fake_llm)
    monkeypatch.setattr("main.generate_tts_assets", fake_tts)

    buf = io.StringIO()
    reporter = ProgressReporter(stream=buf)
    cfg = EngineConfig(
        deepseek=DeepSeekConfig(api_key="sk-mock"),
        tts=TTSConfig(enabled=True),
    )
    job = JobSpec(
        job_id="job-e2e-1",
        audio_path=str(audio_file),
        title="夜に駆ける",
        artist="YOASOBI",
        lyrics_text="[00:00.50]沈むように",
        song_id="song_test_001",
    )

    failures = await run_batch_jobs([job], data_dir=data_dir, config=cfg, reporter=reporter)
    assert failures == 0
    assert mock_sep.unloaded is True
    assert mock_aligner.unloaded is True

    # 校验 stdout 每一行均为合法 JSONL 且进度单调到达 1.0
    raw_lines = [ln for ln in buf.getvalue().splitlines() if ln.strip()]
    assert len(raw_lines) >= 5
    events = [json.loads(ln) for ln in raw_lines]
    progresses = [e["progress"] for e in events]
    assert progresses == sorted(progresses)
    assert events[-1]["stage"] == "completed"
    assert events[-1]["progress"] == 1.0
    assert events[-1]["song_id"] == "song_test_001"

    # 校验最终磁盘产物与 Schema
    song_dir = data_dir / "songs" / "song_test_001"
    assert (song_dir / "vocals.opus").is_file()
    assert (song_dir / "instrumental.opus").is_file()
    assert (song_dir / "cover.jpg").is_file()
    assert (song_dir / "tts" / "v_001.opus").is_file()
    assert (song_dir / "tts" / "l_001.opus").is_file()
    song_data = SongData.model_validate_json((song_dir / "song_data.json").read_text(encoding="utf-8"))
    assert song_data.meta.title == "夜に駆ける"
    assert song_data.meta.lyrics_source == "manual"
    assert len(song_data.lines) == 1


@pytest.mark.asyncio
async def test_pipeline_blocks_lyrics_missing_without_running_gpu(tmp_path: Path, monkeypatch) -> None:
    """全部词源未命中且默认关闭 allow_whisper_fallback 时，输出 lyrics_missing 并返回退出码 2，且不调用 Demucs/Whisper。"""
    audio_file = write_sine_wav(tmp_path / "rare.wav", duration_sec=3.0)
    data_dir = tmp_path / "Utae_Data"

    sep_called = False
    align_called = False

    class _GuardSeparator(_MockSeparator):
        def separate(self, input_audio, output_dir, **kwargs):
            nonlocal sep_called
            sep_called = True
            return super().separate(input_audio, output_dir, **kwargs)

    class _GuardAligner(_MockAligner):
        def transcribe_vocals(self, vocals_audio, **kwargs):
            nonlocal align_called
            align_called = True
            return super().transcribe_vocals(vocals_audio, **kwargs)

    mock_sep = _GuardSeparator()
    mock_aligner = _GuardAligner()
    monkeypatch.setattr("main.DemucsSeparator", lambda *a, **kw: mock_sep)
    monkeypatch.setattr("main.VocalAligner", lambda *a, **kw: mock_aligner)

    async def fake_resolve_empty(**kwargs):
        return FetchedLyrics(lines=[], source="whisper_only", lyrics_source="whisper_fallback", title="未知冷门曲")

    monkeypatch.setattr("main.resolve_lyrics", fake_resolve_empty)

    buf = io.StringIO()
    reporter = ProgressReporter(stream=buf)
    cfg = EngineConfig(deepseek=DeepSeekConfig(api_key="sk-mock"), lyrics=LyricsConfig(allow_whisper_fallback=False))
    job = JobSpec(job_id="job-miss-1", audio_path=str(audio_file), title="未知冷门曲")

    exit_code = await run_batch_jobs([job], data_dir=data_dir, config=cfg, reporter=reporter)
    assert exit_code == 2
    assert sep_called is False
    assert align_called is False
    assert mock_sep.unloaded is True
    assert mock_aligner.unloaded is True

    events = [json.loads(ln) for ln in buf.getvalue().splitlines() if ln.strip()]
    assert events[-1]["stage"] == "lyrics_missing"
    assert events[-1]["job_id"] == "job-miss-1"
    assert events[-1]["progress"] == 1.0


@pytest.mark.asyncio
async def test_pipeline_batch_continues_after_single_lyrics_missing_and_supports_fallback(
    tmp_path: Path, monkeypatch
) -> None:
    """批量队列中首曲触发 lyrics_missing 不中断后续任务，且显式开启 allow_whisper_fallback 时记录 whisper_fallback。"""
    audio1 = write_sine_wav(tmp_path / "song1.wav", duration_sec=3.0)
    audio2 = write_sine_wav(tmp_path / "song2.wav", duration_sec=3.0)
    data_dir = tmp_path / "Utae_Data"

    mock_sep = _MockSeparator()
    mock_aligner = _MockAligner()
    monkeypatch.setattr("main.DemucsSeparator", lambda *a, **kw: mock_sep)
    monkeypatch.setattr("main.VocalAligner", lambda *a, **kw: mock_aligner)

    async def fake_resolve_empty(**kwargs):
        return FetchedLyrics(lines=[], source="whisper_only", lyrics_source="whisper_fallback", title=kwargs.get("title", ""))

    async def fake_llm(drafts, **kwargs):
        lines = [
            LineItem(
                id=drafts[0].id,
                start_ms=drafts[0].start_ms,
                end_ms=drafts[0].end_ms,
                original=drafts[0].original,
                translation_natural="测试译文",
                translation_literal="测试直译",
                tts_file=f"tts/{drafts[0].id}.opus",
                tokens=[
                    TokenItem(
                        surface=drafts[0].original,
                        reading=drafts[0].original,
                        romaji="shizumu",
                        start_ms=drafts[0].start_ms,
                        end_ms=drafts[0].end_ms,
                    )
                ],
            )
        ]
        return lines, {}

    async def fake_tts(lines, vocab, tts_dir, config, **kwargs):
        out = Path(tts_dir)
        out.mkdir(parents=True, exist_ok=True)
        for ln in lines:
            (out / f"{ln.id}.opus").write_bytes(b"OggS-l")
        return {"total": len(lines), "succeeded": len(lines), "failed": 0}

    monkeypatch.setattr("main.resolve_lyrics", fake_resolve_empty)
    monkeypatch.setattr("main.analyze_lyrics_with_llm", fake_llm)
    monkeypatch.setattr("main.generate_tts_assets", fake_tts)

    buf = io.StringIO()
    reporter = ProgressReporter(stream=buf)
    cfg = EngineConfig(deepseek=DeepSeekConfig(api_key="sk-mock"), lyrics=LyricsConfig(allow_whisper_fallback=False))
    jobs = [
        JobSpec(job_id="batch-1", audio_path=str(audio1), title="无词曲A"),
        JobSpec(
            job_id="batch-2",
            audio_path=str(audio2),
            title="允许听写曲B",
            song_id="song_fallback_001",
            allow_whisper_fallback=True,
        ),
    ]

    exit_code = await run_batch_jobs(jobs, data_dir=data_dir, config=cfg, reporter=reporter)
    assert exit_code == 0  # 批量队列存在成功任务且无异常错误 -> 返回 0

    events = [json.loads(ln) for ln in buf.getvalue().splitlines() if ln.strip()]
    stages_by_job = {e["job_id"]: [x["stage"] for x in events if x["job_id"] == e["job_id"]] for e in events}
    assert "lyrics_missing" in stages_by_job["batch-1"]
    assert stages_by_job["batch-2"][-1] == "completed"

    song_data = SongData.model_validate_json(
        (data_dir / "songs" / "song_fallback_001" / "song_data.json").read_text(encoding="utf-8")
    )
    assert song_data.meta.lyrics_source == "whisper_fallback"
