"""Step 3b & 4.5: 可插拔听写与强制对齐后端（LocalWhisper / CloudWhisper / SyncedLyricsOrEstimate）。"""

from __future__ import annotations

import gc
import logging
import re
from dataclasses import dataclass, field
from pathlib import Path
from statistics import median
from typing import Callable, Protocol, runtime_checkable

import httpx
from rapidfuzz import fuzz

from core import ensure_cuda_dll_paths
from core.lyrics_fetcher import RawLyricLine, TimedWord
from core.models import (
    AlignmentQuality,
    CloudAudioConfig,
    EngineConfig,
    TokenItem,
    WhisperConfig,
)

logger = logging.getLogger(__name__)

_PUNCT_RE = re.compile(r"[\s\u3000、。,.!?！？「」『』（）()・\-~〜♪♫\"'`]+")
LYRICS_DURATION_MISMATCH_THRESHOLD_MS = 30_000
LYRICS_DURATION_MISMATCH_RATIO = 0.72


@dataclass
class LyricsDurationCheck:
    """歌词总跨度与音频总时长一致性统计。"""

    lyrics_duration_mismatch: bool
    lyrics_span_ms: int
    audio_duration_ms: int


def detect_lyrics_duration_mismatch(
    drafts: list[AlignedLineDraft],
    audio_duration_ms: int,
    *,
    threshold_ms: int = LYRICS_DURATION_MISMATCH_THRESHOLD_MS,
    max_span_ratio: float = LYRICS_DURATION_MISMATCH_RATIO,
) -> LyricsDurationCheck:
    """检测歌词总跨度是否显著短于音频总时长（如 Game size 歌词配全曲完整音频）。

    同时满足「差值 > 30000ms」且「歌词总跨度 < 音频总时长 * 0.72」才判定为不匹配，
    避免含长前奏/长尾奏/长间奏的正常完整版歌曲被误报。
    """
    safe_audio_ms = max(0, int(audio_duration_ms))
    if not drafts:
        return LyricsDurationCheck(
            lyrics_duration_mismatch=False,
            lyrics_span_ms=0,
            audio_duration_ms=safe_audio_ms,
        )
    lyrics_end_ms = max(d.end_ms for d in drafts)
    mismatch = (
        safe_audio_ms > 0
        and lyrics_end_ms > 0
        and (safe_audio_ms - lyrics_end_ms) > threshold_ms
        and lyrics_end_ms < (safe_audio_ms * max_span_ratio)
    )
    return LyricsDurationCheck(
        lyrics_duration_mismatch=mismatch,
        lyrics_span_ms=max(0, lyrics_end_ms),
        audio_duration_ms=safe_audio_ms,
    )


def _group_whisper_segments(whisper_words: list[WhisperWord]) -> list[tuple[int, int, str]]:
    """将 Whisper 词流聚合为短句片段，用于偏移估算与尾句锚点匹配。"""
    if not whisper_words:
        return []
    segments: list[tuple[int, int, str]] = []
    seg_start = whisper_words[0].start_ms
    seg_end = whisper_words[0].end_ms
    seg_buf = [whisper_words[0].text]

    for w in whisper_words[1:]:
        if w.start_ms - seg_end > 700 or len("".join(seg_buf)) > 24:
            segments.append((seg_start, seg_end, _normalize_text("".join(seg_buf))))
            seg_start = w.start_ms
            seg_buf = [w.text]
        else:
            seg_buf.append(w.text)
        seg_end = max(seg_end, w.end_ms)
    segments.append((seg_start, seg_end, _normalize_text("".join(seg_buf))))
    return segments


@dataclass
class WhisperWord:
    """Whisper 纯人声词级识别结果。"""

    text: str
    start_ms: int
    end_ms: int


@dataclass
class AlignedLineDraft:
    """Step 3b 产出的单句对齐草稿（送入解析器前）。"""

    id: str
    start_ms: int
    end_ms: int
    original: str
    whisper_heard: str = ""
    reference_translation: str = ""
    yrc_words: list[TimedWord] = field(default_factory=list)
    ruby_hints: list[tuple[str, str]] = field(default_factory=list)


