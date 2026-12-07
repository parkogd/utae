"""M1.8 复核修复项专项测试：stdout 纯净、DEEPSEEK_* 隔离、TTS 回写、升级词条 TTS 不串台等。"""

from __future__ import annotations

import io
import json
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import httpx
import numpy as np
import pytest

import main as main_module
from core import audio_utils
from core.config import load_engine_config
from core.llm_analyzer import (
    _analyze_chunk,
    _is_response_format_unsupported_error,
    strip_think_and_fences,
)
from core.models import (
    DemucsConfig,
    DeepSeekConfig,
    EngineConfig,
    LineItem,
    TTSConfig,
    TokenItem,
    VocabItem,
    SongData,
    SongMeta,
)
from core.packager import package_song
from core.progress import ProgressReporter
from core.separator import LocalONNXDirectMLSeparator
from core.tts_generator import (
    LocalONNXTTSBackend,
    generate_tts_assets,
    sync_tts_file_fields,
)
from core.upgrader import collect_reusable_tts, upgrade_song_analysis

ENGINE_DIR = Path(__file__).resolve().parents[1]


# ---------------------------------------------------------------------------
# 1. stdout 绝对纯净
# ---------------------------------------------------------------------------


def test_main_redirects_third_party_prints_to_stderr(tmp_path, monkeypatch, capsys) -> None:
    """工具模式下第三方库的 print() 只能出现在 stderr，stdout 必须是纯 JSON。"""

    def _noisy_clean(data_dir):
        print("THIRD-PARTY-NOISE: downloading something...")
        return {"models_dir": str(data_dir), "freed_bytes": 0}

    monkeypatch.setattr(main_module, "clean_model_cache", _noisy_clean)
    rc = main_module.main(["--clean-models", "--data-dir", str(tmp_path / "d")])
    captured = capsys.readouterr()

    assert rc == 0
    assert "THIRD-PARTY-NOISE" not in captured.out
    assert "THIRD-PARTY-NOISE" in captured.err
    assert json.loads(captured.out)["freed_bytes"] == 0
    # main() 返回后 sys.stdout 必须恢复
    assert sys.stdout is not sys.stderr


def test_static_ffmpeg_download_logs_go_to_stderr(monkeypatch, capsys) -> None:
    """static_ffmpeg.add_paths() 首次下载时的 print / stdout.write 不得污染 stdout。"""
    state = {"added": False}

    def _fake_add_paths():
        print("Downloading https://example/ffmpeg.zip -> C:/x")
        sys.stdout.write("Download completed.\n")
        state["added"] = True

    monkeypatch.setitem(sys.modules, "static_ffmpeg", SimpleNamespace(add_paths=_fake_add_paths))

    def _fake_which(name, *a, **k):
        if not state["added"]:
            return None
        return f"C:/fake/{name}.exe"

    monkeypatch.setattr(audio_utils.shutil, "which", _fake_which)
    monkeypatch.setattr(audio_utils, "_CACHED_FFMPEG", None)

    ff, fp = audio_utils.resolve_ffmpeg_binaries("")
    captured = capsys.readouterr()
    assert ff.endswith("ffmpeg.exe") and fp.endswith("ffprobe.exe")
    assert captured.out == ""
    assert "Downloading" in captured.err
    audio_utils._CACHED_FFMPEG = None


def test_cli_native_fd_noise_is_redirected_to_stderr(tmp_path) -> None:
    """真实 CLI（argv=None 启用 OS 级 fd 隔离）：C 层直接写 fd 1 的杂讯只能落到 stderr。"""
    code = (
        "import os, sys;"
        "sys.path.insert(0, '.');"
        "import main;"
        "orig = main.clean_model_cache;"
        "main.clean_model_cache = lambda d: (os.write(1, b'NATIVE-NOISE\\n'), orig(d))[1];"
        "sys.argv = ['main.py', '--clean-models', '--data-dir', sys.argv[1]];"
        "sys.exit(main.main())"
    )
    proc = subprocess.run(
        [sys.executable, "-c", code, str(tmp_path / "d")],
        cwd=ENGINE_DIR,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=120,
    )
    assert proc.returncode == 0, proc.stderr
    assert "NATIVE-NOISE" not in proc.stdout
    assert "NATIVE-NOISE" in proc.stderr
    assert "existed" in json.loads(proc.stdout)

# ---------------------------------------------------------------------------
# 2. 统一失败事件与升级完成事件
# ---------------------------------------------------------------------------


def test_tool_commands_emit_jsonl_failed_event(tmp_path, capsys) -> None:
    rc = main_module.main(["--export", "no_such_song", "--data-dir", str(tmp_path / "d")])
    out_lines = [ln for ln in capsys.readouterr().out.splitlines() if ln.strip()]
    assert rc == 1
    event = json.loads(out_lines[-1])
    assert event["stage"] == "failed" and event["progress"] == 1.0 and event["error"]

    rc = main_module.main(["--upgrade-analysis", "ghost", "--data-dir", str(tmp_path / "d")])
    event = json.loads([ln for ln in capsys.readouterr().out.splitlines() if ln.strip()][-1])
    assert rc == 1 and event["stage"] == "failed"

    rc = main_module.main(["--import-utae", str(tmp_path / "nope.utae"), "--data-dir", str(tmp_path / "d")])
    event = json.loads([ln for ln in capsys.readouterr().out.splitlines() if ln.strip()][-1])
    assert rc == 1 and event["stage"] == "failed"

    rc = main_module.main(["--jobs", str(tmp_path / "missing_jobs.json"), "--data-dir", str(tmp_path / "d")])
    event = json.loads([ln for ln in capsys.readouterr().out.splitlines() if ln.strip()][-1])
    assert rc == 1 and event["stage"] == "failed" and event["job_id"] == "jobs"


def test_clean_models_error_emits_jsonl_failed_event(tmp_path, monkeypatch, capsys) -> None:
    def _boom(_d):
        raise PermissionError("disk locked")

    monkeypatch.setattr(main_module, "clean_model_cache", _boom)
    rc = main_module.main(["--clean-models", "--data-dir", str(tmp_path / "d")])
    event = json.loads([ln for ln in capsys.readouterr().out.splitlines() if ln.strip()][-1])
    assert rc == 1 and event["stage"] == "failed" and event["job_id"] == "clean_models"


# ---------------------------------------------------------------------------
# 3. DEEPSEEK_* 环境变量隔离
# ---------------------------------------------------------------------------

_LLM_ENV = [
    "UTAE_LLM_PROVIDER",
    "UTAE_LLM_API_KEY",
    "UTAE_LLM_BASE_URL",
    "UTAE_LLM_MODEL",
    "UTAE_LLM_MAX_TOKENS",
    "DEEPSEEK_API_KEY",
    "DEEPSEEK_BASE_URL",
    "DEEPSEEK_MODEL",
]


def _clean_env(monkeypatch) -> None:
    for k in _LLM_ENV:
        monkeypatch.delenv(k, raising=False)


def test_deepseek_env_never_leaks_to_other_providers(tmp_path, monkeypatch) -> None:
    _clean_env(monkeypatch)
    monkeypatch.setenv("UTAE_LLM_PROVIDER", "glm")
    monkeypatch.setenv("DEEPSEEK_API_KEY", "sk-deepseek-SECRET")
    monkeypatch.setenv("DEEPSEEK_BASE_URL", "https://api.deepseek.com")
    monkeypatch.setenv("DEEPSEEK_MODEL", "deepseek-reasoner")

    cfg = load_engine_config(data_dir=tmp_path, env_file=tmp_path / "none.env")
    assert cfg.deepseek.provider == "glm"
    assert cfg.deepseek.api_key == ""  # DeepSeek Key 严禁发往 GLM
    assert "bigmodel.cn" in cfg.deepseek.base_url
    assert cfg.deepseek.model == "glm-4-flash"

    # 通用 UTAE_LLM_* 对任何厂商生效
    monkeypatch.setenv("UTAE_LLM_API_KEY", "glm-key-1")
    cfg2 = load_engine_config(data_dir=tmp_path, env_file=tmp_path / "none.env")
    assert cfg2.deepseek.api_key == "glm-key-1"


