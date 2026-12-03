"""M1.8 多后端离线测试：
- 纯本地零 API 全链路（local_nlp + 离线词典 + 零网络请求校验）
- local_llm（OpenAI 服务 Mock & GGUF 串行显存释放顺序校验）
- lite_single 单轨 + 无轴占位时间轴 + .utae 导入导出
- LocalONNXDirectMLSeparator 外置缓存与分块推理测试
- Cloud 分离（Replicate Mock）与 Cloud Whisper Mock 测试
- 多厂商 LLM response_format 自动降级与 <think> 块剥离测试
- 双轨同增益响度归一化相位/幅度比验证
- local_onnx TTS 与 auto 断网自动切换测试
- --upgrade-audio 与 --upgrade-analysis 无损升级且绝不触碰 user_notes 测试
"""

from __future__ import annotations

import io
import json
import math
from pathlib import Path
from types import SimpleNamespace

import httpx
import numpy as np
import pytest

from core.aligner import (
    AlignedLineDraft,
    CloudWhisperAligner,
    SyncedLyricsOrEstimateAligner,
    WhisperWord,
    align_lines,
    infer_alignment_quality,
)
from core.audio_utils import measure_integrated_lufs, normalize_dual_tracks
from core.llm_analyzer import analyze_lyrics_with_llm, strip_think_and_fences
from core.local_llm_analyzer import LocalLLMAnalyzer
from core.local_nlp_analyzer import LocalNLPAnalyzer
from core.lyrics_fetcher import RawLyricLine
from core.model_cache import get_model_cache_paths
from core.models import (
    CloudAudioConfig,
    DeepSeekConfig,
    DemucsConfig,
    EngineConfig,
    JobSpec,
    LineItem,
    LocalLLMConfig,
    SongData,
    TTSConfig,
    TokenItem,
    VocabItem,
)
from core.packager import export_utae, import_utae
from core.progress import ProgressReporter
from core.separator import (
    CloudSeparationBackend,
    LocalONNXDirectMLSeparator,
    SeparationResult,
    SkipSeparationBackend,
)
from core.tts_generator import LocalONNXTTSBackend, generate_tts_assets
from core.upgrader import upgrade_song_analysis, upgrade_song_audio
from main import process_single_job, run_batch_jobs
from tests.conftest import write_sine_wav


# ---------------------------------------------------------------------------
# 1. 双轨同增益响度归一化测试
# ---------------------------------------------------------------------------


def test_dual_track_loudness_normalization_preserves_ratio_and_phase() -> None:
    """双轨模式必须对 vocals 与 instrumental 施加完全相同增益，保持相位与幅度比 100% 一致。"""
    sr = 44100
    t = np.linspace(0, 2.0, sr * 2, endpoint=False, dtype=np.float32)
    # 构造偏小声的人声与伴奏信号
    vocals = np.stack([0.04 * np.sin(2 * math.pi * 440 * t), 0.04 * np.sin(2 * math.pi * 440 * t)])
    inst = np.stack([0.06 * np.sin(2 * math.pi * 220 * t), 0.06 * np.sin(2 * math.pi * 220 * t)])

    before_lufs = measure_integrated_lufs(vocals + inst, sr)
    v_norm, i_norm, gain_db = normalize_dual_tracks(vocals, inst, sr, target_lufs=-14.0, max_peak_db=-1.0)
    after_lufs = measure_integrated_lufs(v_norm + i_norm, sr)

    assert gain_db > 0.0
    assert after_lufs > before_lufs
    assert abs(after_lufs - (-14.0)) < 1.5
    assert float(np.max(np.abs(v_norm + i_norm))) <= 10 ** (-1.0 / 20.0) + 1e-4

    # 校验双轨缩放比例严格相等（相位与叠加比例零失真）
    expected_scale = 10 ** (gain_db / 20.0)
    np.testing.assert_allclose(v_norm, vocals * expected_scale, rtol=1e-5, atol=1e-6)
    np.testing.assert_allclose(i_norm, inst * expected_scale, rtol=1e-5, atol=1e-6)