@runtime_checkable
class AlignmentBackend(Protocol):
    """可插拔听写与对齐后端协议。"""

    uses_gpu_vram: bool

    def transcribe_vocals(
        self,
        vocals_audio: str | Path,
        *,
        language: str = "ja",
        on_progress: Callable[[float, str], None] | None = None,
    ) -> list[WhisperWord]: ...

    def unload(self) -> None: ...


def _normalize_text(text: str) -> str:
    return _PUNCT_RE.sub("", text).lower()


def _estimate_mora_weight(text: str) -> float:
    """估算日语词片的拍数权重（用于无逐词时间轴时的平滑时间分配）。"""
    clean = _normalize_text(text)
    if not clean:
        return 0.5
    small_kana = set("ゃゅょぁぃぅぇぉャュョァィゥェォ")
    weight = 0.0
    for ch in clean:
        weight += 0.35 if ch in small_kana else 1.0
    return max(weight, 0.5)


def infer_alignment_quality(
    lyric_lines: list[RawLyricLine],
    whisper_words: list[WhisperWord],
) -> AlignmentQuality:
    """根据是否存在 Whisper 词流以及歌词原生时间戳，判定本曲对齐质量等级。"""
    if whisper_words:
        return "aligned"
    if lyric_lines and all(ln.start_ms is not None for ln in lyric_lines):
        return "synced_lyrics"
    return "unaligned_estimate"


def estimate_mv_offset_ms(
    lyric_lines: list[RawLyricLine],
    whisper_words: list[WhisperWord],
) -> int:
    """估算 B 站 MV 音频相对于官方 LRC/YRC 歌词的全局时间偏移（正值表示 MV 片头更长）。"""
    timed_lines = [ln for ln in lyric_lines if ln.start_ms is not None]
    if not timed_lines or not whisper_words:
        return 0

    segments: list[tuple[int, int, str]] = []
    seg_start = whisper_words[0].start_ms
    seg_end = whisper_words[0].end_ms
    seg_buf = [whisper_words[0].text]

    for w in whisper_words[1:]:
        if w.start_ms - seg_end > 700 or len("".join(seg_buf)) > 24:
            segments.append((seg_start, seg_end, _normalize_text("".join(seg_buf))))
            seg_start = w.start_ms
            seg_buf = [w.text]
        else:
            seg_buf.append(w.text)
        seg_end = max(seg_end, w.end_ms)
    segments.append((seg_start, seg_end, _normalize_text("".join(seg_buf))))

    candidate_offsets: list[int] = []
    sample_lines = timed_lines[: min(16, len(timed_lines))]
    for ln in sample_lines:
        assert ln.start_ms is not None
        norm_ln = _normalize_text(ln.text)
        if len(norm_ln) < 3:
            continue
        best_score = 0.0
        best_seg_start: int | None = None
        for seg_s, _, seg_txt in segments:
            if not seg_txt:
                continue
            delta = seg_s - ln.start_ms
            if not (-20_000 <= delta <= 45_000):
                continue
            score = fuzz.partial_ratio(norm_ln, seg_txt)
            if score > best_score:
                best_score = score
                best_seg_start = seg_s
        if best_score >= 60.0 and best_seg_start is not None:
            candidate_offsets.append(best_seg_start - ln.start_ms)

    if len(candidate_offsets) >= 2:
        return int(round(median(candidate_offsets)))

    if timed_lines[0].start_ms is not None:
        first_delta = whisper_words[0].start_ms - timed_lines[0].start_ms
        if -15_000 <= first_delta <= 35_000:
            return int(first_delta)
    return 0


def _collect_whisper_text_in_window(
    whisper_words: list[WhisperWord],
    start_ms: int,
    end_ms: int,
    margin_ms: int = 300,
) -> str:
    """收集落在指定时间窗内的 Whisper 实际听写唱词。"""
    picked = [
        w.text
        for w in whisper_words
        if w.end_ms >= start_ms - margin_ms and w.start_ms <= end_ms + margin_ms
    ]
    return "".join(picked).strip()