def test_deepseek_env_still_works_for_deepseek_provider(tmp_path, monkeypatch) -> None:
    _clean_env(monkeypatch)
    monkeypatch.setenv("DEEPSEEK_API_KEY", "sk-ds-1")
    monkeypatch.setenv("DEEPSEEK_MODEL", "deepseek-reasoner")
    cfg = load_engine_config(data_dir=tmp_path, env_file=tmp_path / "none.env")
    assert cfg.deepseek.provider == "deepseek"
    assert cfg.deepseek.api_key == "sk-ds-1"
    assert cfg.deepseek.model == "deepseek-reasoner"


def test_deepseek_env_ignored_when_config_json_selects_glm(tmp_path, monkeypatch) -> None:
    _clean_env(monkeypatch)
    monkeypatch.setenv("DEEPSEEK_API_KEY", "sk-ds-LEAK")
    (tmp_path / "config.json").write_text(
        json.dumps({"deepseek": {"provider": "glm", "api_key": ""}}), encoding="utf-8"
    )
    cfg = load_engine_config(data_dir=tmp_path, env_file=tmp_path / "none.env")
    assert cfg.deepseek.provider == "glm"
    assert cfg.deepseek.api_key == ""


def test_unknown_llm_provider_raises_clear_error(tmp_path, monkeypatch) -> None:
    _clean_env(monkeypatch)
    monkeypatch.setenv("UTAE_LLM_PROVIDER", "zhipu")
    with pytest.raises(ValueError, match="UTAE_LLM_PROVIDER"):
        load_engine_config(data_dir=tmp_path, env_file=tmp_path / "none.env")


def test_per_provider_max_tokens_and_override(tmp_path, monkeypatch) -> None:
    _clean_env(monkeypatch)
    assert DeepSeekConfig(provider="glm").effective_max_tokens == 4095
    assert DeepSeekConfig(provider="kimi").effective_max_tokens < 8192
    assert DeepSeekConfig(provider="deepseek").effective_max_tokens == 8192
    assert DeepSeekConfig(provider="glm", max_tokens=2000).effective_max_tokens == 2000

    monkeypatch.setenv("UTAE_LLM_MAX_TOKENS", "1234")
    cfg = load_engine_config(data_dir=tmp_path, env_file=tmp_path / "none.env")
    assert cfg.deepseek.effective_max_tokens == 1234


# ---------------------------------------------------------------------------
# 4. response_format 降级判定 / 重试计数 / strip_think
# ---------------------------------------------------------------------------


class _HTTPErr(Exception):
    def __init__(self, status_code: int, msg: str) -> None:
        super().__init__(msg)
        self.status_code = status_code


def test_response_format_downgrade_is_strict() -> None:
    assert _is_response_format_unsupported_error(_HTTPErr(400, "response_format is not supported"))
    assert _is_response_format_unsupported_error(_HTTPErr(400, "'json_object' unavailable"))
    # 非 400、或 400 但与 response_format 无关，一律不降级
    assert not _is_response_format_unsupported_error(_HTTPErr(401, "response_format"))
    assert not _is_response_format_unsupported_error(_HTTPErr(400, "max_tokens must be <= 4095"))
    assert not _is_response_format_unsupported_error(_HTTPErr(400, "model not supported"))
    assert not _is_response_format_unsupported_error(ValueError("Expecting value"))


@pytest.mark.asyncio
async def test_downgrade_retry_does_not_consume_retry_budget() -> None:
    """max_retries=1 时：json 模式 400 降级后仍应获得 1 次正常请求机会。"""
    import asyncio

    from core.aligner import AlignedLineDraft

    calls: list[dict] = []
    ok_payload = json.dumps(
        {"lines": [{"id": "l_001", "translation_natural": "你好", "tokens": []}], "vocab": {}}
    )

    class _Completions:
        async def create(self, **kwargs):
            calls.append(kwargs)
            if "response_format" in kwargs:
                raise _HTTPErr(400, "Unsupported response_format json_object")
            return SimpleNamespace(
                choices=[SimpleNamespace(message=SimpleNamespace(content=ok_payload))]
            )

    client = SimpleNamespace(chat=SimpleNamespace(completions=_Completions()))
    chunk = [AlignedLineDraft(id="l_001", start_ms=0, end_ms=1000, original="こんにちは")]
    state = {"use_json_mode": True}
    res = await _analyze_chunk(
        client,  # type: ignore[arg-type]
        model="m",
        max_retries=1,
        provider_label="T",
        song_title="t",
        song_artist="a",
        chunk=chunk,
        semaphore=asyncio.Semaphore(1),
        state=state,
        max_tokens=4095,
    )
    assert res.lines[0].id == "l_001"
    assert len(calls) == 2 and "response_format" not in calls[1]
    assert calls[0]["max_tokens"] == 4095
    assert state["use_json_mode"] is False


def test_strip_think_tolerates_trailing_text_and_braces_in_think() -> None:
    raw = '<think>草稿 {"a": 1}</think>\n```json\n{"lines": [], "vocab": {}}\n```\n以上是结果'
    assert json.loads(strip_think_and_fences(raw)) == {"lines": [], "vocab": {}}
    raw2 = '前置说明 {"lines": [{"id": "l_1"}]} 后置说明 {不是json}'
    assert json.loads(strip_think_and_fences(raw2)) == {"lines": [{"id": "l_1"}]}


# ---------------------------------------------------------------------------
# 5. TTS：缺失回写空串 / 竞态预加载 / 报错信息
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_tts_missing_files_write_back_empty_string(tmp_path: Path) -> None:
    """local_onnx 缺模型被跳过时，tts_file 必须为 ""，不得指向不存在的文件。"""
    lines = [LineItem(id="l_001", start_ms=0, end_ms=1, original="夜", tts_file="tts/l_001.opus")]
    vocab = {"v_001": VocabItem(lemma="夜", reading="よる", tts_file="tts/v_001.opus")}
    cfg = TTSConfig(provider="local_onnx", enabled=True)

    stats = await generate_tts_assets(lines, vocab, tmp_path / "tts", cfg, data_dir=tmp_path)
    assert stats["failed"] == 2
    assert lines[0].tts_file == "" and vocab["v_001"].tts_file == ""


@pytest.mark.asyncio
async def test_tts_partial_failure_only_blanks_missing(tmp_path: Path) -> None:
    from tests.conftest import write_sine_wav

    wav = write_sine_wav(tmp_path / "v.wav", duration_sec=0.3, sample_rate=22050)

    async def _synth(text, voice, rate, out_path: Path):
        if text == "BAD":
            raise RuntimeError("boom")
        out_path.write_bytes(wav.read_bytes())

    lines = [
        LineItem(id="l_001", start_ms=0, end_ms=1, original="OK"),
        LineItem(id="l_002", start_ms=1, end_ms=2, original="BAD"),
    ]
    cfg = TTSConfig(provider="edge_tts", enabled=True)
    await generate_tts_assets(lines, {}, tmp_path / "tts", cfg, synthesize_fn=_synth)
    assert lines[0].tts_file == "tts/l_001.opus"
    assert lines[1].tts_file == ""


@pytest.mark.asyncio
async def test_tts_disabled_blanks_stale_references(tmp_path: Path) -> None:
    lines = [LineItem(id="l_001", start_ms=0, end_ms=1, original="夜", tts_file="tts/l_001.opus")]
    await generate_tts_assets(lines, {}, tmp_path / "tts", TTSConfig(enabled=False))
    assert lines[0].tts_file == ""


def test_local_onnx_error_message_has_real_path_and_model_hint(tmp_path: Path) -> None:
    backend = LocalONNXTTSBackend(TTSConfig(provider="local_onnx"), data_dir=tmp_path)
    sys.modules.setdefault("sherpa_onnx", SimpleNamespace())
    try:
        with pytest.raises(FileNotFoundError) as ei:
            backend._load_model_locked()
    finally:
        if isinstance(sys.modules.get("sherpa_onnx"), SimpleNamespace):
            del sys.modules["sherpa_onnx"]
    msg = str(ei.value)
    assert "{data_dir}" not in msg
    assert str(tmp_path) in msg
    assert "sherpa-onnx" in msg and "VITS" in msg