# ---------------------------------------------------------------------------
# 2. 纯本地免 API 全链路（local_nlp + 离线词典 + 零网络请求校验）
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_pure_local_nlp_full_pipeline_zero_network(tmp_path: Path, monkeypatch) -> None:
    """纯本地免 API 全链路：lite_single + local_nlp + 离线词典，严格校验零网络请求。"""
    # 严禁任何 httpx 网络请求发出
    def _forbid_network(*args, **kwargs):
        raise AssertionError("纯本地零 API 链路严禁发起外部网络请求！")

    monkeypatch.setattr(httpx.Client, "send", _forbid_network)
    monkeypatch.setattr(httpx.AsyncClient, "send", _forbid_network)

    audio_file = write_sine_wav(tmp_path / "local.wav", duration_sec=6.0)
    data_dir = tmp_path / "Utae_Data"
    cfg = EngineConfig(
        audio_profile="lite_single",
        analysis_profile="local_nlp",
        deepseek=DeepSeekConfig(api_key=""),  # 故意不填任何 API Key
        tts=TTSConfig(enabled=False),
    )
    job = JobSpec(
        job_id="pure-local-1",
        audio_path=str(audio_file),
        title="夜に駆ける",
        artist="YOASOBI",
        lyrics_text="沈むように溶けてゆくように\n夜の空へ走る",
        song_id="song_pure_local_001",
    )

    buf = io.StringIO()
    exit_code = await run_batch_jobs(
        [job], data_dir=data_dir, config=cfg, reporter=ProgressReporter(stream=buf), offline_mode=True
    )
    assert exit_code == 0

    song_dir = data_dir / "songs" / "song_pure_local_001"
    assert (song_dir / "original.opus").is_file()
    assert not (song_dir / "vocals.opus").exists()
    assert not (song_dir / "instrumental.opus").exists()

    song_data = SongData.model_validate_json((song_dir / "song_data.json").read_text(encoding="utf-8"))
    assert song_data.meta.audio_mode == "single"
    assert song_data.meta.audio_profile == "lite_single"
    assert song_data.meta.analysis_profile == "local_nlp"
    assert song_data.meta.alignment_quality == "unaligned_estimate"
    assert len(song_data.lines) == 2
    assert song_data.lines[0].end_ms > song_data.lines[0].start_ms
    assert song_data.lines[1].start_ms >= song_data.lines[0].end_ms - 5
    # 离线词典应命中高频实词（夜、空、沈む、溶ける、走る 等）
    assert len(song_data.vocab) >= 1
    assert any(t.romaji for t in song_data.lines[0].tokens)

    # 验证单轨包 .utae 导出与重新导入
    utae_file = tmp_path / "single.utae"
    export_utae(song_dir, utae_file)
    reimport_dir = tmp_path / "Reimport_Data"
    imported = import_utae(utae_file, reimport_dir)
    assert imported.meta.audio_mode == "single"
    assert (reimport_dir / "songs" / "song_pure_local_001" / "original.opus").is_file()