def align_lines(
    lyric_lines: list[RawLyricLine],
    whisper_words: list[WhisperWord],
    duration_ms: int,
) -> tuple[list[AlignedLineDraft], int]:
    """Step 3b: 将歌词行与 Whisper 纯人声词流对齐，返回 (对齐句草稿列表, 估算偏移毫秒)。"""
    # 情况 0：无任何外部歌词，直接将 Whisper 听写分句
    if not lyric_lines:
        if not whisper_words:
            return [], 0
        drafts: list[AlignedLineDraft] = []
        buf: list[WhisperWord] = [whisper_words[0]]
        for w in whisper_words[1:]:
            if w.start_ms - buf[-1].end_ms > 900 or len("".join(x.text for x in buf)) >= 22:
                text = "".join(x.text for x in buf).strip()
                if text:
                    idx = len(drafts) + 1
                    drafts.append(
                        AlignedLineDraft(
                            id=f"l_{idx:03d}",
                            start_ms=buf[0].start_ms,
                            end_ms=buf[-1].end_ms,
                            original=text,
                            whisper_heard=text,
                        )
                    )
                buf = [w]
            else:
                buf.append(w)
        if buf:
            text = "".join(x.text for x in buf).strip()
            if text:
                idx = len(drafts) + 1
                drafts.append(
                    AlignedLineDraft(
                        id=f"l_{idx:03d}",
                        start_ms=buf[0].start_ms,
                        end_ms=buf[-1].end_ms,
                        original=text,
                        whisper_heard=text,
                    )
                )
        return drafts, 0

    has_timestamps = all(ln.start_ms is not None for ln in lyric_lines)
    if has_timestamps:
        offset_ms = estimate_mv_offset_ms(lyric_lines, whisper_words)
        drafts = []
        for idx, ln in enumerate(lyric_lines, start=1):
            assert ln.start_ms is not None
            raw_end = ln.end_ms if ln.end_ms is not None else ln.start_ms + 3500
            # 防止异常 LRC（尤其是 Game size 歌词配完整音频时）把尾句硬拉扯到整首歌末尾
            if not ln.yrc_words and (raw_end - ln.start_ms) > LYRICS_DURATION_MISMATCH_THRESHOLD_MS:
                raw_end = ln.start_ms + 10_000
            start_ms = max(0, min(duration_ms, ln.start_ms + offset_ms))
            end_ms = max(start_ms + 300, min(duration_ms, raw_end + offset_ms))
            shifted_yrc = [
                TimedWord(
                    text=w.text,
                    start_ms=max(0, min(duration_ms, w.start_ms + offset_ms)),
                    end_ms=max(0, min(duration_ms, w.end_ms + offset_ms)),
                )
                for w in ln.yrc_words
            ]
            heard = _collect_whisper_text_in_window(whisper_words, start_ms, end_ms)
            drafts.append(
                AlignedLineDraft(
                    id=f"l_{idx:03d}",
                    start_ms=start_ms,
                    end_ms=end_ms,
                    original=ln.text,
                    whisper_heard=heard,
                    reference_translation=ln.translation,
                    yrc_words=shifted_yrc,
                    ruby_hints=list(ln.ruby_hints),
                )
            )
        # 确保严格单调不反转
        for i in range(1, len(drafts)):
            if drafts[i].start_ms < drafts[i - 1].start_ms:
                drafts[i].start_ms = drafts[i - 1].end_ms
            if drafts[i].end_ms < drafts[i].start_ms:
                drafts[i].end_ms = min(duration_ms, drafts[i].start_ms + 500)
        return drafts, offset_ms

    # 情况 2：无时间戳纯文本歌词，按日语假名拍数权重映射到活跃语音区间或全曲占位区间
    weights = [_estimate_mora_weight(ln.text) for ln in lyric_lines]
    total_w = sum(weights) or 1.0

    if whisper_words:
        vocal_start = whisper_words[0].start_ms
        vocal_end = max(whisper_words[-1].end_ms, vocal_start + 1000)

        # 若为片段版（Game size）纯文本歌词配全曲音频，尝试用尾句在 Whisper 片段中定位真实结束点，
        # 避免把尾句硬拉扯到整首歌末尾造成全段漂移。
        tail_norm = next(
            (_normalize_text(ln.text) for ln in reversed(lyric_lines) if len(_normalize_text(ln.text)) >= 3),
            "",
        )
        if tail_norm:
            segments = _group_whisper_segments(whisper_words)
            best_score = 0.0
            best_end: int | None = None
            for _, seg_e, seg_txt in segments:
                if not seg_txt or seg_e <= vocal_start:
                    continue
                score = fuzz.partial_ratio(tail_norm, seg_txt)
                if score > best_score:
                    best_score = score
                    best_end = seg_e
            if (
                best_score >= 65.0
                and best_end is not None
                and (vocal_end - best_end) > LYRICS_DURATION_MISMATCH_THRESHOLD_MS
            ):
                vocal_end = max(best_end, vocal_start + len(lyric_lines) * 500)
    else:
        # lite_single 无 Whisper 时：长音频保留 5% 片头/片尾余量生成平滑占位轴
        if duration_ms >= 10_000:
            vocal_start = int(round(duration_ms * 0.05))
            vocal_end = int(round(duration_ms * 0.95))
        else:
            vocal_start = 0
            vocal_end = max(duration_ms, 1000)

    # 兜底限幅：若句数明显偏少（疑似 Game size 歌词）而目标区间远超合理唱完时长，停止硬拉扯
    max_reasonable_span = max(len(lyric_lines) * 6000, int(round(total_w * 550)))
    if (
        len(lyric_lines) >= 4
        and (vocal_end - vocal_start) - max_reasonable_span > LYRICS_DURATION_MISMATCH_THRESHOLD_MS
    ):
        vocal_end = vocal_start + max_reasonable_span

    total_span = max(vocal_end - vocal_start, len(lyric_lines) * 500)

    drafts = []
    cursor = float(vocal_start)
    for idx, (ln, w) in enumerate(zip(lyric_lines, weights), start=1):
        span = total_span * (w / total_w)
        s_ms = int(round(cursor))
        e_ms = int(round(min(max(duration_ms, vocal_end), cursor + span)))
        if e_ms <= s_ms:
            e_ms = min(max(duration_ms, s_ms + 300), s_ms + 300)
        cursor += span
        heard = _collect_whisper_text_in_window(whisper_words, s_ms, e_ms)
        drafts.append(
            AlignedLineDraft(
                id=f"l_{idx:03d}",
                start_ms=s_ms,
                end_ms=e_ms,
                original=ln.text,
                whisper_heard=heard,
                reference_translation=ln.translation,
                ruby_hints=list(ln.ruby_hints),
            )
        )
    return drafts, 0