@pytest.mark.asyncio
async def test_local_onnx_preloaded_once_before_concurrent_synthesis(tmp_path: Path, monkeypatch) -> None:
    from tests.conftest import write_sine_wav

    wav = write_sine_wav(tmp_path / "v.wav", duration_sec=0.2, sample_rate=22050)
    backend = LocalONNXTTSBackend(TTSConfig(provider="local_onnx"), data_dir=tmp_path)
    events: list[str] = []

    monkeypatch.setattr(backend, "is_available", lambda: True)
    monkeypatch.setattr(backend, "preload", lambda: events.append("preload"))

    def _sync(text, speed, wav_path):
        events.append("synth")
        wav_path.write_bytes(wav.read_bytes())

    monkeypatch.setattr(backend, "_synthesize_sync", _sync)
    lines = [LineItem(id=f"l_{i:03d}", start_ms=0, end_ms=1, original=f"文{i}") for i in range(4)]
    await generate_tts_assets(
        lines, {}, tmp_path / "tts", TTSConfig(provider="local_onnx"), local_onnx_backend=backend, data_dir=tmp_path
    )
    assert events[0] == "preload" and events.count("preload") == 1
    assert events.count("synth") == 4


def test_sync_tts_file_fields_helper(tmp_path: Path) -> None:
    (tmp_path / "l_001.opus").write_bytes(b"x")
    (tmp_path / "l_002.opus").write_bytes(b"")  # 空文件视为缺失
    lines = [LineItem(id="l_001", start_ms=0, end_ms=1, original="a"), LineItem(id="l_002", start_ms=0, end_ms=1, original="b")]
    stats = sync_tts_file_fields(lines, {}, tmp_path)
    assert stats == {"present": 1, "missing": 1}
    assert lines[0].tts_file == "tts/l_001.opus" and lines[1].tts_file == ""


@pytest.mark.asyncio
async def test_tts_auto_fallback_works_even_when_first_clip_was_reused(tmp_path: Path) -> None:
    """升级复用场景下首个音频已存在磁盘时，auto 模式仍必须对后续缺失条目探测网络并回退 local_onnx。"""
    from tests.conftest import write_sine_wav

    sample_wav = write_sine_wav(tmp_path / "v.wav", duration_sec=0.3, sample_rate=22050)
    tts_dir = tmp_path / "tts"
    tts_dir.mkdir(parents=True)
    # 模拟 v_001.opus 已被复用存在于磁盘，而 l_001.opus 需要新合成
    (tts_dir / "v_001.opus").write_bytes(b"REUSED-OPUS")

    async def _failing_edge(text: str, voice: str, rate: str, out_path: Path) -> None:
        raise RuntimeError("offline")

    onnx_rendered: list[str] = []

    def _fake_onnx(text: str, speed: float, wav_path: Path) -> None:
        onnx_rendered.append(text)
        wav_path.write_bytes(sample_wav.read_bytes())

    cfg = TTSConfig(provider="auto", enabled=True)
    onnx_backend = LocalONNXTTSBackend(cfg, onnx_synth_fn=_fake_onnx)
    lines = [LineItem(id="l_001", start_ms=0, end_ms=1000, original="新しい歌詞")]
    vocab = {"v_001": VocabItem(lemma="夜", reading="よる")}

    stats = await generate_tts_assets(
        lines, vocab, tts_dir, cfg, synthesize_fn=_failing_edge, local_onnx_backend=onnx_backend
    )
    assert stats == {"total": 2, "succeeded": 2, "failed": 0}
    assert onnx_rendered == ["新しい歌詞"]
    assert (tts_dir / "v_001.opus").read_bytes() == b"REUSED-OPUS"
    assert lines[0].tts_file == "tts/l_001.opus"


# ---------------------------------------------------------------------------
# 6. upgrade-analysis 词条 TTS 不串台
# ---------------------------------------------------------------------------


def test_collect_reusable_tts_maps_by_lemma_reading_and_line_text(tmp_path: Path) -> None:
    old_tts = tmp_path / "old_tts"
    old_tts.mkdir()
    for name in ("l_001", "l_002", "v_001", "v_002"):
        (old_tts / f"{name}.opus").write_bytes(name.encode())

    old_lines = [
        LineItem(id="l_001", start_ms=0, end_ms=1, original="沈むように"),
        LineItem(id="l_002", start_ms=1, end_ms=2, original="溶けてゆく"),
    ]
    old_vocab = {
        "v_001": VocabItem(lemma="沈む", reading="しずむ"),
        "v_002": VocabItem(lemma="溶ける", reading="とける"),
    }
    # 新分析：词条重新编号，且 l_002 原文被修改
    new_lines = [
        LineItem(id="l_001", start_ms=0, end_ms=1, original="沈むように"),
        LineItem(id="l_002", start_ms=1, end_ms=2, original="溶けていく"),
    ]
    new_vocab = {
        "v_001": VocabItem(lemma="溶ける", reading="とける"),  # 原 v_002
        "v_002": VocabItem(lemma="夜", reading="よる"),  # 全新词条
        "v_003": VocabItem(lemma="沈む", reading="しずむ"),  # 原 v_001
    }
    dest = tmp_path / "dest"
    stats = collect_reusable_tts(
        old_tts, old_lines=old_lines, old_vocab=old_vocab, new_lines=new_lines, new_vocab=new_vocab, dest_dir=dest
    )
    assert stats == {"lines": 1, "vocab": 2, "tokens": 0}
    assert (dest / "l_001.opus").read_bytes() == b"l_001"
    assert not (dest / "l_002.opus").exists()  # 原文已变，必须重渲染
    assert (dest / "v_001.opus").read_bytes() == b"v_002"  # 按 (lemma, reading) 映射到新 id
    assert (dest / "v_003.opus").read_bytes() == b"v_001"
    assert not (dest / "v_002.opus").exists()  # 全新词条不得复用旧 v_002


@pytest.mark.asyncio
async def test_upgrade_analysis_does_not_mix_vocab_tts(tmp_path: Path) -> None:
    """集成：旧包 v_001=沈む；升级后 v_001 变成别的词，旧 v_001.opus 不得被带入，且残留文件被清理。"""
    from tests.conftest import write_sine_wav

    data_dir = tmp_path / "Utae_Data"
    wav = write_sine_wav(tmp_path / "x.wav", duration_sec=0.3, sample_rate=22050)
    orig_opus = tmp_path / "original.opus"
    orig_opus.write_bytes(b"OggS-single")
    old_tts = tmp_path / "old_tts"
    old_tts.mkdir()
    (old_tts / "v_001.opus").write_bytes(b"OLD-SHIZUMU")
    (old_tts / "v_099.opus").write_bytes(b"STALE-LEFTOVER")
    (old_tts / "l_001.opus").write_bytes(b"OLD-LINE")

    song = SongData(
        song_id="song_x",
        meta=SongMeta(title="t", duration_ms=1000, audio_mode="single", analysis_profile="local_nlp", audio_profile="lite_single"),
        lines=[LineItem(id="l_001", start_ms=0, end_ms=900, original="沈むように", tts_file="tts/l_001.opus")],
        vocab={"v_001": VocabItem(lemma="沈む", reading="しずむ", tts_file="tts/v_001.opus")},
    )
    package_song(data_dir=data_dir, song_data=song, original_opus=orig_opus, tts_dir=old_tts)

    class _NewAnalyzer:
        uses_gpu_vram = False

        async def analyze(self, drafts, **kwargs):
            d = drafts[0]
            line = LineItem(
                id=d.id, start_ms=d.start_ms, end_ms=d.end_ms, original=d.original,
                tokens=[TokenItem(surface="夜", reading="よる", start_ms=0, end_ms=10, vocab_id="v_001")],
            )
            return [line], {"v_001": VocabItem(lemma="夜", reading="よる")}

        def unload(self):
            pass

    synthesized: list[str] = []

    async def _synth(text, voice, rate, out_path: Path):
        synthesized.append(text)
        out_path.write_bytes(wav.read_bytes())

    import core.upgrader as upgrader_mod

    real_generate = upgrader_mod.generate_tts_assets

    async def _gen(*args, **kwargs):
        kwargs["synthesize_fn"] = _synth
        return await real_generate(*args, **kwargs)

    upgrader_mod.generate_tts_assets = _gen  # type: ignore[assignment]
    try:
        cfg = EngineConfig(
            audio_profile="local_cuda", analysis_profile="cloud_llm", tts=TTSConfig(provider="edge_tts", enabled=True)
        )
        out_dir = await upgrade_song_analysis(
            "song_x", data_dir=data_dir, config=cfg, analyzer=_NewAnalyzer(),
            reporter=ProgressReporter(stream=io.StringIO()),
        )
    finally:
        upgrader_mod.generate_tts_assets = real_generate  # type: ignore[assignment]

    assert "よる" in synthesized  # 新词条 v_001 被重新渲染
    assert (out_dir / "tts" / "v_001.opus").read_bytes() != b"OLD-SHIZUMU"
    assert not (out_dir / "tts" / "v_099.opus").exists()  # 残留无效文件被清理
    assert (out_dir / "tts" / "l_001.opus").read_bytes() == b"OLD-LINE"  # 原文未变句子音频复用
    after = SongData.model_validate_json((out_dir / "song_data.json").read_text(encoding="utf-8"))
    assert after.vocab["v_001"].tts_file == "tts/v_001.opus"