@pytest.mark.asyncio
async def test_local_nlp_merges_ruby_hints_and_reference_translation(tmp_path: Path) -> None:
    """验证 local_nlp 融合 UtaTen 官方 ruby_hints（当て字标记）与参考译文，无译文时合规留空。"""
    analyzer = LocalNLPAnalyzer(data_dir=tmp_path)
    drafts = [
        AlignedLineDraft(
            id="l_001",
            start_ms=1000,
            end_ms=4000,
            original="宇宙へ走る",
            reference_translation="奔向宇宙",
            ruby_hints=[("宇宙", "そら")],
        ),
        AlignedLineDraft(
            id="l_002",
            start_ms=4200,
            end_ms=7000,
            original="ずっと待っている",
            reference_translation="",
        ),
    ]
    lines, vocab = await analyzer.analyze(drafts, song_title="测试曲", song_artist="测试歌手")
    assert lines[0].translation_natural == "奔向宇宙"
    assert lines[1].translation_natural == ""
    assert lines[1].grammar_notes == []

    # 校验当て字 ruby_hints 覆盖生效
    uchuu_tokens = [t for t in lines[0].tokens if "宇宙" in t.surface]
    assert uchuu_tokens
    assert uchuu_tokens[0].reading == "そら"
    assert uchuu_tokens[0].is_ateji is True

    # 校验促音 rhythm_tags 检测（ずっと / 待って）
    all_tags = {tag for t in lines[1].tokens for tag in t.rhythm_tags}
    assert "sokuon" in all_tags
    assert len(vocab) >= 1


# ---------------------------------------------------------------------------
# 3. LocalONNXDirectMLSeparator 完整推理与外置模型缓存测试
# ---------------------------------------------------------------------------


def test_local_onnx_directml_separator_inference_and_external_cache(tmp_path: Path) -> None:
    """验证 DirectML ONNX 分离器从 {data_dir}/models/onnx/ 解析模型并完成分块推理输出双轨 Opus。"""
    data_dir = tmp_path / "Utae_Data"
    onnx_dir = get_model_cache_paths(data_dir).onnx_dir
    onnx_dir.mkdir(parents=True, exist_ok=True)
    fake_model = onnx_dir / "htdemucs_mock.onnx"
    fake_model.write_bytes(b"ONNX-MOCK")

    audio_file = write_sine_wav(tmp_path / "dml_in.wav", duration_sec=2.0, sample_rate=44100)
    captured_providers: list[list[str]] = []

    class _FakeONNXSession:
        def get_inputs(self):
            return [SimpleNamespace(name="input")]

        def run(self, _outputs, feeds):
            x = feeds["input"]  # (1, 2, L)
            # 返回 4 轨 Demucs 格式 (1, 4, 2, L)：前3轨各 0.2x，vocals 为 0.4x
            out = np.stack([x * 0.2, x * 0.2, x * 0.2, x * 0.4], axis=1).astype(np.float32)
            return [out]

    def _fake_factory(model_path: Path, providers: list[str]):
        assert model_path == fake_model
        captured_providers.append(providers)
        return _FakeONNXSession()

    sep = LocalONNXDirectMLSeparator(
        DemucsConfig(),
        data_dir=data_dir,
        chunk_samples=44100,  # 1 秒分块以测试重叠拼接
        overlap_ratio=0.25,
        session_factory=_fake_factory,
    )
    res = sep.separate(audio_file, tmp_path / "out_stems")
    sep.unload()

    assert captured_providers and captured_providers[0][0] == "DmlExecutionProvider"
    assert res.audio_mode == "dual"
    assert res.vocals_opus and res.vocals_opus.is_file()
    assert res.instrumental_opus and res.instrumental_opus.is_file()
    assert res.original_opus is None
    assert res.duration_ms >= 1800