def align_tokens_for_line(
    line_draft: AlignedLineDraft,
    tokens: list[TokenItem],
    whisper_words: list[WhisperWord],
) -> list[TokenItem]:
    """Step 4.5: 为切分好的词片分配精确逐词 [start_ms, end_ms]。"""
    if not tokens:
        return tokens

    # 1. 优先用 YRC 逐字轴
    if line_draft.yrc_words:
        char_times: list[tuple[int, int]] = []
        for yw in line_draft.yrc_words:
            n = max(len(yw.text), 1)
            step = (yw.end_ms - yw.start_ms) / n
            for i in range(n):
                cs = int(round(yw.start_ms + i * step))
                ce = int(round(yw.start_ms + (i + 1) * step))
                char_times.append((cs, max(cs, ce)))

        if char_times:
            pos = 0
            total_chars = len(char_times)
            prev_end = line_draft.start_ms
            for tok in tokens:
                length = max(len(tok.surface), 1)
                start_idx = min(pos, total_chars - 1)
                end_idx = min(pos + length - 1, total_chars - 1)
                s_ms = max(prev_end, char_times[start_idx][0])
                e_ms = max(s_ms, char_times[end_idx][1])
                tok.start_ms = s_ms
                tok.end_ms = min(max(e_ms, s_ms), max(line_draft.end_ms, e_ms))
                prev_end = tok.end_ms
                pos += length
            return tokens

    # 2. 其次用该句区间内的 Whisper 词级时间窗确定真实起止边界
    in_window = [
        w
        for w in whisper_words
        if w.end_ms >= line_draft.start_ms - 150 and w.start_ms <= line_draft.end_ms + 150
    ]
    eff_start = line_draft.start_ms
    eff_end = max(line_draft.end_ms, eff_start + len(tokens) * 50)
    if in_window:
        eff_start = max(line_draft.start_ms, min(in_window[0].start_ms, line_draft.end_ms))
        eff_end = min(line_draft.end_ms, max(in_window[-1].end_ms, eff_start + 200))
        if eff_end <= eff_start:
            eff_start, eff_end = line_draft.start_ms, max(line_draft.end_ms, line_draft.start_ms + 200)

    # 3. 按假名拍数权重分配
    weights = [_estimate_mora_weight(t.reading or t.surface) for t in tokens]
    total_w = sum(weights) or 1.0
    span = max(eff_end - eff_start, 1)
    cursor = float(eff_start)
    for tok, w in zip(tokens, weights):
        dur = span * (w / total_w)
        s_ms = int(round(cursor))
        e_ms = int(round(cursor + dur))
        tok.start_ms = s_ms
        tok.end_ms = max(s_ms, e_ms)
        cursor += dur

    tokens[-1].end_ms = max(tokens[-1].start_ms, eff_end)
    return tokens