@pytest.mark.asyncio
async def test_upgrade_completed_event_carries_notes_may_be_stale(tmp_path: Path) -> None:
    data_dir = tmp_path / "Utae_Data"
    orig = tmp_path / "o.opus"
    orig.write_bytes(b"OggS")
    song = SongData(
        song_id="s1",
        meta=SongMeta(title="t", duration_ms=1000, audio_mode="single", audio_profile="lite_single", analysis_profile="local_nlp"),
        lines=[LineItem(id="l_001", start_ms=0, end_ms=900, original="あ")],
    )
    package_song(data_dir=data_dir, song_data=song, original_opus=orig)

    class _A:
        uses_gpu_vram = False

        async def analyze(self, drafts, **kw):
            d = drafts[0]
            return [LineItem(id=d.id, start_ms=d.start_ms, end_ms=d.end_ms, original=d.original)], {}

        def unload(self):
            pass

    buf = io.StringIO()
    cfg = EngineConfig(analysis_profile="cloud_llm", tts=TTSConfig(enabled=False))
    await upgrade_song_analysis("s1", data_dir=data_dir, config=cfg, analyzer=_A(), reporter=ProgressReporter(stream=buf))
    events = [json.loads(ln) for ln in buf.getvalue().splitlines() if ln.strip()]
    assert events[-1]["stage"] == "completed" and events[-1]["notes_may_be_stale"] is True


# ---------------------------------------------------------------------------
# 7. DirectML：禁止静默回退 / 契约校验 / chunk - vocals
# ---------------------------------------------------------------------------


def _make_dml_sep(tmp_path: Path, session) -> LocalONNXDirectMLSeparator:
    data_dir = tmp_path / "d"
    onnx_dir = data_dir / "models" / "onnx"
    onnx_dir.mkdir(parents=True)
    (onnx_dir / "htdemucs_mock.onnx").write_bytes(b"x")
    return LocalONNXDirectMLSeparator(
        DemucsConfig(), data_dir=data_dir, chunk_samples=44100, session_factory=lambda p, prov: session
    )


def test_directml_rejects_multi_input_models(tmp_path: Path) -> None:
    session = SimpleNamespace(
        get_inputs=lambda: [
            SimpleNamespace(name="mix", shape=[1, 2, 343980]),
            SimpleNamespace(name="spec", shape=[1, 4, 2048, 336]),
        ]
    )
    sep = _make_dml_sep(tmp_path, session)
    with pytest.raises(RuntimeError, match="单波形输入"):
        sep._ensure_loaded()
    assert sep._session is None


def test_directml_fixed_length_model_aligns_chunk_size(tmp_path: Path) -> None:
    session = SimpleNamespace(get_inputs=lambda: [SimpleNamespace(name="x", shape=[1, 2, 22050])])
    sep = _make_dml_sep(tmp_path, session)
    sep._ensure_loaded()
    assert sep._chunk_samples == 22050


def test_directml_rejects_bad_shape(tmp_path: Path) -> None:
    session = SimpleNamespace(get_inputs=lambda: [SimpleNamespace(name="x", shape=[1, 1, "N"])])
    sep = _make_dml_sep(tmp_path, session)
    with pytest.raises(RuntimeError, match="声道"):
        sep._ensure_loaded()


def test_directml_instrumental_is_chunk_minus_vocals_even_for_6_stems(tmp_path: Path) -> None:
    class _Sess:
        def get_inputs(self):
            return [SimpleNamespace(name="input", shape=None)]

        def run(self, _o, feeds):
            x = feeds["input"]
            # 6 轨（drums,bass,other,vocals,guitar,piano）：各轨 0.1x，vocals 0.4x
            out = np.stack([x * 0.1, x * 0.1, x * 0.1, x * 0.4, x * 0.15, x * 0.15], axis=1)
            return [out.astype(np.float32)]

    sep = _make_dml_sep(tmp_path, _Sess())
    sep._ensure_loaded()
    chunk = np.random.default_rng(0).standard_normal((2, 1000)).astype(np.float32)
    v, i = sep._run_chunk(chunk)
    np.testing.assert_allclose(v + i, chunk, atol=1e-5)  # 相位对齐且不丢吉他/钢琴
    np.testing.assert_allclose(v, chunk * 0.4, atol=1e-5)


def test_directml_refuses_silent_cpu_fallback(tmp_path: Path, monkeypatch) -> None:
    """没有 DmlExecutionProvider 时必须明确报错，而不是悄悄用 CPU 并虚报 GPU。"""
    data_dir = tmp_path / "d"
    onnx_dir = data_dir / "models" / "onnx"
    onnx_dir.mkdir(parents=True)
    (onnx_dir / "demucs.onnx").write_bytes(b"x")
    fake_ort = SimpleNamespace(get_available_providers=lambda: ["CPUExecutionProvider"])
    monkeypatch.setitem(sys.modules, "onnxruntime", fake_ort)
    sep = LocalONNXDirectMLSeparator(DemucsConfig(), data_dir=data_dir)
    with pytest.raises(RuntimeError, match="DmlExecutionProvider"):
        sep._ensure_loaded()


# ---------------------------------------------------------------------------
# 8. check-config 真实自检 / Replicate Files API / probe
# ---------------------------------------------------------------------------


def test_check_config_local_cuda_requires_real_cuda(tmp_path: Path, monkeypatch) -> None:
    from core import probe

    monkeypatch.setattr(probe, "_has_module", lambda name: True)
    monkeypatch.setattr(probe, "_torch_cuda_status", lambda: (False, "torch 2.5.1+cpu 未检测到可用 CUDA"))
    monkeypatch.setattr(probe, "_ffmpeg_has_libopus", lambda ff: (True, ""))
    cfg = EngineConfig(audio_profile="local_cuda", analysis_profile="local_nlp")
    diag = probe.check_config_and_env(tmp_path, cfg, check_network=False)
    assert diag["ok"] is False
    assert any("CUDA" in e for e in diag["errors"])


def test_check_config_ffmpeg_without_libopus_is_error(tmp_path: Path, monkeypatch) -> None:
    from core import probe

    monkeypatch.setattr(probe, "_ffmpeg_has_libopus", lambda ff: (False, "no libopus"))
    cfg = EngineConfig(audio_profile="lite_single", analysis_profile="local_nlp")
    diag = probe.check_config_and_env(tmp_path, cfg, check_network=False)
    assert diag["ok"] is False
    assert any("libopus" in e for e in diag["errors"])