# ---------------------------------------------------------------------------
# 4. local_llm（OpenAI 服务 Mock & GGUF 严格串行显存释放顺序）测试
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_local_llm_gguf_strict_serial_vram_unloading(tmp_path: Path) -> None:
    """验证 local_cuda + local_llm(gguf) 下严格按 sep->unload->align->unload->llm->unload 顺序释放显存。"""
    events: list[str] = []

    class _TrackedSep:
        uses_gpu_vram = True

        def separate(self, input_audio, output_dir, **kwargs):
            events.append("sep.run")
            out = Path(output_dir)
            out.mkdir(parents=True, exist_ok=True)
            v = out / "vocals.opus"
            i = out / "instrumental.opus"
            v.write_bytes(b"OggS-v")
            i.write_bytes(b"OggS-i")
            return SeparationResult(vocals_opus=v, instrumental_opus=i, vocals_wav_for_whisper=None, duration_ms=3000)

        def unload(self):
            events.append("sep.unload")

    class _TrackedAligner:
        uses_gpu_vram = True

        def transcribe_vocals(self, vocals_audio, **kwargs):
            events.append("align.run")
            return [WhisperWord(text="よる", start_ms=500, end_ms=1800)]

        def unload(self):
            events.append("align.unload")

    data_dir = tmp_path / "Utae_Data"
    gguf_file = get_model_cache_paths(data_dir).gguf_dir / "qwen-test.gguf"
    gguf_file.parent.mkdir(parents=True, exist_ok=True)
    gguf_file.write_bytes(b"GGUF-MOCK")

    class _FakeLlama:
        def create_chat_completion(self, **kwargs):
            events.append("llm.run")
            return {
                "choices": [
                    {
                        "message": {
                            "content": json.dumps(
                                {
                                    "lines": [
                                        {
                                            "id": "l_001",
                                            "translation_natural": "夜晚",
                                            "translation_literal": "夜",
                                            "grammar_notes": [],
                                            "tokens": [
                                                {
                                                    "surface": "夜",
                                                    "reading": "よる",
                                                    "romaji": "yoru",
                                                    "vocab_key": "k_1",
                                                    "is_ateji": False,
                                                    "rhythm_tags": [],
                                                }
                                            ],
                                        }
                                    ],
                                    "vocab": {
                                        "k_1": {
                                            "lemma": "夜",
                                            "reading": "よる",
                                            "pos": "名词",
                                            "meaning_in_context": "夜晚",
                                        }
                                    },
                                },
                                ensure_ascii=False,
                            )
                        }
                    }
                ]
            }

        def close(self):
            events.append("llm.unload")

    llm_backend = LocalLLMAnalyzer(
        LocalLLMConfig(mode="gguf", gguf_path=str(gguf_file)),
        data_dir=data_dir,
        gguf_loader=lambda path, cfg: _FakeLlama(),
    )

    audio_file = write_sine_wav(tmp_path / "s.wav", duration_sec=3.0)
    cfg = EngineConfig(
        audio_profile="local_cuda",
        analysis_profile="local_llm",
        local_llm=LocalLLMConfig(mode="gguf", gguf_path=str(gguf_file)),
        tts=TTSConfig(enabled=False),
    )
    job = JobSpec(
        job_id="serial-1",
        audio_path=str(audio_file),
        title="夜",
        lyrics_text="[00:00.50]夜",
        song_id="song_serial_001",
    )

    await process_single_job(
        job,
        data_dir=data_dir,
        config=cfg,
        separator=_TrackedSep(),
        aligner=_TrackedAligner(),
        analyzer=llm_backend,
        reporter=ProgressReporter(stream=io.StringIO()),
        strict_serial_vram=True,
    )

    assert events == [
        "sep.run",
        "sep.unload",
        "align.run",
        "align.unload",
        "llm.run",
        "llm.unload",
    ]


