"""Step 5: 可插拔语音预渲染后端（edge-tts / sherpa-onnx 纯离线 / auto 自动降级）。"""

from __future__ import annotations

import asyncio
import logging
import re
import threading
import wave
from pathlib import Path
from typing import Any, Awaitable, Callable, Protocol, runtime_checkable

import numpy as np

from core.audio_utils import transcode_audio_to_opus
from core.model_cache import get_model_cache_paths
from core.models import LineItem, TTSConfig, TokenItem, VocabItem

logger = logging.getLogger(__name__)

_SPEAKABLE_RE = re.compile(r"[\w\u3040-\u309f\u30a0-\u30ff\u4e00-\u9fff]")

JAPANESE_TTS_MODEL_HINT = (
    "推荐模型：sherpa-onnx 官方发布页 (github.com/k2-fsa/sherpa-onnx/releases/tag/tts-models) "
    "中支持日语的 VITS / Kokoro 多语种模型（需带 tokens.txt，并按模型要求提供 lexicon.txt 或 espeak-ng-data）；"
    "下载解压后放入 <data_dir>/models/tts/sherpa-onnx/。无模型时可改用 tts.provider=edge_tts 或关闭 TTS，不影响歌曲包生成。"
)


def token_tts_key(token: TokenItem) -> tuple[str, str]:
    """返回用于全曲去重与升级复用的分词发音键 (surface, reading)。"""
    return (token.surface.strip(), token.reading.strip())


def _is_speakable_token(token: TokenItem) -> bool:
    """过滤纯标点/空白分词，避免为无意义符号生成空音频。"""
    speak_text = (token.reading or token.surface).strip()
    return bool(speak_text and _SPEAKABLE_RE.search(speak_text))


def assign_token_tts_ids(lines: list[LineItem]) -> dict[tuple[str, str], str]:
    """按全曲 lines[].tokens[] 出现顺序，对可发声分词按 (surface, reading) 去重并分配 t_001, t_002..."""
    key_to_tid: dict[tuple[str, str], str] = {}
    for line in lines:
        for tok in line.tokens:
            if not _is_speakable_token(tok):
                continue
            key = token_tts_key(tok)
            if key not in key_to_tid:
                key_to_tid[key] = f"t_{len(key_to_tid) + 1:03d}"
    return key_to_tid


def sync_tts_file_fields(
    lines: list[LineItem], vocab: dict[str, VocabItem], tts_dir: Path
) -> dict[str, int]:
    """严格按磁盘实际存在的 .opus 回写 vocab / line / token 的 tts_file，缺失则置空串 ""（防客户端 404）。"""
    present = 0
    missing = 0
    for vid, v in vocab.items():
        f = tts_dir / f"{vid}.opus"
        if f.is_file() and f.stat().st_size > 0:
            v.tts_file = f"tts/{vid}.opus"
            present += 1
        else:
            v.tts_file = ""
            missing += 1
    token_id_map = assign_token_tts_ids(lines)
    for line in lines:
        f = tts_dir / f"{line.id}.opus"
        if f.is_file() and f.stat().st_size > 0:
            line.tts_file = f"tts/{line.id}.opus"
            present += 1
        else:
            line.tts_file = ""
            missing += 1

        for tok in line.tokens:
            if not _is_speakable_token(tok):
                tok.tts_file = ""
                continue
            # 优先保留已存在且有效的原文件；否则按确定性分配的 t_xxx.opus 校验
            candidate_name = ""
            if tok.tts_file.strip():
                existing_name = Path(tok.tts_file.strip()).name
                existing_file = tts_dir / existing_name
                if existing_file.is_file() and existing_file.stat().st_size > 0:
                    candidate_name = existing_name
            if not candidate_name:
                tid = token_id_map.get(token_tts_key(tok), "")
                if tid:
                    f_tok = tts_dir / f"{tid}.opus"
                    if f_tok.is_file() and f_tok.stat().st_size > 0:
                        candidate_name = f"{tid}.opus"
            if candidate_name:
                tok.tts_file = f"tts/{candidate_name}"
                present += 1
            else:
                tok.tts_file = ""
                missing += 1
    return {"present": present, "missing": missing}