def test_check_config_directml_missing_dml_is_error(tmp_path: Path, monkeypatch) -> None:
    from core import probe

    monkeypatch.setattr(probe, "_detect_directml", lambda *a, **k: {"ort_directml_installed": False})
    monkeypatch.setattr(probe, "_ffmpeg_has_libopus", lambda ff: (True, ""))
    cfg = EngineConfig(audio_profile="local_directml", analysis_profile="local_nlp")
    diag = probe.check_config_and_env(tmp_path, cfg, check_network=False)
    assert any("DmlExecutionProvider" in e for e in diag["errors"])


def test_check_config_replicate_account_and_deep_llm_probe(tmp_path: Path, monkeypatch) -> None:
    from core import probe

    monkeypatch.setattr(probe, "_ffmpeg_has_libopus", lambda ff: (True, ""))
    seen: list[str] = []

    def _handler(request: httpx.Request) -> httpx.Response:
        seen.append(f"{request.method} {request.url.path}")
        if request.url.path.endswith("/account"):
            return httpx.Response(401)
        if request.url.path.endswith("/models"):
            return httpx.Response(404)
        if request.url.path.endswith("/chat/completions"):
            assert json.loads(request.content)["max_tokens"] == 1
            return httpx.Response(401, json={"error": "bad key"})
        return httpx.Response(200)

    cfg = EngineConfig(
        audio_profile="cloud_full",
        analysis_profile="cloud_llm",
        deepseek=DeepSeekConfig(provider="glm", api_key="glm-bad"),
    )
    cfg.cloud_audio.replicate_api_token = "r8_bad"
    cfg.cloud_audio.whisper_api_key = "w"
    with httpx.Client(transport=httpx.MockTransport(_handler)) as client:
        shallow = probe.check_config_and_env(tmp_path, cfg, http_client=client)
        assert any(c["name"] == "cloud_separation_auth" and c["status"] == "error" for c in shallow["checks"])
        assert not any(s.endswith("/chat/completions") for s in seen)  # 非 --deep 不发 chat 探针
        assert any(c["name"] == "cloud_llm_connectivity" and c["status"] == "warning" for c in shallow["checks"])

        deep = probe.check_config_and_env(tmp_path, cfg, http_client=client, deep=True)
    assert any(s.endswith("/chat/completions") for s in seen)
    assert any(c["name"] == "cloud_llm_connectivity" and c["status"] == "error" for c in deep["checks"])


def test_probe_directml_not_recommended_without_model_and_notes_contract(tmp_path: Path) -> None:
    from core import probe

    hw = {
        "platform": "win32",
        "disk_free_mb": 100000,
        "disk_free_gb": 100.0,
        "ram_total_mb": 16000,
        "nvidia_gpu": {"detected": False, "vram_mb": 0},
        "directml": {"ort_directml_installed": True, "separator_model_present": False},
        "local_llm_service": {"running": False},
    }
    rec = probe.build_preset_recommendations(hw)
    assert rec["recommended_preset_id"] != "directml_cloud"
    dml = next(p for p in rec["presets"] if p["id"] == "directml_cloud")
    assert dml["audio_profile"] == "local_cpu"  # local_cpu 100% 稳定兜底
    assert any("模型" in lim and "local_cpu" in lim for lim in dml["limitations"])
    pure = next(p for p in rec["presets"] if p["id"] == "pure_local")
    assert pure["audio_profile"] == "local_cpu"
    llm_tier = next(t for t in pure["tiers"] if t["tier_id"] == "local_llm")
    assert any("Ollama" in lim and "零编译" in lim for lim in llm_tier["limitations"])


def test_replicate_uses_files_api_not_base64(tmp_path: Path) -> None:
    from core.models import CloudAudioConfig
    from core.separator import CloudSeparationBackend
    from tests.conftest import write_sine_wav

    wav = write_sine_wav(tmp_path / "in.wav", duration_sec=0.5)
    requests: list[httpx.Request] = []

    def _handler(request: httpx.Request) -> httpx.Response:
        requests.append(request)
        path = request.url.path
        if path.endswith("/files"):
            return httpx.Response(201, json={"urls": {"get": "https://api.replicate.com/v1/files/f1"}})
        if path.endswith("/predictions") and request.method == "POST":
            body = json.loads(request.content)
            assert body["input"]["audio"].endswith("/files/f1")
            assert "base64" not in request.content.decode()
            return httpx.Response(201, json={"id": "p", "status": "failed", "error": "stop here"})
        return httpx.Response(404)

    cfg = CloudAudioConfig(replicate_api_token="r8")
    with httpx.Client(transport=httpx.MockTransport(_handler)) as client:
        sep = CloudSeparationBackend(cfg, http_client=client, poll_interval=0.01)
        with pytest.raises(RuntimeError, match="stop here"):
            sep.separate(wav, tmp_path / "out")
    assert requests[0].url.path.endswith("/files")


# ---------------------------------------------------------------------------
# 9. HF_HUB_CACHE / strict_serial 异常分支卸载
# ---------------------------------------------------------------------------


def test_model_cache_sets_hf_hub_cache_overriding_user_value(tmp_path: Path, monkeypatch) -> None:
    import os

    from core.model_cache import configure_model_cache

    monkeypatch.setenv("HF_HUB_CACHE", r"C:\Users\someone\.cache\huggingface\hub")
    paths = configure_model_cache(tmp_path, create_dirs=False)
    assert os.environ["HF_HUB_CACHE"] == str(paths.hf_hub_dir)
    assert os.environ["HF_HOME"] == str(paths.hf_dir)


@pytest.mark.asyncio
async def test_strict_serial_unloads_gpu_backends_when_job_fails(tmp_path: Path) -> None:
    unloaded: list[str] = []

    class _Sep:
        uses_gpu_vram = True

        def separate(self, *a, **k):
            raise RuntimeError("demucs exploded")

        def unload(self):
            unloaded.append("sep")

    class _Aln:
        uses_gpu_vram = True

        def transcribe_vocals(self, *a, **k):
            return []

        def unload(self):
            unloaded.append("aln")

    wav = tmp_path / "a.wav"
    from tests.conftest import write_sine_wav

    write_sine_wav(wav, duration_sec=1.0)
    cfg = EngineConfig(audio_profile="local_cuda", analysis_profile="local_llm", tts=TTSConfig(enabled=False))
    cfg.local_llm.mode = "gguf"

    orig_sep, orig_aln = main_module._build_separator, main_module._build_aligner
    main_module._build_separator = lambda *a, **k: _Sep()  # type: ignore[assignment]
    main_module._build_aligner = lambda *a, **k: _Aln()  # type: ignore[assignment]
    try:
        from core.models import JobSpec

        job = JobSpec(job_id="1", audio_path=str(wav), lyrics_text="あいうえお")
        rc = await main_module.run_batch_jobs(
            [job], data_dir=tmp_path / "d", config=cfg, reporter=ProgressReporter(stream=io.StringIO())
        )
    finally:
        main_module._build_separator, main_module._build_aligner = orig_sep, orig_aln
    assert rc == 1
    # 异常分支即时卸载（早于批处理 finally 的统一卸载）：至少出现两次 sep 卸载
    assert unloaded.count("sep") >= 2 and unloaded.count("aln") >= 2


# ---------------------------------------------------------------------------
# 10. 随包内置 FFmpeg 优先与 yt-dlp 死代理自动直连重试
# ---------------------------------------------------------------------------


def test_resolve_ffmpeg_prefers_bundled_engine_bin(monkeypatch, tmp_path: Path) -> None:
    """engine/bin/ 存在随包 FFmpeg 时应优先返回，不触发 static_ffmpeg 兜底。"""
    is_win = sys.platform == "win32" or bool(audio_utils.shutil.which("cmd"))
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir(parents=True)
    ff_file = bin_dir / ("ffmpeg.exe" if is_win else "ffmpeg")
    fp_file = bin_dir / ("ffprobe.exe" if is_win else "ffprobe")
    ff_file.write_bytes(b"fake-ffmpeg")
    fp_file.write_bytes(b"fake-ffprobe")

    fake_core_file = tmp_path / "core" / "audio_utils.py"
    fake_core_file.parent.mkdir(parents=True)
    fake_core_file.write_text("", encoding="utf-8")

    monkeypatch.setattr(audio_utils, "__file__", str(fake_core_file))
    monkeypatch.setattr(audio_utils, "_CACHED_FFMPEG", None)

    def _fail_static_ffmpeg() -> None:
        raise AssertionError("命中随包内置 FFmpeg 时不应触发 static_ffmpeg")

    monkeypatch.setitem(sys.modules, "static_ffmpeg", SimpleNamespace(add_paths=_fail_static_ffmpeg))

    try:
        ff, fp = audio_utils.resolve_ffmpeg_binaries("")
        assert Path(ff) == ff_file
        assert Path(fp) == fp_file
    finally:
        audio_utils._CACHED_FFMPEG = None