# ---------------------------------------------------------------------------
# 5. 多厂商 LLM response_format 自动降级与 <think> 剥离测试
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_cross_vendor_llm_fallback_and_think_block_stripping() -> None:
    """目标厂商不支持 response_format 返回 400 时自动降级纯提示词模式，且正确剥离 <think> 块。"""
    calls: list[dict] = []

    class _FakeCompletions:
        async def create(self, **kwargs):
            calls.append(kwargs)
            if "response_format" in kwargs:
                err = RuntimeError("Error code: 400 - response_format json_object is not supported")
                setattr(err, "status_code", 400)
                raise err
            content = (
                "<think>先分析歌词再输出 JSON</think>\n"
                "```json\n"
                + json.dumps(
                    {
                        "lines": [
                            {
                                "id": "l_001",
                                "translation_natural": "如同沉沦一般",
                                "translation_literal": "像沉下去一样",
                                "grammar_notes": [],
                                "tokens": [
                                    {
                                        "surface": "沈む",
                                        "reading": "しずむ",
                                        "romaji": "shizumu",
                                        "vocab_key": "k_1",
                                        "is_ateji": False,
                                        "rhythm_tags": [],
                                    }
                                ],
                            }
                        ],
                        "vocab": {
                            "k_1": {
                                "lemma": "沈む",
                                "reading": "しずむ",
                                "pos": "动词",
                                "meaning_in_context": "沉沦",
                            }
                        },
                    },
                    ensure_ascii=False,
                )
                + "\n```"
            )
            return SimpleNamespace(choices=[SimpleNamespace(message=SimpleNamespace(content=content))])

    fake_client = SimpleNamespace(chat=SimpleNamespace(completions=_FakeCompletions()))
    cfg = DeepSeekConfig(provider="glm", api_key="glm-mock-key")
    drafts = [AlignedLineDraft(id="l_001", start_ms=0, end_ms=3000, original="沈む")]

    lines, vocab = await analyze_lyrics_with_llm(
        drafts, song_title="夜に駆ける", song_artist="YOASOBI", config=cfg, client=fake_client  # type: ignore[arg-type]
    )
    assert len(calls) == 2
    assert "response_format" in calls[0]
    assert "response_format" not in calls[1]
    assert lines[0].translation_natural == "如同沉沦一般"
    assert "v_001" in vocab
    assert strip_think_and_fences("<think>abc</think> {\"ok\": true}") == '{"ok": true}'


# ---------------------------------------------------------------------------
# 6. Cloud 分离（Replicate Mock）与 Cloud Whisper Mock 测试
# ---------------------------------------------------------------------------


def test_cloud_separation_and_cloud_whisper_mock(tmp_path: Path) -> None:
    """Mock 验证 Replicate 轮询下载分离双轨与 OpenAI 兼容 Cloud Whisper 词级对齐。"""
    src_wav = write_sine_wav(tmp_path / "src.wav", duration_sec=1.5, sample_rate=44100)
    wav_bytes = src_wav.read_bytes()
    poll_count = 0

    def _handler(request: httpx.Request) -> httpx.Response:
        nonlocal poll_count
        url = str(request.url)
        if url.endswith("/files") and request.method == "POST":
            # Files API multipart 上传：不得再把整首歌 base64 内联进 predictions
            assert b"multipart/form-data" in request.headers["content-type"].encode()
            return httpx.Response(
                201, json={"id": "file_1", "urls": {"get": "https://api.replicate.com/v1/files/file_1"}}
            )
        if url.endswith("/predictions") and request.method == "POST":
            body = request.content.decode("utf-8")
            assert "data:application" not in body
            assert "files/file_1" in body
            return httpx.Response(
                201,
                json={
                    "id": "pred_1",
                    "status": "processing",
                    "urls": {"get": "https://api.replicate.com/v1/predictions/pred_1"},
                },
            )
        if url.endswith("/predictions/pred_1"):
            poll_count += 1
            return httpx.Response(
                200,
                json={
                    "id": "pred_1",
                    "status": "succeeded",
                    "output": {
                        "vocals": "https://cdn.example/vocals.wav",
                        "no_vocals": "https://cdn.example/inst.wav",
                    },
                },
            )
        if url.endswith("/vocals.wav") or url.endswith("/inst.wav"):
            return httpx.Response(200, content=wav_bytes)
        if url.endswith("/audio/transcriptions"):
            return httpx.Response(
                200,
                json={
                    "words": [
                        {"word": "沈む", "start": 0.2, "end": 0.7},
                        {"word": "ように", "start": 0.8, "end": 1.3},
                    ]
                },
            )
        return httpx.Response(404)

    cloud_cfg = CloudAudioConfig(
        replicate_api_token="rep-mock",
        whisper_api_key="whisper-mock",
    )
    with httpx.Client(transport=httpx.MockTransport(_handler)) as client:
        sep = CloudSeparationBackend(cloud_cfg, http_client=client, poll_interval=0.01)
        sep_res = sep.separate(src_wav, tmp_path / "cloud_stems")
        assert poll_count == 1
        assert sep_res.audio_mode == "dual"
        assert sep_res.vocals_opus and sep_res.vocals_opus.is_file()
        assert sep_res.instrumental_opus and sep_res.instrumental_opus.is_file()

        aligner = CloudWhisperAligner(cloud_cfg, http_client=client)
        words = aligner.transcribe_vocals(sep_res.vocals_opus)
        assert len(words) == 2
        assert words[0].text == "沈む" and words[0].start_ms == 200