class VocalAligner:
    """可复用的本地 faster-whisper 纯人声听写与对齐器（按硬件自动选 CUDA/CPU 与模型尺寸）。"""

    def __init__(self, config: WhisperConfig, *, force_cpu: bool = False) -> None:
        self._config = config
        self._force_cpu = force_cpu
        self._model = None
        self.uses_gpu_vram: bool = (not force_cpu) and config.device.startswith("cuda")

    def _resolve_device_and_model(self) -> tuple[str, str, str]:
        use_cuda = False
        if not self._force_cpu and self._config.device.startswith("cuda"):
            try:
                import torch

                use_cuda = torch.cuda.is_available()
            except Exception:
                use_cuda = False

        if use_cuda:
            return "cuda", self._config.compute_type, self._config.model_size

        # CPU 模式下若仍是默认的 large-v3-turbo，自动降至 small + int8 保障可用速度
        model_size = self._config.model_size
        if model_size == "large-v3-turbo":
            model_size = "small"
        return "cpu", "int8", model_size

    def _ensure_loaded(self) -> None:
        if self._model is not None:
            return
        ensure_cuda_dll_paths()
        from faster_whisper import WhisperModel

        device, compute_type, model_size = self._resolve_device_and_model()
        self.uses_gpu_vram = device == "cuda"

        logger.info(
            "正在加载 faster-whisper 模型 %s (device=%s, compute_type=%s)...",
            model_size,
            device,
            compute_type,
        )
        self._model = WhisperModel(
            model_size,
            device=device,
            compute_type=compute_type,
        )

    def transcribe_vocals(
        self,
        vocals_audio: str | Path,
        *,
        language: str = "ja",
        on_progress: Callable[[float, str], None] | None = None,
    ) -> list[WhisperWord]:
        """在纯人声轨上提取带毫秒时间戳的词级听写结果。"""
        self._ensure_loaded()
        assert self._model is not None

        if on_progress:
            on_progress(0.1, "正在使用本地 Whisper 进行纯人声听写...")

        segments, info = self._model.transcribe(
            str(vocals_audio),
            language=language,
            word_timestamps=True,
            vad_filter=True,
            beam_size=5,
            condition_on_previous_text=False,
        )

        total_dur = max(float(getattr(info, "duration", 0.0) or 0.0), 1.0)
        words: list[WhisperWord] = []
        for seg in segments:
            if seg.words:
                for w in seg.words:
                    text = (w.word or "").strip()
                    if not text:
                        continue
                    words.append(
                        WhisperWord(
                            text=text,
                            start_ms=max(0, int(round(w.start * 1000))),
                            end_ms=max(0, int(round(w.end * 1000))),
                        )
                    )
            elif (seg.text or "").strip():
                words.append(
                    WhisperWord(
                        text=seg.text.strip(),
                        start_ms=max(0, int(round(seg.start * 1000))),
                        end_ms=max(0, int(round(seg.end * 1000))),
                    )
                )
            if on_progress:
                ratio = min(0.95, max(0.1, float(seg.end) / total_dur))
                on_progress(ratio, "正在对齐纯人声时间轴...")

        if on_progress:
            on_progress(1.0, f"纯人声听写完成（识别 {len(words)} 个词片）")
        return words

    def unload(self) -> None:
        """卸载 Whisper 模型并释放显存。"""
        if self._model is not None:
            del self._model
            self._model = None
        gc.collect()
        try:
            import torch

            if torch.cuda.is_available():
                torch.cuda.empty_cache()
                torch.cuda.ipc_collect()
        except Exception:
            pass