def test_inspect_media_retries_direct_on_proxy_error(monkeypatch) -> None:
    """首次遇到不可用代理报错时，应自动以 proxy='' 绕过代理直连重试并成功返回。"""
    from core.downloader import inspect_media_from_url
    from core.models import BilibiliConfig

    received_opts: list[dict] = []

    class _FakeYoutubeDL:
        def __init__(self, opts: dict) -> None:
            self.opts = dict(opts)
            received_opts.append(self.opts)

        def __enter__(self) -> "_FakeYoutubeDL":
            return self

        def __exit__(self, exc_type, exc, tb) -> None:
            return None

        def extract_info(self, url: str, download: bool = False) -> dict:
            assert download is False
            if len(received_opts) == 1:
                raise RuntimeError("Unable to connect to proxy: 127.0.0.1:7890 [WinError 10061]")
            assert self.opts.get("proxy") == ""
            return {
                "title": "夜に駆ける",
                "uploader": "YOASOBI",
                "duration": 261.5,
                "thumbnail": "https://example.com/thumb.jpg",
            }

    monkeypatch.setitem(sys.modules, "yt_dlp", SimpleNamespace(YoutubeDL=_FakeYoutubeDL))

    info = inspect_media_from_url("https://www.bilibili.com/video/BV1xx411c7mD", BilibiliConfig())
    assert len(received_opts) == 2
    assert received_opts[0].get("socket_timeout") == 20
    assert received_opts[0].get("retries") == 3
    assert received_opts[0].get("fragment_retries") == 3
    assert "proxy" not in received_opts[0]
    assert received_opts[1].get("proxy") == ""
    assert info["title"] == "夜に駆ける"
    assert info["artist"] == "YOASOBI"
    assert info["duration_sec"] == 261.5
    assert info["source_type"] == "url"
    assert info["thumbnail_url"] == "https://example.com/thumb.jpg"


# ---------------------------------------------------------------------------
# 11. ModelScope 国内模型镜像加速下载与离线缓存校验
# ---------------------------------------------------------------------------


def test_ensure_demucs_model_cached_downloads_and_verifies_sha256(
    tmp_path: Path, monkeypatch
) -> None:
    """模拟 ModelScope 下载 Demucs 权重：校验 SHA256、落盘、上报进度且二次命中缓存。"""
    import hashlib

    from core import model_cache

    torch_home = tmp_path / "torch_cache"
    monkeypatch.setenv("TORCH_HOME", str(torch_home))

    payload = b"D" * (1024 * 1024 + 32)
    sha_prefix = hashlib.sha256(payload).hexdigest()[:8]
    ckpt_name = "955717e8-8726e21a.th"
    monkeypatch.setitem(
        model_cache.DEMUCS_MODEL_CHECKPOINTS,
        "htdemucs",
        [(ckpt_name, sha_prefix)],
    )

    requested_urls: list[str] = []

    def _handler(request: httpx.Request) -> httpx.Response:
        requested_urls.append(str(request.url))
        assert str(request.url) == f"{model_cache.MODELSCOPE_DEMUCS_BASE_URL}/{ckpt_name}"
        return httpx.Response(
            200,
            content=payload,
            headers={"Content-Length": str(len(payload))},
        )

    real_client = httpx.Client
    monkeypatch.setattr(
        model_cache.httpx,
        "Client",
        lambda *a, **kw: real_client(*a, transport=httpx.MockTransport(_handler), **kw),
    )

    progress_events: list[tuple[float, str]] = []
    ok = model_cache.ensure_demucs_model_cached(
        "htdemucs",
        use_cn_mirror=True,
        on_progress=lambda ratio, msg: progress_events.append((ratio, msg)),
    )

    target_file = torch_home / "hub" / "checkpoints" / ckpt_name
    assert ok is True
    assert target_file.is_file()
    assert target_file.read_bytes() == payload
    assert not target_file.with_name(f"{ckpt_name}.part").exists()
    assert len(requested_urls) == 1
    assert progress_events
    assert progress_events[-1][0] == pytest.approx(1.0)
    assert "正在从国内镜像下载人声分离模型..." in progress_events[-1][1]

    # 二次调用直接命中本地缓存，不再发起网络请求
    ok_again = model_cache.ensure_demucs_model_cached("htdemucs", use_cn_mirror=True)
    assert ok_again is True
    assert len(requested_urls) == 1


def test_ensure_demucs_model_cached_rejects_bad_sha256(
    tmp_path: Path, monkeypatch
) -> None:
    """SHA256 校验失败时必须删除 .part 临时文件并返回 False。"""
    from core import model_cache

    torch_home = tmp_path / "torch_cache"
    monkeypatch.setenv("TORCH_HOME", str(torch_home))

    ckpt_name = "955717e8-8726e21a.th"
    monkeypatch.setitem(
        model_cache.DEMUCS_MODEL_CHECKPOINTS,
        "htdemucs",
        [(ckpt_name, "00000000")],
    )

    def _handler(request: httpx.Request) -> httpx.Response:
        bad_payload = b"corrupted-checkpoint-bytes" * 64
        return httpx.Response(
            200,
            content=bad_payload,
            headers={"Content-Length": str(len(bad_payload))},
        )

    real_client = httpx.Client
    monkeypatch.setattr(
        model_cache.httpx,
        "Client",
        lambda *a, **kw: real_client(*a, transport=httpx.MockTransport(_handler), **kw),
    )

    ok = model_cache.ensure_demucs_model_cached("htdemucs", use_cn_mirror=True)
    target_file = torch_home / "hub" / "checkpoints" / ckpt_name
    assert ok is False
    assert not target_file.exists()
    assert not target_file.with_name(f"{ckpt_name}.part").exists()