# ---------------------------------------------------------------------------
# 7. TTS local_onnx 与 auto 断网自动切换测试
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_tts_auto_falls_back_to_local_onnx_when_edge_fails(tmp_path: Path) -> None:
    """auto 模式下当 edge-tts 报错（模拟断网）时，无缝切换至 local_onnx 生成合法 .opus。"""
    sample_wav = write_sine_wav(tmp_path / "voice.wav", duration_sec=0.5, sample_rate=22050)

    async def _failing_edge(text: str, voice: str, rate: str, out_path: Path) -> None:
        raise RuntimeError("Network unreachable")

    onnx_calls: list[str] = []

    def _fake_onnx_synth(text: str, speed: float, wav_path: Path) -> None:
        onnx_calls.append(text)
        wav_path.write_bytes(sample_wav.read_bytes())

    tts_cfg = TTSConfig(provider="auto", enabled=True)
    onnx_backend = LocalONNXTTSBackend(tts_cfg, onnx_synth_fn=_fake_onnx_synth)
    lines = [LineItem(id="l_001", start_ms=0, end_ms=2000, original="夜に駆ける")]
    vocab = {"v_001": VocabItem(lemma="夜", reading="よる", pos="名词", meaning_in_context="夜晚")}

    stats = await generate_tts_assets(
        lines,
        vocab,
        tmp_path / "tts_out",
        tts_cfg,
        synthesize_fn=_failing_edge,
        local_onnx_backend=onnx_backend,
    )
    assert len(onnx_calls) == 2
    assert stats == {"total": 2, "succeeded": 2, "failed": 0}
    assert (tmp_path / "tts_out" / "v_001.opus").is_file()
    assert (tmp_path / "tts_out" / "l_001.opus").is_file()