# 可注入的合成函数签名：(text, voice, rate, audio_out_path) -> None
SynthesizeFunc = Callable[[str, str, str, Path], Awaitable[None]]


@runtime_checkable
class TTSBackend(Protocol):
    """可插拔语音预渲染后端协议。"""

    name: str

    async def synthesize_to_file(self, text: str, voice: str, rate: str, output_path: Path) -> None: ...


async def _default_edge_tts_synthesize(text: str, voice: str, rate: str, mp3_path: Path) -> None:
    import edge_tts

    communicate = edge_tts.Communicate(text=text, voice=voice, rate=rate)
    await communicate.save(str(mp3_path))


class EdgeTTSBackend:
    """免费免 Key 的联网 Edge-TTS 后端。"""

    name: str = "edge_tts"

    def __init__(self, synthesize_fn: SynthesizeFunc | None = None) -> None:
        self._synth = synthesize_fn or _default_edge_tts_synthesize

    async def synthesize_to_file(self, text: str, voice: str, rate: str, output_path: Path) -> None:
        await self._synth(text, voice, rate, output_path)


def _parse_rate_to_speed(rate: str, base_speed: float = 1.0) -> float:
    """将 '-15%' / '+0%' 字符串换算为 sherpa-onnx speed 倍率。"""
    s = rate.strip().rstrip("%")
    try:
        pct = float(s)
        return max(0.5, min(2.0, base_speed * (1.0 + pct / 100.0)))
    except ValueError:
        return max(0.5, min(2.0, base_speed))