def test_ensure_whisper_model_cached_downloads_from_modelscope(
    tmp_path: Path, monkeypatch
) -> None:
    """模拟 ModelScope repo/files API 与流式下载 Whisper 模型，并验证二次命中本地目录。"""
    from core import model_cache

    config_bytes = b'{"model_type": "whisper"}'
    tokenizer_bytes = b'{"version": "1.0"}'
    vocab_bytes = b"a\nb\n"
    model_bytes = b"W" * (1024 * 1024 + 64)
    repo = model_cache.MODELSCOPE_WHISPER_REPOS["large-v3-turbo"]

    requested_urls: list[str] = []

    def _handler(request: httpx.Request) -> httpx.Response:
        url = str(request.url)
        requested_urls.append(url)
        if url == f"https://modelscope.cn/api/v1/models/{repo}/repo/files":
            return httpx.Response(
                200,
                json={
                    "Code": 200,
                    "Data": {
                        "Files": [
                            {"Name": "subdir", "Path": "subdir", "Type": "tree", "Size": 0},
                            {"Name": ".gitattributes", "Path": ".gitattributes", "Type": "blob", "Size": 16},
                            {"Name": "README.md", "Path": "README.md", "Type": "blob", "Size": 32},
                            {"Name": "configuration.json", "Path": "configuration.json", "Type": "blob", "Size": 24},
                            {"Name": "config.json", "Path": "config.json", "Type": "blob", "Size": len(config_bytes)},
                            {"Name": "tokenizer.json", "Path": "tokenizer.json", "Type": "blob", "Size": len(tokenizer_bytes)},
                            {"Name": "vocabulary.txt", "Path": "vocabulary.txt", "Type": "blob", "Size": len(vocab_bytes)},
                            {"Name": "model.bin", "Path": "model.bin", "Type": "blob", "Size": len(model_bytes)},
                        ]
                    },
                },
            )
        if url == f"https://modelscope.cn/models/{repo}/resolve/master/config.json":
            return httpx.Response(200, content=config_bytes, headers={"Content-Length": str(len(config_bytes))})
        if url == f"https://modelscope.cn/models/{repo}/resolve/master/tokenizer.json":
            return httpx.Response(200, content=tokenizer_bytes, headers={"Content-Length": str(len(tokenizer_bytes))})
        if url == f"https://modelscope.cn/models/{repo}/resolve/master/vocabulary.txt":
            return httpx.Response(200, content=vocab_bytes, headers={"Content-Length": str(len(vocab_bytes))})
        if url == f"https://modelscope.cn/models/{repo}/resolve/master/model.bin":
            return httpx.Response(200, content=model_bytes, headers={"Content-Length": str(len(model_bytes))})
        raise AssertionError(f"意外请求了不应下载的 URL: {url}")

    real_client = httpx.Client
    monkeypatch.setattr(
        model_cache.httpx,
        "Client",
        lambda *a, **kw: real_client(*a, transport=httpx.MockTransport(_handler), **kw),
    )

    progress_events: list[tuple[float, str]] = []
    local_dir = model_cache.ensure_whisper_model_cached(
        "large-v3-turbo",
        data_dir=tmp_path,
        use_cn_mirror=True,
        on_progress=lambda ratio, msg: progress_events.append((ratio, msg)),
    )

    expected_dir = tmp_path / "models" / "whisper" / "large-v3-turbo"
    assert local_dir == expected_dir
    assert (expected_dir / "config.json").read_bytes() == config_bytes
    assert (expected_dir / "tokenizer.json").read_bytes() == tokenizer_bytes
    assert (expected_dir / "vocabulary.txt").read_bytes() == vocab_bytes
    assert (expected_dir / "model.bin").read_bytes() == model_bytes
    assert len(requested_urls) == 5
    assert progress_events
    assert progress_events[-1][0] == pytest.approx(1.0)
    assert "正在从国内镜像下载语音对齐模型..." in progress_events[-1][1]

    # 二次调用直接命中本地完整目录，不再触发网络请求
    local_dir_again = model_cache.ensure_whisper_model_cached(
        "large-v3-turbo",
        data_dir=tmp_path,
        use_cn_mirror=True,
    )
    assert local_dir_again == expected_dir
    assert len(requested_urls) == 5


def test_vocal_aligner_offline_cache_and_modelscope_fallback(
    tmp_path: Path, monkeypatch
) -> None:
    """验证 VocalAligner 命中本地目录时纯离线加载，以及 use_cn_mirror=False 联网 HF 失败时自动回退魔搭兜底。"""
    from core import aligner as aligner_mod
    from core.models import WhisperConfig

    # --- 场景 1：本地 models/whisper/small 完整命中 -> 直接 local_files_only=True 纯离线加载 ---
    data_dir_a = tmp_path / "data_a"
    cached_dir = data_dir_a / "models" / "whisper" / "small"
    cached_dir.mkdir(parents=True)
    (cached_dir / "model.bin").write_bytes(b"M" * (1024 * 1024 + 16))
    (cached_dir / "config.json").write_text("{}", encoding="utf-8")
    (cached_dir / "tokenizer.json").write_text("{}", encoding="utf-8")
    (cached_dir / "vocabulary.txt").write_text("a\nb\n", encoding="utf-8")

    calls_a: list[tuple[str, dict]] = []

    class _FakeWhisperA:
        def __init__(self, model_ref: str, **kwargs) -> None:
            calls_a.append((model_ref, dict(kwargs)))

    monkeypatch.setitem(sys.modules, "faster_whisper", SimpleNamespace(WhisperModel=_FakeWhisperA))

    progress_a: list[tuple[float, str]] = []
    va_a = aligner_mod.VocalAligner(
        WhisperConfig(model_size="small", device="cpu"),
        force_cpu=True,
        data_dir=data_dir_a,
        use_cn_mirror=True,
    )
    va_a._ensure_loaded(on_progress=lambda r, m: progress_a.append((r, m)))

    assert len(calls_a) == 1
    assert calls_a[0][0] == str(cached_dir)
    assert calls_a[0][1]["local_files_only"] is True
    assert any("正在载入语音对齐模型到内存 (small)..." in m for _, m in progress_a)

    # --- 场景 2：use_cn_mirror=False 且 HF 本地/联网均失败 -> 自动回退魔搭兜底下载并纯离线加载 ---
    data_dir_b = tmp_path / "data_b"
    fallback_dir = data_dir_b / "models" / "whisper" / "small"
    ensure_calls: list[bool] = []

    def _fake_ensure_whisper(model_size: str, *, data_dir=None, use_cn_mirror: bool = True, on_progress=None):
        ensure_calls.append(use_cn_mirror)
        if not use_cn_mirror:
            return None
        fallback_dir.mkdir(parents=True, exist_ok=True)
        return fallback_dir

    monkeypatch.setattr(aligner_mod, "ensure_whisper_model_cached", _fake_ensure_whisper)

    calls_b: list[tuple[str, dict]] = []

    class _FakeWhisperB:
        def __init__(self, model_ref: str, **kwargs) -> None:
            calls_b.append((model_ref, dict(kwargs)))
            if model_ref == "small":
                if kwargs.get("local_files_only"):
                    raise FileNotFoundError("local HF cache miss")
                raise ConnectionError("WinError 10061: HF unreachable")

    monkeypatch.setitem(sys.modules, "faster_whisper", SimpleNamespace(WhisperModel=_FakeWhisperB))

    va_b = aligner_mod.VocalAligner(
        WhisperConfig(model_size="small", device="cpu"),
        force_cpu=True,
        data_dir=data_dir_b,
        use_cn_mirror=False,
    )
    va_b._ensure_loaded()

    assert ensure_calls == [False, True]
    assert len(calls_b) == 3
    # 1) 尝试本地 HF 缓存 local_files_only=True
    assert calls_b[0][0] == "small" and calls_b[0][1].get("local_files_only") is True
    # 2) 尝试联网 HF
    assert calls_b[1][0] == "small" and "local_files_only" not in calls_b[1][1]
    # 3) 魔搭兜底下载后纯离线加载
    assert calls_b[2][0] == str(fallback_dir) and calls_b[2][1].get("local_files_only") is True


# ---------------------------------------------------------------------------
# 12. 语种自动判定与防前段飞跳护栏回归测试
# ---------------------------------------------------------------------------


def test_detect_lyrics_whisper_language_ja_en_auto() -> None:
    """含日文假名返回 'ja'，纯英文返回 'en'，纯中文返回 None（自动检测）。"""
    from core.aligner import detect_lyrics_whisper_language
    from core.lyrics_fetcher import RawLyricLine

    ja_lines = [RawLyricLine(text="夜に駆ける夢を見て")]
    en_lines = [
        RawLyricLine(text="Never gonna give you up"),
        RawLyricLine(text="Never gonna let you down"),
    ]
    zh_lines = [
        RawLyricLine(text="夜空中最亮的星"),
        RawLyricLine(text="请照亮我前行"),
    ]

    assert detect_lyrics_whisper_language(ja_lines) == "ja"
    assert detect_lyrics_whisper_language(en_lines) == "en"
    assert detect_lyrics_whisper_language(zh_lines) is None