# ---------------------------------------------------------------------------
# 8. --upgrade-audio 与 --upgrade-analysis 无损升级复用测试
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_upgrade_audio_and_analysis_preserve_assets_and_user_notes(tmp_path: Path) -> None:
    """验证单轨升双轨、NLP 升 AI 无损复用既有资产，且 user_data/notes/{song_id}.json 原封不动。"""
    data_dir = tmp_path / "Utae_Data"
    src_wav = write_sine_wav(tmp_path / "orig.wav", duration_sec=4.0)

    # 先用 lite_single + local_nlp 生成单轨轻量包
    lite_cfg = EngineConfig(
        audio_profile="lite_single",
        analysis_profile="local_nlp",
        tts=TTSConfig(enabled=False),
    )
    job = JobSpec(
        job_id="u-1",
        audio_path=str(src_wav),
        title="夜に駆ける",
        artist="YOASOBI",
        lyrics_text="沈むように溶けてゆくように",
        song_id="song_upg_001",
    )
    assert await run_batch_jobs([job], data_dir=data_dir, config=lite_cfg, reporter=ProgressReporter(stream=io.StringIO())) == 0

    # 写入用户笔记与三层对轴数据，后续升级严禁触碰
    notes_path = data_dir / "user_data" / "notes" / "song_upg_001.json"
    notes_content = json.dumps({"song_id": "song_upg_001", "lyrics_offset_ms": 250, "starred_lines": ["l_001"]})
    notes_path.write_text(notes_content, encoding="utf-8")

    # 1) --upgrade-audio：单轨 -> 双轨精准对齐
    class _MockDualSep:
        uses_gpu_vram = False

        def separate(self, input_audio, output_dir, **kwargs):
            out = Path(output_dir)
            out.mkdir(parents=True, exist_ok=True)
            v = out / "vocals.opus"
            i = out / "instrumental.opus"
            v.write_bytes(b"OggS-upgraded-v")
            i.write_bytes(b"OggS-upgraded-i")
            return SeparationResult(vocals_opus=v, instrumental_opus=i, vocals_wav_for_whisper=None, duration_ms=4000)

        def unload(self):
            pass

    class _MockAligner:
        uses_gpu_vram = False

        def transcribe_vocals(self, vocals_audio, **kwargs):
            return [WhisperWord(text="しずむように", start_ms=600, end_ms=3400)]

        def unload(self):
            pass

    upg_audio_cfg = EngineConfig(audio_profile="local_cuda", analysis_profile="local_nlp", tts=TTSConfig(enabled=False))
    song_dir = await upgrade_song_audio(
        "song_upg_001",
        data_dir=data_dir,
        config=upg_audio_cfg,
        separator=_MockDualSep(),
        aligner=_MockAligner(),
    )
    assert (song_dir / "vocals.opus").is_file()
    assert (song_dir / "instrumental.opus").is_file()
    assert not (song_dir / "original.opus").exists()  # 严守无冗余存储红线
    assert notes_path.read_text(encoding="utf-8") == notes_content

    after_audio = SongData.model_validate_json((song_dir / "song_data.json").read_text(encoding="utf-8"))
    assert after_audio.meta.audio_mode == "dual"
    assert after_audio.meta.alignment_quality == "aligned"
    assert after_audio.lines[0].start_ms == 600

    # 2) --upgrade-analysis：local_nlp -> cloud_llm（复用双轨与时间轴）
    class _MockCloudAnalyzer:
        uses_gpu_vram = False

        async def analyze(self, drafts, **kwargs):
            return (
                [
                    LineItem(
                        id=drafts[0].id,
                        start_ms=drafts[0].start_ms,
                        end_ms=drafts[0].end_ms,
                        original=drafts[0].original,
                        translation_natural="如同沉沦一般 如同融化一般",
                        translation_literal="像沉下去一样",
                        grammar_notes=["〜ように：比喻"],
                        tokens=[
                            TokenItem(
                                surface="沈む",
                                reading="しずむ",
                                romaji="shizumu",
                                start_ms=drafts[0].start_ms,
                                end_ms=drafts[0].end_ms,
                                vocab_id="v_001",
                            )
                        ],
                    )
                ],
                {
                    "v_001": VocabItem(
                        lemma="沈む",
                        reading="しずむ",
                        pos="动词（五段）",
                        meaning_in_context="沉沦",
                        tts_file="tts/v_001.opus",
                    )
                },
            )

        def unload(self):
            pass

    upg_ana_cfg = EngineConfig(audio_profile="local_cuda", analysis_profile="cloud_llm", tts=TTSConfig(enabled=False))
    await upgrade_song_analysis(
        "song_upg_001",
        data_dir=data_dir,
        config=upg_ana_cfg,
        analyzer=_MockCloudAnalyzer(),
    )

    after_ana = SongData.model_validate_json((song_dir / "song_data.json").read_text(encoding="utf-8"))
    assert after_ana.meta.audio_mode == "dual"
    assert after_ana.meta.analysis_profile == "cloud_llm"
    assert after_ana.lines[0].translation_natural == "如同沉沦一般 如同融化一般"
    assert after_ana.lines[0].grammar_notes == ["〜ように：比喻"]
    assert (song_dir / "vocals.opus").read_bytes() == b"OggS-upgraded-v"
    assert notes_path.read_text(encoding="utf-8") == notes_content