def _write_float32_wav(samples: np.ndarray, sample_rate: int, wav_path: Path) -> None:
    arr = np.clip(np.asarray(samples, dtype=np.float32), -1.0, 1.0)
    pcm16 = (arr * 32767.0).astype(np.int16)
    wav_path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(wav_path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(int(sample_rate))
        wf.writeframes(pcm16.tobytes())


class LocalONNXTTSBackend:
    """纯离线本地日语 ONNX TTS 后端（sherpa-onnx），模型外置至 {data_dir}/models/tts/。"""

    name: str = "local_onnx"

    def __init__(
        self,
        config: TTSConfig,
        *,
        data_dir: str | Path | None = None,
        onnx_synth_fn: Callable[[str, float, Path], None] | None = None,
    ) -> None:
        self._config = config
        self._data_dir = Path(data_dir) if data_dir else None
        self._onnx_synth_fn = onnx_synth_fn
        self._tts: Any = None
        self._load_lock = threading.Lock()
        self._infer_lock = threading.Lock()

    def resolve_model_dir(self) -> Path | None:
        if self._config.onnx_model_dir.strip():
            p = Path(self._config.onnx_model_dir.strip())
            return p if p.is_dir() else None
        if self._data_dir is not None:
            base = get_model_cache_paths(self._data_dir).tts_dir
            for cand in (base / "sherpa-onnx", base):
                if cand.is_dir() and list(cand.glob("*.onnx")):
                    return cand
        return None

    def is_available(self) -> bool:
        if self._onnx_synth_fn is not None:
            return True
        model_dir = self.resolve_model_dir()
        if model_dir is None:
            return False
        try:
            import sherpa_onnx  # noqa: F401

            return True
        except ImportError:
            return False

    def _ensure_loaded(self) -> Any:
        if self._tts is not None:
            return self._tts
        with self._load_lock:
            if self._tts is not None:
                return self._tts
            return self._load_model_locked()

    def preload(self) -> None:
        """在并发渲染前同步预加载模型，避免多线程同时加载（竞态）。"""
        if self._onnx_synth_fn is None:
            self._ensure_loaded()

    def _load_model_locked(self) -> Any:
        import sherpa_onnx

        model_dir = self.resolve_model_dir()
        if model_dir is None:
            expected = (
                get_model_cache_paths(self._data_dir).tts_dir / "sherpa-onnx"
                if self._data_dir is not None
                else Path("<data_dir>/models/tts/sherpa-onnx")
            )
            raise FileNotFoundError(
                f"未找到本地 sherpa-onnx 日语语音模型目录。请将日语 VITS ONNX 模型"
                f"（含 *.onnx、tokens.txt，可选 lexicon.txt / espeak-ng-data）放入 {expected}。"
                f"{JAPANESE_TTS_MODEL_HINT}"
            )
        onnx_files = sorted(model_dir.glob("*.onnx"))
        tokens_file = model_dir / "tokens.txt"
        if not onnx_files or not tokens_file.is_file():
            raise FileNotFoundError(
                f"本地 TTS 模型目录缺少 *.onnx 或 tokens.txt: {model_dir}。{JAPANESE_TTS_MODEL_HINT}"
            )
        lexicon_file = model_dir / "lexicon.txt"
        data_dir_espeak = model_dir / "espeak-ng-data"

        vits_cfg = sherpa_onnx.OfflineTtsVitsModelConfig(
            model=str(onnx_files[0]),
            tokens=str(tokens_file),
            lexicon=str(lexicon_file) if lexicon_file.is_file() else "",
            data_dir=str(data_dir_espeak) if data_dir_espeak.is_dir() else "",
        )
        model_cfg = sherpa_onnx.OfflineTtsModelConfig(vits=vits_cfg, num_threads=2)
        tts_cfg = sherpa_onnx.OfflineTtsConfig(model=model_cfg)
        self._tts = sherpa_onnx.OfflineTts(tts_cfg)
        return self._tts

    def _synthesize_sync(self, text: str, speed: float, wav_path: Path) -> None:
        if self._onnx_synth_fn is not None:
            self._onnx_synth_fn(text, speed, wav_path)
            return
        tts = self._ensure_loaded()
        # sherpa-onnx OfflineTts 实例线程安全性未保证：推理串行加锁
        with self._infer_lock:
            audio = tts.generate(text, sid=self._config.onnx_speaker_id, speed=speed)
        _write_float32_wav(np.asarray(audio.samples, dtype=np.float32), audio.sample_rate, wav_path)

    async def synthesize_to_file(self, text: str, voice: str, rate: str, output_path: Path) -> None:
        speed = _parse_rate_to_speed(rate, base_speed=self._config.onnx_speed)
        await asyncio.to_thread(self._synthesize_sync, text, speed, output_path)


async def _render_single_clip(
    text: str,
    opus_path: Path,
    *,
    voice: str,
    rate: str,
    ffmpeg_path: str,
    semaphore: asyncio.Semaphore,
    synthesize_fn: SynthesizeFunc,
    tmp_suffix: str = ".tmp.mp3",
    max_retries: int = 3,
) -> bool:
    """合成单条语音并转码为 .opus；已存在时跳过。"""
    if opus_path.is_file() and opus_path.stat().st_size > 0:
        return True
    cleaned = text.strip()
    if not cleaned:
        return False

    opus_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_audio = opus_path.with_suffix(tmp_suffix)

    async with semaphore:
        for attempt in range(1, max_retries + 1):
            try:
                await synthesize_fn(cleaned, voice, rate, tmp_audio)
                await asyncio.to_thread(
                    transcode_audio_to_opus,
                    tmp_audio,
                    opus_path,
                    bitrate="48k",
                    channels=1,
                    application="voip",
                    ffmpeg_path=ffmpeg_path,
                )
                return True
            except Exception as exc:
                logger.warning("TTS 生成失败 (%s, 第 %d/%d 次): %s", opus_path.name, attempt, max_retries, exc)
                if attempt < max_retries:
                    await asyncio.sleep(0.5 * attempt)
            finally:
                if tmp_audio.exists():
                    try:
                        tmp_audio.unlink()
                    except OSError:
                        pass
    return False


async def generate_tts_assets(
    lines: list[LineItem],
    vocab: dict[str, VocabItem],
    tts_dir: str | Path,
    config: TTSConfig,
    **kwargs: Any,
) -> dict[str, Any]:
    """并发预渲染词汇与逐句发音，结束后严格按磁盘实际存在的文件回写 tts_file（缺失为 ""）。"""
    try:
        return await _generate_tts_assets_impl(lines, vocab, tts_dir, config, **kwargs)
    finally:
        sync_tts_file_fields(lines, vocab, Path(tts_dir))


async def _generate_tts_assets_impl(
    lines: list[LineItem],
    vocab: dict[str, VocabItem],
    tts_dir: str | Path,
    config: TTSConfig,
    *,
    data_dir: str | Path | None = None,
    ffmpeg_path: str = "",
    synthesize_fn: SynthesizeFunc | None = None,
    local_onnx_backend: LocalONNXTTSBackend | None = None,
    offline_mode: bool = False,
    on_progress: Callable[[float, str], None] | None = None,
) -> dict[str, Any]:
    """并发预渲染所有去重词汇/分词（默认 -5% 清晰自然语速）与逐句慢速朗读（默认 -18%）的 .opus 文件。

    支持 provider = "edge_tts" | "local_onnx" | "auto"：
    - edge_tts: 仅使用 edge-tts；
    - local_onnx: 仅使用本地 sherpa-onnx 纯离线发音；
    - auto: 优先 edge_tts；若处于纯离线模式或 edge_tts 探测/合成失败，自动切换至 local_onnx。
    """
    out_dir = Path(tts_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    if not config.enabled:
        if on_progress:
            on_progress(1.0, "已跳过 TTS 预渲染")
        return {"total": 0, "succeeded": 0, "failed": 0}

    tasks_meta: list[tuple[str, Path, str]] = []
    for vid, v in vocab.items():
        speak_text = (v.reading or v.lemma).strip()
        filename = f"{vid}.opus"
        v.tts_file = f"tts/{filename}"
        tasks_meta.append((speak_text, out_dir / filename, config.vocab_rate))

    # 全曲分词按 (surface, reading) 去重生成 t_xxx.opus（原词实际唱法跟读）
    token_id_map = assign_token_tts_ids(lines)
    scheduled_tids: set[str] = set()
    for line in lines:
        for tok in line.tokens:
            if not _is_speakable_token(tok):
                tok.tts_file = ""
                continue
            key = token_tts_key(tok)
            tid = token_id_map[key]
            filename = f"{tid}.opus"
            tok.tts_file = f"tts/{filename}"
            if tid not in scheduled_tids:
                scheduled_tids.add(tid)
                speak_text = (tok.reading or tok.surface).strip()
                tasks_meta.append((speak_text, out_dir / filename, config.vocab_rate))

    for line in lines:
        filename = f"{line.id}.opus"
        line.tts_file = f"tts/{filename}"
        tasks_meta.append((line.original.strip(), out_dir / filename, config.line_rate))

    total = len(tasks_meta)
    if total == 0:
        if on_progress:
            on_progress(1.0, "无需要生成的 TTS 语音")
        return {"total": 0, "succeeded": 0, "failed": 0}

    edge_backend = EdgeTTSBackend(synthesize_fn=synthesize_fn)
    onnx_backend = local_onnx_backend or LocalONNXTTSBackend(config, data_dir=data_dir)

    active_provider = config.provider
    if active_provider == "auto":
        active_provider = "local_onnx" if offline_mode else "edge_tts"

    # 若显式要求 local_onnx 或离线 auto，检查本地 ONNX 是否可用
    if active_provider == "local_onnx" and not onnx_backend.is_available():
        msg = (
            "未检测到本地 sherpa-onnx 日语模型或依赖，已跳过离线 TTS 预渲染"
            "（不影响歌曲包生成；可安装 local-tts 扩展组并放入模型后重试）。"
        )
        logger.warning(msg)
        if on_progress:
            on_progress(1.0, msg)
        return {"total": total, "succeeded": 0, "failed": total}

    semaphore = asyncio.Semaphore(
        max(1, config.max_concurrency if active_provider == "edge_tts" else 2)
    )

    if on_progress:
        label = f"edge-tts ({config.voice})" if active_provider == "edge_tts" else "local_onnx (纯离线)"
        on_progress(0.02, f"正在并发预渲染 {total} 条语音 ({label})...")

    # 若为 auto 且先尝试 edge_tts：挑首条尚未存在于磁盘的条目试探网络连通性，
    # 若网络失败且 local_onnx 可用则无缝切换（避免升级复用场景下首个已存在文件跳过探测）
    provider_used = active_provider
    remaining_tasks = list(tasks_meta)
    completed = 0
    succeeded = 0
    failed = 0

    probe_idx = next(
        (
            idx
            for idx, (t, p, _) in enumerate(tasks_meta)
            if t.strip() and not (p.is_file() and p.stat().st_size > 0)
        ),
        None,
    )

    if config.provider == "auto" and active_provider == "edge_tts" and probe_idx is not None:
        first_text, first_path, first_rate = tasks_meta[probe_idx]
        ok = await _render_single_clip(
            first_text,
            first_path,
            voice=config.voice,
            rate=first_rate,
            ffmpeg_path=ffmpeg_path,
            semaphore=semaphore,
            synthesize_fn=edge_backend.synthesize_to_file,
            tmp_suffix=".tmp.mp3",
            max_retries=2,
        )
        if ok:
            completed = 1
            succeeded = 1
            remaining_tasks = [item for idx, item in enumerate(tasks_meta) if idx != probe_idx]
        elif onnx_backend.is_available():
            logger.warning("edge-tts 不可用（可能已断网），auto 模式自动切换为 local_onnx 离线发音。")
            provider_used = "local_onnx"
            semaphore = asyncio.Semaphore(2)
            remaining_tasks = list(tasks_meta)  # 探测失败条也改由 local_onnx 重新渲染
        else:
            completed = 1
            failed = 1
            remaining_tasks = [item for idx, item in enumerate(tasks_meta) if idx != probe_idx]

    active_synth = (
        edge_backend.synthesize_to_file
        if provider_used == "edge_tts"
        else onnx_backend.synthesize_to_file
    )
    tmp_suffix = ".tmp.mp3" if provider_used == "edge_tts" else ".tmp.wav"

    if provider_used == "local_onnx":
        # 先同步预加载一次模型，避免并发线程同时加载（竞态）
        try:
            await asyncio.to_thread(onnx_backend.preload)
        except Exception as exc:  # noqa: BLE001
            logger.warning("本地 TTS 模型预加载失败，将跳过离线发音渲染: %s", exc)
            if on_progress:
                on_progress(1.0, f"本地 TTS 模型加载失败：{exc}")
            return {"total": total, "succeeded": 0, "failed": total}

    async def _run_item(text: str, opus_path: Path, rate: str) -> None:
        nonlocal completed, succeeded, failed
        ok = await _render_single_clip(
            text,
            opus_path,
            voice=config.voice,
            rate=rate,
            ffmpeg_path=ffmpeg_path,
            semaphore=semaphore,
            synthesize_fn=active_synth,
            tmp_suffix=tmp_suffix,
        )
        completed += 1
        if ok:
            succeeded += 1
        else:
            failed += 1
        if on_progress and (completed % 3 == 0 or completed == total):
            on_progress(
                completed / total,
                f"正在预渲染发音 ({completed}/{total})...",
            )

    await asyncio.gather(*(_run_item(t, p, r) for t, p, r in remaining_tasks))

    if on_progress:
        on_progress(1.0, f"语音预渲染完成（{provider_used}，成功 {succeeded}/{total}）")

    return {
        "total": total,
        "succeeded": succeeded,
        "failed": failed,
    }