def test_lrc_catastrophic_chorus_drift_falls_back_safely() -> None:
    """LRC 前半段未命中且仅高潮命中少数句时，灾难性错锚护栏必须生效，第 1 句不得被推飞到高潮。"""
    from core.aligner import WhisperWord, align_lines
    from core.lyrics_fetcher import RawLyricLine

    lyric_lines = [
        # 前 5 句：5s~25s
        RawLyricLine(text="あいうえおかきくけこ", start_ms=5_000, end_ms=9_000),
        RawLyricLine(text="さしすせそたちつてと", start_ms=9_000, end_ms=13_000),
        RawLyricLine(text="なにぬねのはひふへほ", start_ms=13_000, end_ms=17_000),
        RawLyricLine(text="まみむめもやゆよらり", start_ms=17_000, end_ms=21_000),
        RawLyricLine(text="るれろわをんがぎぐげ", start_ms=21_000, end_ms=25_000),
        # 后 5 句高潮：90s~115s
        RawLyricLine(text="さびのいちばんめのうた", start_ms=90_000, end_ms=95_000),
        RawLyricLine(text="さびのにばんめのうた", start_ms=95_000, end_ms=100_000),
        RawLyricLine(text="さびのさんばんめのうた", start_ms=100_000, end_ms=105_000),
        RawLyricLine(text="さびのよんばんめのうた", start_ms=105_000, end_ms=110_000),
        RawLyricLine(text="さびのごばんめのうた", start_ms=110_000, end_ms=115_000),
    ]
    # 模拟前半段完全不匹配，高潮前存在紧邻噪声词且仅高潮命中 3 句
    whisper_words = [
        WhisperWord(text="zzzzz", start_ms=88_000, end_ms=89_500),
        WhisperWord(text="さびのいちばんめのうた", start_ms=90_000, end_ms=95_000),
        WhisperWord(text="さびのにばんめのうた", start_ms=95_000, end_ms=100_000),
        WhisperWord(text="さびのさんばんめのうた", start_ms=100_000, end_ms=105_000),
    ]

    drafts, _offset = align_lines(lyric_lines, whisper_words, duration_ms=120_000)

    assert len(drafts) == 10
    # 护栏必须拦截 +73.5s 的高潮错锚，第 1 句留在片头合理区间且保持正常句长不被压扁跳过
    assert 0 <= drafts[0].start_ms <= 8_000
    assert (drafts[0].end_ms - drafts[0].start_ms) >= 2_500
    assert drafts[4].end_ms <= 30_000


def test_plain_text_early_vocals_not_squashed_to_chorus() -> None:
    """无时间戳纯文本前半段存在密集人声词流但未命中字符时，前 5 句应沿 10s~80s 真实人声区间展开。"""
    from core.aligner import WhisperWord, align_lines
    from core.lyrics_fetcher import RawLyricLine

    lyric_lines = [
        # 前 5 句未命中
        RawLyricLine(text="あいうえおかきく"),
        RawLyricLine(text="さしすせそたちつ"),
        RawLyricLine(text="なにぬねのはひふ"),
        RawLyricLine(text="まみむめもやゆよ"),
        RawLyricLine(text="らりるれろわをん"),
        # 后 3 句高潮命中
        RawLyricLine(text="さびのいちばんめのうたごえ"),
        RawLyricLine(text="さびのにばんめのうたごえ"),
        RawLyricLine(text="さびのさんばんめのうたごえ"),
    ]
    # 10s~70s 密集人声词流但识别有误（与歌词字符不匹配）
    early_words = [
        WhisperWord(text="zzzz", start_ms=10_000 + i * 4_000, end_ms=13_000 + i * 4_000)
        for i in range(15)
    ]
    chorus_words = [
        WhisperWord(text="さびのいちばんめのうたごえ", start_ms=80_000, end_ms=86_000),
        WhisperWord(text="さびのにばんめのうたごえ", start_ms=87_000, end_ms=93_000),
        WhisperWord(text="さびのさんばんめのうたごえ", start_ms=94_000, end_ms=100_000),
    ]

    drafts, _offset = align_lines(lyric_lines, early_words + chorus_words, duration_ms=110_000)

    assert len(drafts) == 8
    # 第 1 句起点应落在 10s~25s 区间内，且前 5 句在 10s~80s 合理展开而非压扁到 72s~80s
    assert 10_000 <= drafts[0].start_ms <= 25_000
    assert drafts[4].end_ms <= 80_500
    assert all((drafts[i].end_ms - drafts[i].start_ms) >= 5_000 for i in range(5))
    assert abs(drafts[5].start_ms - 80_000) <= 1_000


def test_english_extrapolation_does_not_chop_previous_line_in_half() -> None:
    """纯英文紧邻歌词第 2 句开头漏听时，应按拉丁字母拍速与外推上限估算，不得一刀砍断第 1 句。"""
    from core.aligner import WhisperWord, align_lines
    from core.lyrics_fetcher import RawLyricLine

    lyric_lines = [
        RawLyricLine(text="Never gonna give you up tonight my friend", start_ms=10_000, end_ms=14_500),
        RawLyricLine(text="Always gonna stay right here with you forever", start_ms=14_500, end_ms=19_000),
    ]
    # 模拟第 1 句前半段命中，第 2 句开头 4 个英文词漏听、仅后半段命中
    whisper_words = [
        WhisperWord(text="Never", start_ms=10_000, end_ms=10_500),
        WhisperWord(text="gonna", start_ms=10_500, end_ms=11_000),
        WhisperWord(text="give", start_ms=11_000, end_ms=11_450),
        WhisperWord(text="you", start_ms=11_450, end_ms=11_850),
        WhisperWord(text="up", start_ms=11_850, end_ms=12_300),
        WhisperWord(text="here", start_ms=16_800, end_ms=17_250),
        WhisperWord(text="with", start_ms=17_250, end_ms=17_650),
        WhisperWord(text="you", start_ms=17_650, end_ms=18_050),
        WhisperWord(text="forever", start_ms=18_050, end_ms=19_000),
    ]

    drafts, _offset = align_lines(lyric_lines, whisper_words, duration_ms=25_000)

    assert len(drafts) == 2
    assert drafts[0].end_ms >= 13_200
    assert drafts[1].start_ms >= 13_200
    assert drafts[0].end_ms <= drafts[1].start_ms


def test_english_lrc_prev_line_tail_not_stolen_by_next_line() -> None:
    """带 LRC 先验的英文连续歌词中，第 2 句提前抢到第 1 句尾部高频词时不得拦腰砍半第 1 句。"""
    from core.aligner import WhisperWord, align_lines
    from core.lyrics_fetcher import RawLyricLine

    lyric_lines = [
        RawLyricLine(text="Dancing through the midnight rain tonight", start_ms=10_000, end_ms=14_500),
        RawLyricLine(text="You bring the morning light back home", start_ms=14_500, end_ms=19_000),
        RawLyricLine(text="Holding every dream inside my heart", start_ms=19_000, end_ms=23_500),
    ]
    # 第 1 句后半段漏听，但在 11.9s 出现高频词 "you" 被第 2 句开头抢占导致重叠前探
    whisper_words = [
        WhisperWord(text="Dancing", start_ms=10_000, end_ms=10_700),
        WhisperWord(text="through", start_ms=10_700, end_ms=11_250),
        WhisperWord(text="the", start_ms=11_250, end_ms=11_600),
        WhisperWord(text="you", start_ms=11_900, end_ms=12_200),
        WhisperWord(text="bring", start_ms=15_000, end_ms=15_650),
        WhisperWord(text="the", start_ms=15_650, end_ms=16_000),
        WhisperWord(text="morning", start_ms=16_000, end_ms=16_900),
        WhisperWord(text="light", start_ms=16_900, end_ms=17_600),
        WhisperWord(text="back", start_ms=17_600, end_ms=18_250),
        WhisperWord(text="home", start_ms=18_250, end_ms=19_000),
        WhisperWord(text="Holding", start_ms=19_000, end_ms=19_800),
        WhisperWord(text="every", start_ms=19_800, end_ms=20_500),
        WhisperWord(text="dream", start_ms=20_500, end_ms=21_300),
        WhisperWord(text="inside", start_ms=21_300, end_ms=22_100),
        WhisperWord(text="my", start_ms=22_100, end_ms=22_650),
        WhisperWord(text="heart", start_ms=22_650, end_ms=23_500),
    ]

    drafts, _offset = align_lines(lyric_lines, whisper_words, duration_ms=30_000)

    assert len(drafts) == 3
    assert (drafts[0].end_ms - drafts[0].start_ms) >= 2_800
    assert drafts[1].start_ms >= 14_500 - 1_500
    assert drafts[0].end_ms <= drafts[1].start_ms