class CloudWhisperAligner:
    """云端 OpenAI 兼容 Audio Transcriptions API 对齐后端（零本地模型）。"""

    uses_gpu_vram: bool = False

    def __init__(
        self,
        config: CloudAudioConfig,
        *,
        http_client: httpx.Client | None = None,
    ) -> None:
        self._config = config
        self._http_client = http_client

    def transcribe_vocals(
        self,
        vocals_audio: str | Path,
        *,
        language: str = "ja",
        on_progress: Callable[[float, str], None] | None = None,
    ) -> list[WhisperWord]:
        if not self._config.whisper_api_key.strip():
            raise ValueError(
                "未配置云端 Whisper API Key（cloud_audio.whisper_api_key 或环境变量 UTAE_WHISPER_API_KEY）。"
            )

        audio_path = Path(vocals_audio)
        if on_progress:
            on_progress(0.15, f"正在调用云端 Whisper ({self._config.whisper_model}) 听写纯人声...")

        url = f"{self._config.whisper_base_url.rstrip('/')}/audio/transcriptions"
        headers = {"Authorization": f"Bearer {self._config.whisper_api_key}"}

        owns_client = self._http_client is None
        client = self._http_client or httpx.Client(timeout=self._config.timeout_seconds)
        try:
            with open(audio_path, "rb") as f:
                resp = client.post(
                    url,
                    headers=headers,
                    data={
                        "model": self._config.whisper_model,
                        "language": language,
                        "response_format": "verbose_json",
                        "timestamp_granularities[]": ["word"],
                    },
                    files={"file": (audio_path.name, f, "audio/ogg")},
                )
            resp.raise_for_status()
            payload = resp.json()
        finally:
            if owns_client:
                client.close()

        words: list[WhisperWord] = []
        raw_words = payload.get("words") or []
        if raw_words:
            for item in raw_words:
                txt = str(item.get("word") or item.get("text") or "").strip()
                if not txt:
                    continue
                s_ms = max(0, int(round(float(item.get("start", 0.0)) * 1000)))
                e_ms = max(s_ms, int(round(float(item.get("end", 0.0)) * 1000)))
                words.append(WhisperWord(text=txt, start_ms=s_ms, end_ms=e_ms))
        else:
            for seg in payload.get("segments") or []:
                txt = str(seg.get("text") or "").strip()
                if not txt:
                    continue
                s_ms = max(0, int(round(float(seg.get("start", 0.0)) * 1000)))
                e_ms = max(s_ms, int(round(float(seg.get("end", 0.0)) * 1000)))
                words.append(WhisperWord(text=txt, start_ms=s_ms, end_ms=e_ms))

        if on_progress:
            on_progress(1.0, f"云端 Whisper 听写完成（识别 {len(words)} 个词片）")
        return words

    def unload(self) -> None:
        return None


class SyncedLyricsOrEstimateAligner:
    """极简零模型对齐器（lite_single）：不执行 Whisper，保留原生时间轴或按拍数估算占位轴。"""

    uses_gpu_vram: bool = False

    def transcribe_vocals(
        self,
        vocals_audio: str | Path,
        *,
        language: str = "ja",
        on_progress: Callable[[float, str], None] | None = None,
    ) -> list[WhisperWord]:
        if on_progress:
            on_progress(1.0, "极简模式：跳过 Whisper，使用歌词原生轴或拍数占位轴")
        return []

    def unload(self) -> None:
        return None


def create_alignment_backend(
    config: EngineConfig,
    *,
    audio_profile: str | None = None,
) -> AlignmentBackend:
    """根据 audio_profile 创建对应的对齐后端实例。"""
    profile = audio_profile or config.audio_profile
    if profile == "local_cuda":
        return VocalAligner(config.whisper, force_cpu=False)
    if profile in {"local_directml", "local_cpu"}:
        return VocalAligner(config.whisper, force_cpu=True)
    if profile == "cloud_full":
        return CloudWhisperAligner(config.cloud_audio)
    if profile == "lite_single":
        return SyncedLyricsOrEstimateAligner()
    raise ValueError(f"不支持的 audio_profile: {profile}")
