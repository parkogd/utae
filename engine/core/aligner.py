"""Step 3b & 4.5: 可插拔听写与强制对齐后端（LocalWhisper / CloudWhisper / SyncedLyricsOrEstimate）。"""

from __future__ import annotations

import difflib
import gc
import logging
import re
import unicodedata
from dataclasses import dataclass, field
from pathlib import Path
from statistics import median
from typing import Any, Callable, Protocol, Sequence, runtime_checkable

import httpx
from rapidfuzz import fuzz

from core import ensure_cuda_dll_paths
from core.lyrics_fetcher import RawLyricLine, TimedWord
from core.model_cache import ensure_whisper_model_cached
from core.models import (
    AlignmentQuality,
    CloudAudioConfig,
    EngineConfig,
    TokenItem,
    WhisperConfig,
)

logger = logging.getLogger(__name__)

_PUNCT_RE = re.compile(r"[\s\u3000、。,.!?！？「」『』（）()・\-~〜♪♫\"'`]+")
_SMALL_KANA = set("ゃゅょぁぃぅぇぉゎヵヶャュョァィゥェォヮ")
_MORA_UNIT_KANA = set("っッんンー")
_KAKASI_CHECKED = False
_KAKASI_OBJ: Any = None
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


def detect_lyrics_whisper_language(lines: Sequence[RawLyricLine]) -> str | None:
    """根据歌词文本自动判定 Whisper 解码语种（ja / en / None 自动检测）。

    规则：
    - 若包含日文平假名/片假名（\\u3040-\\u309f / \\u30a0-\\u30ff）>= 3 个，返回 "ja"；
    - 否则若拉丁字母（A-Za-z）占全部字母/汉字数 >= 60% 且数量 >= 10，返回 "en"；
    - 否则返回 None（由 Whisper 自动检测语种，如纯中文/韩语歌）。
    """
    kana_count = 0
    latin_count = 0
    letter_or_cjk_count = 0
    for ln in lines:
        text = ln.text or ""
        for ch in text:
            if ("\u3040" <= ch <= "\u309f") or ("\u30a0" <= ch <= "\u30ff"):
                kana_count += 1
                letter_or_cjk_count += 1
            elif ("A" <= ch <= "Z") or ("a" <= ch <= "z"):
                latin_count += 1
                letter_or_cjk_count += 1
            elif ch.isalpha():
                letter_or_cjk_count += 1

    if kana_count >= 3:
        return "ja"
    if (
        letter_or_cjk_count > 0
        and latin_count >= 10
        and (latin_count / letter_or_cjk_count) >= 0.60
    ):
        return "en"
    return None


@runtime_checkable
class AlignmentBackend(Protocol):
    """可插拔听写与对齐后端协议。"""

    uses_gpu_vram: bool

    def transcribe_vocals(
        self,
        vocals_audio: str | Path,
        *,
        language: str | None = "ja",
        on_progress: Callable[[float, str], None] | None = None,
    ) -> list[WhisperWord]: ...

    def unload(self) -> None: ...


def _kata_to_hira(text: str) -> str:
    """将全角片假名（ァ-ヶ）统一转为平假名（ぁ-ゖ），保留长音符与其余字符。"""
    out: list[str] = []
    for ch in text:
        code = ord(ch)
        if 0x30A1 <= code <= 0x30F6:
            out.append(chr(code - 0x60))
        else:
            out.append(ch)
    return "".join(out)


def _get_kakasi() -> Any:
    """惰性可选加载 pykakasi，不可用时返回 None 安全降级。"""
    global _KAKASI_CHECKED, _KAKASI_OBJ
    if not _KAKASI_CHECKED:
        _KAKASI_CHECKED = True
        try:
            import pykakasi  # type: ignore[import-untyped]

            _KAKASI_OBJ = pykakasi.kakasi()
        except Exception:  # noqa: BLE001
            _KAKASI_OBJ = None
    return _KAKASI_OBJ


def _normalize_text(text: str) -> str:
    nfkc = unicodedata.normalize("NFKC", text)
    hira = _kata_to_hira(nfkc)
    return _PUNCT_RE.sub("", hira).lower()


def _to_hiragana_norm(text: str) -> str:
    """优先借 pykakasi 将含汉字文本转为规范化平假名；不可用时退回 _normalize_text。"""
    if not text:
        return ""
    kks = _get_kakasi()
    if kks is None:
        return _normalize_text(text)
    try:
        converted = "".join(str(item.get("hira", "")) for item in kks.convert(text))
        return _normalize_text(converted)
    except Exception:  # noqa: BLE001
        return _normalize_text(text)


def _has_kanji(text: str) -> bool:
    return any(("\u4e00" <= ch <= "\u9fff") or ("\u3400" <= ch <= "\u4dbf") or ch == "々" for ch in text)


def _estimate_mora_weight(text: str, reading: str = "") -> float:
    """估算日语词片的拍数权重（优先按读音计拍，兼容无读音与无 pykakasi 环境）。"""
    source = reading.strip()
    if not source:
        if _has_kanji(text) and _get_kakasi() is not None:
            try:
                source = "".join(str(item.get("hira", "")) for item in _get_kakasi().convert(text))
            except Exception:  # noqa: BLE001
                source = text
        else:
            source = text

    clean = _PUNCT_RE.sub("", unicodedata.normalize("NFKC", source))
    if not clean:
        return 0.5

    weight = 0.0
    for ch in clean:
        if ch in _MORA_UNIT_KANA:
            weight += 1.0
        elif ch in _SMALL_KANA:
            weight += 0.35
        elif ("\u3040" <= ch <= "\u30ff"):
            weight += 1.0
        elif ("\u4e00" <= ch <= "\u9fff") or ("\u3400" <= ch <= "\u4dbf") or ch == "々":
            weight += 1.8
        elif ch.isascii() and ch.isalpha():
            weight += 0.5
        else:
            weight += 1.0
    return max(weight, 0.5)


def infer_alignment_quality(
    lyric_lines: list[RawLyricLine],
    whisper_words: list[WhisperWord],
    line_count: int = 0,
) -> AlignmentQuality:
    """根据 Whisper 词流覆盖率以及歌词原生时间戳，判定本曲对齐质量等级。"""
    has_enough_whisper = bool(whisper_words)
    if has_enough_whisper and line_count > 0:
        min_required = min(line_count, max(2, int(line_count * 0.4)))
        if len(whisper_words) < min_required:
            has_enough_whisper = False

    if has_enough_whisper:
        return "aligned"
    if lyric_lines and all(ln.start_ms is not None for ln in lyric_lines):
        return "synced_lyrics"
    return "unaligned_estimate"


def _fuzzy_pair_score(a_norm: str, a_hira: str, b_norm: str, b_hira: str) -> float:
    """综合规范化文本与平假名文本计算 partial_ratio，缓解汉字/假名写法差异。"""
    score = float(fuzz.partial_ratio(a_norm, b_norm)) if a_norm and b_norm else 0.0
    if a_hira and b_hira and (a_hira != a_norm or b_hira != b_norm):
        score = max(score, float(fuzz.partial_ratio(a_hira, b_hira)))
    return score


def _dense_cluster_median(values: list[int], radius_ms: int = 1500) -> int:
    """选取 ±radius_ms 窗口内密度最大簇的内点中位数，过滤孤立误匹配离群点。"""
    if len(values) == 1:
        return int(values[0])
    best_cluster: list[int] = []
    best_span = 10**12
    for center in values:
        cluster = [v for v in values if abs(v - center) <= radius_ms]
        span = max(cluster) - min(cluster)
        if len(cluster) > len(best_cluster) or (len(cluster) == len(best_cluster) and span < best_span):
            best_cluster = cluster
            best_span = span
    return int(round(median(best_cluster)))


def estimate_mv_offset_ms(
    lyric_lines: list[RawLyricLine],
    whisper_words: list[WhisperWord],
) -> int:
    """估算 B 站 MV 音频相对于官方 LRC/YRC 歌词的全局时间偏移（正值表示 MV 片头更长）。"""
    timed_lines = [ln for ln in lyric_lines if ln.start_ms is not None]
    if not timed_lines or not whisper_words:
        return 0

    segments = _group_whisper_segments(whisper_words)
    if not segments:
        return 0
    seg_entries = [
        (seg_s, seg_e, seg_txt, _to_hiragana_norm(seg_txt))
        for seg_s, seg_e, seg_txt in segments
        if seg_txt
    ]
    if not seg_entries:
        return 0

    # 按归一化文本去重（同文本重复副歌仅保留首次出现），跳过归一化长度 < 3 的超短句
    dedup_lines: list[tuple[RawLyricLine, str]] = []
    seen_norms: set[str] = set()
    for ln in timed_lines:
        norm_ln = _normalize_text(ln.text)
        if len(norm_ln) < 3 or norm_ln in seen_norms:
            continue
        seen_norms.add(norm_ln)
        dedup_lines.append((ln, norm_ln))

    # 全曲均匀抽样最多 24 条去重样本
    if len(dedup_lines) > 24:
        step = (len(dedup_lines) - 1) / 23.0
        sample_lines = [dedup_lines[int(round(i * step))] for i in range(24)]
    else:
        sample_lines = dedup_lines

    candidate_offsets: list[int] = []
    for ln, norm_ln in sample_lines:
        assert ln.start_ms is not None
        hira_ln = _to_hiragana_norm(ln.text)
        best_score = 0.0
        best_seg_start: int | None = None
        for seg_s, _, seg_txt, seg_hira in seg_entries:
            delta = seg_s - ln.start_ms
            if not (-20_000 <= delta <= 45_000):
                continue
            score = _fuzzy_pair_score(norm_ln, hira_ln, seg_txt, seg_hira)
            if score > best_score:
                best_score = score
                best_seg_start = seg_s
        if best_score >= 60.0 and best_seg_start is not None:
            candidate_offsets.append(best_seg_start - ln.start_ms)

    if len(candidate_offsets) >= 2:
        return _dense_cluster_median(candidate_offsets, radius_ms=1500)

    # 取消无条件首词差回退：仅当首句与前 3 个 Whisper 词拼接的 partial_ratio >= 65 才采用首词差
    first_ln = timed_lines[0]
    if first_ln.start_ms is not None:
        first_norm = _normalize_text(first_ln.text)
        head_raw = "".join(w.text for w in whisper_words[:3])
        head_norm = _normalize_text(head_raw)
        if first_norm and head_norm:
            head_score = _fuzzy_pair_score(
                first_norm,
                _to_hiragana_norm(first_ln.text),
                head_norm,
                _to_hiragana_norm(head_raw),
            )
            first_delta = whisper_words[0].start_ms - first_ln.start_ms
            if head_score >= 65.0 and -15_000 <= first_delta <= 35_000:
                return int(first_delta)
    return 0


def _build_char_time_grid(
    words: list[TimedWord] | list[WhisperWord],
    *,
    min_ms: int | None = None,
    max_ms: int | None = None,
    use_kakasi: bool = False,
) -> tuple[str, list[tuple[int, int]]]:
    """将词级时间列表展开为规范化字符序列与逐字符 [start_ms, end_ms] 时间网格。"""
    chars: list[str] = []
    times: list[tuple[int, int]] = []
    for w in words:
        norm = _to_hiragana_norm(w.text) if use_kakasi else _normalize_text(w.text)
        if not norm:
            continue
        ws = int(w.start_ms)
        we = int(w.end_ms)
        if min_ms is not None:
            ws = max(min_ms, ws)
            we = max(min_ms, we)
        if max_ms is not None:
            ws = min(max_ms, ws)
            we = min(max_ms, we)
        we = max(ws, we)
        n = len(norm)
        step = (we - ws) / n
        for i, ch in enumerate(norm):
            cs = int(round(ws + i * step))
            ce = int(round(ws + (i + 1) * step))
            if min_ms is not None:
                cs = max(min_ms, cs)
            if max_ms is not None:
                cs = min(max_ms, cs)
                ce = min(max_ms, ce)
            ce = max(cs, ce)
            chars.append(ch)
            times.append((cs, ce))
    return "".join(chars), times


def _clamp_yrc_words_to_line(draft: AlignedLineDraft, *, shift_ms: int = 0) -> None:
    """将草稿行的 yrc_words 同步平移并严格钳位到 [draft.start_ms, draft.end_ms] 且保证单调。"""
    if not draft.yrc_words:
        return
    line_start = max(0, int(draft.start_ms))
    line_end = max(line_start, int(draft.end_ms))
    prev_end = line_start
    clamped: list[TimedWord] = []
    for yw in draft.yrc_words:
        s = max(prev_end, min(line_end, int(yw.start_ms) + shift_ms))
        e = max(s, min(line_end, int(yw.end_ms) + shift_ms))
        clamped.append(TimedWord(text=yw.text, start_ms=s, end_ms=e))
        prev_end = e
    draft.yrc_words = clamped


def _is_latin_dominant(text: str) -> bool:
    """判断文本是否以拉丁英文字母为主（ASCII 字母 >= 4 且占非空白字符 >= 60%）。"""
    non_space = 0
    latin = 0
    for ch in text:
        if ch.isspace():
            continue
        non_space += 1
        if ("a" <= ch <= "z") or ("A" <= ch <= "Z"):
            latin += 1
    return non_space > 0 and latin >= 4 and (latin / non_space) >= 0.6


def _match_line_in_local_window(
    line_text: str,
    win_words: list[WhisperWord],
    *,
    duration_ms: int = 0,
) -> tuple[float, int, int, int, int] | None:
    """在局部窗口 Whisper 词流中匹配单句歌词，返回 (覆盖率, est_start, est_end, lead_unmatched, tail_unmatched)。"""
    if not win_words:
        return None
    win_last_end = max(w.end_ms for w in win_words)
    best: tuple[float, int, int, int, int] | None = None
    for use_kakasi in (False, True):
        if use_kakasi and _get_kakasi() is None:
            continue
        line_norm = _to_hiragana_norm(line_text) if use_kakasi else _normalize_text(line_text)
        if not line_norm:
            continue
        grid_text, grid_times = _build_char_time_grid(win_words, use_kakasi=use_kakasi)
        if not grid_text or not grid_times:
            continue
        blocks = [
            b
            for b in difflib.SequenceMatcher(None, line_norm, grid_text, autojunk=False).get_matching_blocks()
            if b.size > 0
        ]
        if not blocks:
            continue
        matched_chars = sum(b.size for b in blocks)
        coverage = matched_chars / len(line_norm)
        first_idx = blocks[0].b
        last_idx = blocks[-1].b + blocks[-1].size - 1
        raw_start = grid_times[first_idx][0]
        raw_end = grid_times[last_idx][1]
        if raw_start > raw_end:
            continue

        lead_unmatched = blocks[0].a
        tail_unmatched = len(line_norm) - (blocks[-1].a + blocks[-1].size)
        matched_span_chars = (blocks[-1].a + blocks[-1].size) - blocks[0].a
        is_latin = _is_latin_dominant(line_norm)
        if is_latin:
            if matched_span_chars > 0 and raw_end > raw_start:
                char_ms = max(35.0, min(120.0, (raw_end - raw_start) / max(1, matched_span_chars)))
            else:
                char_ms = 65.0
            max_lead_extrapolate_ms = min(2200, int(len(line_norm) * 75))
            if lead_unmatched == 0:
                est_start = raw_start
            else:
                lead_delta = min(max_lead_extrapolate_ms, int(round(lead_unmatched * char_ms)))
                est_start = max(0, raw_start - lead_delta)

            if tail_unmatched == 0:
                est_end = raw_end
            else:
                tail_delta = min(max_lead_extrapolate_ms, int(round(tail_unmatched * char_ms)))
                est_end = raw_end + tail_delta
                # 若窗口末词紧随在 raw_end 之后且接近外推终点，用窗口末词边界避免过度外推
                if win_last_end > raw_end and est_end > win_last_end and (est_end - win_last_end) <= 600:
                    est_end = win_last_end
                if duration_ms > 0:
                    est_end = min(duration_ms, est_end)
        else:
            if matched_span_chars > 0 and raw_end > raw_start:
                char_ms = max(90.0, min(380.0, (raw_end - raw_start) / max(1, matched_span_chars)))
            else:
                char_ms = 180.0

            if lead_unmatched == 0:
                est_start = raw_start
            else:
                est_start = max(0, raw_start - int(round(lead_unmatched * char_ms)))

            if tail_unmatched == 0:
                est_end = raw_end
            else:
                est_end = raw_end + int(round(tail_unmatched * char_ms))
                # 若窗口末词紧随在 raw_end 之后且接近外推终点，用窗口末词边界避免过度外推
                if win_last_end > raw_end and est_end > win_last_end and (est_end - win_last_end) <= 600:
                    est_end = win_last_end
                if duration_ms > 0:
                    est_end = min(duration_ms, est_end)

        est_end = max(est_start, est_end)
        if best is None or coverage > best[0] or (
            coverage == best[0] and (lead_unmatched + tail_unmatched) < (best[3] + best[4])
        ):
            best = (coverage, est_start, est_end, lead_unmatched, tail_unmatched)
    return best


def _build_char_time_grid_with_word_idx(
    words: list[WhisperWord],
    *,
    use_kakasi: bool = False,
) -> tuple[str, list[tuple[int, int, int]]]:
    """将 WhisperWord 列表展开为规范化字符序列与逐字符 (start_ms, end_ms, word_idx) 时间网格。"""
    chars: list[str] = []
    times: list[tuple[int, int, int]] = []
    for word_idx, w in enumerate(words):
        norm = _to_hiragana_norm(w.text) if use_kakasi else _normalize_text(w.text)
        if not norm:
            continue
        ws = max(0, int(w.start_ms))
        we = max(ws, int(w.end_ms))
        n = len(norm)
        step = (we - ws) / n
        for i, ch in enumerate(norm):
            cs = max(0, int(round(ws + i * step)))
            ce = max(cs, int(round(ws + (i + 1) * step)))
            chars.append(ch)
            times.append((cs, ce, word_idx))
    return "".join(chars), times


@dataclass
class _MonotonicLineAnchor:
    """全曲单调对齐中单句命中的高置信锚点。"""

    start_ms: int
    end_ms: int
    first_g: int
    last_g: int


def _extrapolate_line_span(
    raw_start: int,
    raw_end: int,
    lead_unmatched: int,
    tail_unmatched: int,
    matched_span_chars: int,
    *,
    safe_max: int,
    line_norm: str = "",
) -> tuple[int, int]:
    """根据首尾未匹配字符数温和外推单句起止时间（区分拉丁英文与 CJK/日语拍速）。"""
    if line_norm and _is_latin_dominant(line_norm):
        if matched_span_chars > 0 and raw_end > raw_start:
            char_ms = max(35.0, min(120.0, (raw_end - raw_start) / max(1, matched_span_chars)))
        else:
            char_ms = 65.0
        max_lead_extrapolate_ms = min(2200, int(len(line_norm) * 75))
        lead_delta = min(max_lead_extrapolate_ms, int(round(lead_unmatched * char_ms)))
        tail_delta = min(max_lead_extrapolate_ms, int(round(tail_unmatched * char_ms)))
        est_start = raw_start if lead_unmatched <= 0 else max(0, raw_start - lead_delta)
        est_end = raw_end if tail_unmatched <= 0 else raw_end + tail_delta
    else:
        if matched_span_chars > 0 and raw_end > raw_start:
            char_ms = max(90.0, min(380.0, (raw_end - raw_start) / max(1, matched_span_chars)))
        else:
            char_ms = 180.0

        est_start = raw_start if lead_unmatched <= 0 else max(0, raw_start - int(round(lead_unmatched * char_ms)))
        est_end = raw_end if tail_unmatched <= 0 else raw_end + int(round(tail_unmatched * char_ms))

    if safe_max > 0:
        est_start = max(0, min(safe_max, est_start))
        est_end = max(est_start, min(safe_max, est_end))
    else:
        est_start = max(0, est_start)
        est_end = max(est_start, est_end)
    return est_start, est_end


def _resolve_adjacent_line_overlaps(
    intervals: list[tuple[int, int]],
    weights: list[float],
    safe_max: int,
    prior_intervals: list[tuple[int, int]] | None = None,
) -> list[tuple[int, int]]:
    """步骤 3：确保相邻句严格单调不重叠，且绝不粗暴将前句压扁成 300ms 残废句。"""
    n = len(intervals)
    if n == 0:
        return []
    result = [(max(0, s), max(max(0, s), e)) for s, e in intervals]
    if safe_max > 0:
        result = [(min(safe_max, s), min(safe_max, max(s, e))) for s, e in result]

    for i in range(1, n):
        prev_s, prev_e = result[i - 1]
        cur_s, cur_e = result[i]
        if cur_s < prev_e:
            if prior_intervals is not None and i < len(prior_intervals):
                prior_prev_dur = prior_intervals[i - 1][1] - prior_intervals[i - 1][0]
                if (
                    prior_prev_dur >= 2000
                    and (cur_s - prev_s) < prior_prev_dur * 0.58
                    and cur_s < prior_intervals[i][0] - 1200
                ):
                    split_ms = min(prev_e, max(cur_s, prior_intervals[i][0] - 600))
                    if cur_e - 400 >= prev_s:
                        split_ms = min(split_ms, cur_e - 400)
                    split_ms = max(prev_s, split_ms)
                    if safe_max > 0:
                        split_ms = min(safe_max, split_ms)
                    result[i - 1] = (prev_s, split_ms)
                    result[i] = (split_ms, max(split_ms, cur_e))
                    continue

            min_prev_dur = max(400, int(weights[i - 1] * 85))
            if cur_s - prev_s >= min_prev_dur:
                result[i - 1] = (prev_s, cur_s)
            else:
                w_prev = max(weights[i - 1], 0.5)
                w_cur = max(weights[i], 0.5)
                union_end = max(prev_e, cur_e)
                if safe_max > 0:
                    union_end = min(safe_max, union_end)
                split_ms = prev_s + int(round((union_end - prev_s) * (w_prev / (w_prev + w_cur))))
                split_ms = max(prev_s, min(union_end, split_ms))
                result[i - 1] = (prev_s, split_ms)
                result[i] = (split_ms, max(split_ms, union_end))

    # 最终微保底：确保相邻严格单调，且在有富余空间时不退化为 0ms
    for idx in range(n):
        s_ms, e_ms = result[idx]
        if idx > 0 and s_ms < result[idx - 1][1]:
            s_ms = result[idx - 1][1]
        if e_ms <= s_ms:
            next_limit = result[idx + 1][0] if idx + 1 < n else (safe_max if safe_max > 0 else s_ms + 300)
            upper = min(safe_max, next_limit) if safe_max > 0 else next_limit
            e_ms = min(upper, s_ms + 300) if upper > s_ms else s_ms
        result[idx] = (s_ms, max(s_ms, e_ms))

    return result


def _tighten_interlude_gap_window(
    seg_l: int,
    seg_r: int,
    seg_start: int,
    seg_end: int,
    weights: list[float],
    whisper_words: list[WhisperWord],
    prior_intervals: list[tuple[int, int]] | None,
) -> tuple[int, int]:
    """超长间奏夹缝收紧护卫：当未命中子段跨度显著超出合理唱词时长时，防止插值吞噬纯音乐间奏。"""
    seg_count = seg_r - seg_l + 1
    seg_span = seg_end - seg_start
    if seg_count <= 0 or seg_span <= 0:
        return seg_start, max(seg_start, seg_end)

    seg_weight_sum = sum(weights[k] for k in range(seg_l, seg_r + 1))
    est_span = max(seg_count * 2600, int(round(seg_weight_sum * 260)))
    max_reasonable_span = max(seg_count * 5200, int(round(est_span * 1.5)))
    if seg_span <= max_reasonable_span:
        return seg_start, seg_end

    min_valid_prior = min(400, est_span)
    prior_span_raw: tuple[int, int] | None = None
    prior_clamped: tuple[int, int] | None = None
    if prior_intervals is not None and seg_r < len(prior_intervals):
        p_s = prior_intervals[seg_l][0]
        p_e = prior_intervals[seg_r][1]
        if p_e > p_s and (p_e - p_s) <= max_reasonable_span:
            prior_span_raw = (p_s, p_e)
            cp_s = max(seg_start, min(seg_end, p_s))
            cp_e = max(cp_s, min(seg_end, p_e))
            if (cp_e - cp_s) >= min_valid_prior:
                prior_clamped = (cp_s, cp_e)

    # 优先 A：检查严格落在 [seg_start, seg_end] 内的 Whisper 词分布
    gap_words = [
        w
        for w in whisper_words
        if w.start_ms >= seg_start and w.end_ms <= seg_end and w.end_ms >= w.start_ms
    ]
    if gap_words:
        gap_words.sort(key=lambda w: (w.start_ms, w.end_ms))
        first_word = gap_words[0]
        last_word = gap_words[-1]

        # 若有合理先验且落在 [seg_start - 1500, seg_end + 1500] 内，钳位后与夹缝首/末词接近则直接采纳
        if prior_span_raw is not None and prior_clamped is not None:
            p_s, p_e = prior_span_raw
            cp_s, cp_e = prior_clamped
            if p_s >= seg_start - 1500 and p_e <= seg_end + 1500:
                near_tail = (
                    abs(cp_e - last_word.end_ms) <= 1500
                    or (cp_s - 1500 <= last_word.start_ms <= cp_e + 1500)
                )
                near_head = (
                    abs(cp_s - first_word.start_ms) <= 1500
                    or (cp_s - 1500 <= first_word.end_ms <= cp_e + 1500)
                )
                if near_tail or near_head:
                    return cp_s, cp_e

        # 计算尾簇起点与首簇终点（相邻词静默超过 2500ms 视为不同簇）
        first_tail_cluster_start = last_word.start_ms
        for k in range(len(gap_words) - 1, 0, -1):
            if gap_words[k].start_ms - gap_words[k - 1].end_ms > 2500:
                break
            first_tail_cluster_start = gap_words[k - 1].start_ms

        last_head_cluster_end = first_word.end_ms
        for k in range(len(gap_words) - 1):
            if gap_words[k + 1].start_ms - gap_words[k].end_ms > 2500:
                break
            last_head_cluster_end = max(last_head_cluster_end, gap_words[k + 1].end_ms)

        # 尾端词紧邻 seg_end 且前面是大段静默 -> 锚定尾端合理区间
        if (seg_end - last_word.end_ms) <= 1500 and (first_tail_cluster_start - seg_start) > 3000:
            eff_end = min(seg_end, last_word.end_ms)
            eff_start = max(seg_start, last_word.end_ms - est_span)
            if (
                first_tail_cluster_start < eff_start
                and (eff_end - first_tail_cluster_start) <= max_reasonable_span
            ):
                eff_start = max(seg_start, first_tail_cluster_start)
            return eff_start, max(eff_start, eff_end)

        # 首端词紧邻 seg_start 且尾端是大段静默 -> 锚定首端合理区间
        if (first_word.start_ms - seg_start) <= 1500 and (seg_end - last_head_cluster_end) > 3000:
            eff_start = max(seg_start, first_word.start_ms)
            eff_end = min(seg_end, first_word.start_ms + est_span)
            if (
                last_head_cluster_end > eff_end
                and (last_head_cluster_end - eff_start) <= max_reasonable_span
            ):
                eff_end = min(seg_end, last_head_cluster_end)
            return eff_start, max(eff_start, eff_end)

    # 优先 B：存在合法先验区间时，钳位至 [seg_start, seg_end]
    if prior_clamped is not None:
        return prior_clamped

    # 兜底 C：纯无先验无词超长间奏，收紧至贴近下句入唱的合理区间
    eff_start = max(seg_start, seg_end - est_span)
    return eff_start, seg_end


def _align_lines_monotonically_with_whisper(
    lines_text: list[str],
    whisper_words: list[WhisperWord],
    duration_ms: int,
    weights: list[float],
    *,
    prior_intervals: list[tuple[int, int]] | None = None,
    stats_out: dict[str, float] | None = None,
) -> list[tuple[int, int]] | None:
    """全曲单调强制对齐核心引擎（同时服务于带时间戳精校与无时间戳纯文本对齐）。

    步骤 1：全曲双路（平假名 / 原文）单调字符网格匹配，提取高置信全局锚点。
    步骤 2：在相邻锚点之间的夹缝中提取严格不越界的 Whisper 子集，以单调游标顺序精校，
            剩余未命中段按拍数权重平滑插值。
    步骤 3：全局单调收口与最小拍数保护，杜绝复读句抢词与 300ms 跳句压缩。
    """
    n_lines = len(lines_text)
    if n_lines == 0 or not whisper_words:
        return None

    safe_max = int(duration_ms) if duration_ms > 0 else max((w.end_ms for w in whisper_words), default=1000)

    best_use_kakasi = False
    best_total_matched = -1
    best_stream_len = 0
    best_grid_text = ""
    best_grid_times: list[tuple[int, int, int]] = []
    best_line_norms: list[str] = []
    best_anchors: list[_MonotonicLineAnchor | None] = []
    best_anchored_count = 0

    for use_kakasi in (False, True):
        if use_kakasi and _get_kakasi() is None:
            continue
        grid_text, grid_times = _build_char_time_grid_with_word_idx(
            whisper_words, use_kakasi=use_kakasi
        )
        if not grid_text or not grid_times:
            continue

        line_norms: list[str] = []
        line_spans: list[tuple[int, int]] = []
        cursor = 0
        for txt in lines_text:
            norm = _to_hiragana_norm(txt) if use_kakasi else _normalize_text(txt)
            line_norms.append(norm)
            line_spans.append((cursor, cursor + len(norm)))
            cursor += len(norm)

        line_stream = "".join(line_norms)
        if not line_stream:
            continue

        char_map: list[int | None] = [None] * len(line_stream)
        for block in difflib.SequenceMatcher(None, line_stream, grid_text, autojunk=False).get_matching_blocks():
            if block.size <= 0:
                continue
            for offset in range(block.size):
                char_map[block.a + offset] = block.b + offset

        total_matched = sum(1 for x in char_map if x is not None)
        anchors: list[_MonotonicLineAnchor | None] = []
        anchored_count = 0

        for idx, (a_start, a_end) in enumerate(line_spans):
            line_len = a_end - a_start
            if line_len <= 0:
                anchors.append(None)
                continue
            hit_pairs = [
                (pos - a_start, char_map[pos])
                for pos in range(a_start, a_end)
                if char_map[pos] is not None
            ]
            if not hit_pairs:
                anchors.append(None)
                continue

            cov = len(hit_pairs) / line_len
            first_a, first_g = hit_pairs[0]
            last_a, last_g = hit_pairs[-1]
            assert first_g is not None and last_g is not None
            raw_start = grid_times[first_g][0]
            raw_end = grid_times[last_g][1]
            max_span = max(12_000, int(weights[idx] * 900))

            if (
                cov >= 0.40
                and (line_len <= 2 or len(hit_pairs) >= 2)
                and raw_end >= raw_start
                and (raw_end - raw_start) <= max_span
            ):
                lead_unmatched = first_a
                tail_unmatched = line_len - (last_a + 1)
                matched_span_chars = (last_a + 1) - first_a
                est_start, est_end = _extrapolate_line_span(
                    raw_start,
                    raw_end,
                    lead_unmatched,
                    tail_unmatched,
                    matched_span_chars,
                    safe_max=safe_max,
                    line_norm=line_norms[idx],
                )
                # 兼容带先验长间奏死亮尾收口：原行时长 >= 6000ms 时保留 +350ms 尾音余量
                if prior_intervals is not None and idx < len(prior_intervals):
                    p_s, p_e = prior_intervals[idx]
                    prior_dur = max(0, p_e - p_s)
                    if prior_dur >= 6000 and tail_unmatched <= 3 and est_end + 350 < p_e:
                        capped_end = max(est_start + 500, est_end + 350)
                        est_end = min(safe_max, capped_end) if safe_max > 0 else capped_end
                anchors.append(
                    _MonotonicLineAnchor(
                        start_ms=est_start,
                        end_ms=est_end,
                        first_g=first_g,
                        last_g=last_g,
                    )
                )
                anchored_count += 1
            else:
                anchors.append(None)

        if total_matched > best_total_matched or (
            total_matched == best_total_matched and anchored_count > best_anchored_count
        ):
            best_use_kakasi = use_kakasi
            best_total_matched = total_matched
            best_stream_len = len(line_stream)
            best_grid_text = grid_text
            best_grid_times = grid_times
            best_line_norms = line_norms
            best_anchors = anchors
            best_anchored_count = anchored_count

    if best_stream_len <= 0 or not best_anchors:
        return None

    global_cov = best_total_matched / max(1, best_stream_len)
    if n_lines == 1:
        if global_cov < 0.40 or best_anchored_count < 1:
            return None
    else:
        if global_cov < 0.30 or best_anchored_count < 2:
            return None

    # 步骤 2：夹缝内严格单调顺序游标精校（绝不越界抢占左右锚点已消费的 Whisper 网格）
    _ = best_use_kakasi
    i = 0
    while i < n_lines:
        if best_anchors[i] is not None:
            i += 1
            continue
        seg_l = i
        while i < n_lines and best_anchors[i] is None:
            i += 1
        seg_r = i - 1

        left_anchor = best_anchors[seg_l - 1] if seg_l > 0 else None
        right_anchor = best_anchors[seg_r + 1] if seg_r + 1 < n_lines else None

        left_g = (left_anchor.last_g + 1) if left_anchor is not None else 0
        right_g = right_anchor.first_g if right_anchor is not None else len(best_grid_text)
        cur_time_ms = left_anchor.end_ms if left_anchor is not None else 0
        right_time_ms = (
            right_anchor.start_ms
            if right_anchor is not None
            else (safe_max if safe_max > 0 else whisper_words[-1].end_ms)
        )

        if left_g < right_g:
            gap_text = best_grid_text[left_g:right_g]
            gap_times = best_grid_times[left_g:right_g]
            cur_grid_pos = 0

            for idx in range(seg_l, seg_r + 1):
                if cur_grid_pos >= len(gap_text):
                    break
                line_norm = best_line_norms[idx]
                if not line_norm:
                    continue
                sub_text = gap_text[cur_grid_pos:]
                blocks = [
                    b
                    for b in difflib.SequenceMatcher(None, line_norm, sub_text, autojunk=False).get_matching_blocks()
                    if b.size > 0
                ]
                if not blocks:
                    continue
                matched_chars = sum(b.size for b in blocks)
                cov = matched_chars / len(line_norm)
                if cov < 0.40 or (len(line_norm) > 2 and matched_chars < 2):
                    continue

                first_b = blocks[0].b
                last_b = blocks[-1].b + blocks[-1].size - 1
                raw_start = gap_times[cur_grid_pos + first_b][0]
                raw_end = gap_times[cur_grid_pos + last_b][1]
                max_span = max(12_000, int(weights[idx] * 900))
                if raw_end < raw_start or (raw_end - raw_start) > max_span:
                    continue

                lead_unmatched = blocks[0].a
                tail_unmatched = len(line_norm) - (blocks[-1].a + blocks[-1].size)
                matched_span_chars = (blocks[-1].a + blocks[-1].size) - blocks[0].a
                est_start, est_end = _extrapolate_line_span(
                    raw_start,
                    raw_end,
                    lead_unmatched,
                    tail_unmatched,
                    matched_span_chars,
                    safe_max=safe_max,
                    line_norm=line_norm,
                )
                est_start = max(cur_time_ms, min(right_time_ms, est_start))
                est_end = max(est_start, min(right_time_ms, est_end))

                min_dur = max(400, int(weights[idx] * 85))
                if (est_end - est_start) >= min_dur:
                    best_anchors[idx] = _MonotonicLineAnchor(
                        start_ms=est_start,
                        end_ms=est_end,
                        first_g=left_g + cur_grid_pos + first_b,
                        last_g=left_g + cur_grid_pos + last_b,
                    )
                    cur_grid_pos = cur_grid_pos + last_b + 1
                    cur_time_ms = est_end

    # 对仍未命中的剩余子段，在紧邻已锚定时间之间按拍数权重平滑插值
    if stats_out is not None:
        final_anchored_count = sum(1 for anc in best_anchors if anc is not None)
        stats_out["anchor_hit_rate"] = final_anchored_count / max(1, n_lines)
        stats_out["anchored_count"] = float(final_anchored_count)
        stats_out["global_cov"] = float(global_cov)

    intervals: list[tuple[int, int]] = [(0, 0)] * n_lines
    for idx, anc in enumerate(best_anchors):
        if anc is not None:
            intervals[idx] = (anc.start_ms, anc.end_ms)

    i = 0
    while i < n_lines:
        if best_anchors[i] is not None:
            i += 1
            continue
        seg_l = i
        while i < n_lines and best_anchors[i] is None:
            i += 1
        seg_r = i - 1

        seg_weights = weights[seg_l : seg_r + 1]
        prior_seg_dur: int | None = None
        if prior_intervals is not None:
            prior_seg_dur = sum(
                max(400, prior_intervals[k][1] - prior_intervals[k][0])
                for k in range(seg_l, seg_r + 1)
            )

        if seg_l > 0:
            left_ms = intervals[seg_l - 1][1]
        else:
            left_ms = None  # 稍后结合 right_ms 计算

        if seg_r + 1 < n_lines:
            right_ms = intervals[seg_r + 1][0]
        else:
            whisper_tail = min(safe_max, max(whisper_words[-1].end_ms, 0)) if safe_max > 0 else max(whisper_words[-1].end_ms, 0)
            if prior_seg_dur is not None and left_ms is not None:
                max_tail = left_ms + int(prior_seg_dur * 1.5) + 2000
                if whisper_tail > left_ms and whisper_tail <= max_tail:
                    right_ms = whisper_tail
                else:
                    right_ms = min(safe_max, left_ms + prior_seg_dur) if safe_max > 0 else (left_ms + prior_seg_dur)
            else:
                right_ms = whisper_tail

        if left_ms is None:
            whisper_head = max(0, whisper_words[0].start_ms)
            if prior_intervals is not None and prior_seg_dur is not None:
                prior_first_s = max(0, prior_intervals[0][0])
                prior_last_e = prior_intervals[seg_r][1]
                if prior_last_e <= right_ms + 3000 and prior_first_s < right_ms:
                    left_ms = prior_first_s
                elif whisper_head < right_ms and (right_ms - whisper_head) <= int(prior_seg_dur * 1.5) + 2000:
                    left_ms = whisper_head
                else:
                    left_ms = max(0, right_ms - prior_seg_dur)
            else:
                left_ms = min(whisper_head, right_ms)

        right_ms = max(left_ms, right_ms)
        seg_count = seg_r - seg_l + 1
        skip_interlude_tighten = False
        if seg_l == 0 and prior_intervals is None and seg_count >= 2:
            head_words = [
                w
                for w in whisper_words
                if w.start_ms < right_ms and w.end_ms >= w.start_ms
            ]
            if head_words:
                earliest_head_ms = min(w.start_ms for w in head_words)
                if (
                    len(head_words) >= max(4, seg_count * 2)
                    and earliest_head_ms < right_ms - 8000
                ):
                    eff_start = max(0, earliest_head_ms)
                    eff_end = max(eff_start, right_ms)
                    skip_interlude_tighten = True

        if not skip_interlude_tighten:
            eff_start, eff_end = _tighten_interlude_gap_window(
                seg_l,
                seg_r,
                left_ms,
                right_ms,
                weights,
                whisper_words,
                prior_intervals,
            )
        seg_total_w = sum(seg_weights) or 1.0
        seg_span = eff_end - eff_start
        seg_cursor = float(eff_start)
        seg_prev_end = eff_start
        seg_last = seg_r - seg_l
        for offset, w in enumerate(seg_weights):
            dur = seg_span * (w / seg_total_w)
            s_ms = max(seg_prev_end, min(eff_end, int(round(seg_cursor))))
            if offset == seg_last:
                e_ms = max(s_ms, eff_end)
            else:
                e_ms = max(s_ms, min(eff_end, int(round(seg_cursor + dur))))
            intervals[seg_l + offset] = (s_ms, e_ms)
            seg_prev_end = e_ms
            seg_cursor += dur

    # 步骤 3：全局单调收口 + 合理最小拍数保护
    return _resolve_adjacent_line_overlaps(
        intervals,
        weights,
        safe_max,
        prior_intervals=prior_intervals,
    )


def _refine_timed_drafts_with_whisper(
    drafts: list[AlignedLineDraft],
    whisper_words: list[WhisperWord],
    duration_ms: int,
) -> None:
    """降级路径：带严格单调消费游标与最小拍数护栏的逐句局部精校。"""
    if not drafts or not whisper_words:
        return
    safe_dur = max(0, int(duration_ms))
    cursor_ms = 0
    for draft in drafts:
        orig_start = draft.start_ms
        orig_end = draft.end_ms
        orig_dur = max(0, orig_end - orig_start)
        min_line_dur = max(400, int(_estimate_mora_weight(draft.original) * 85))

        win_lo = max(orig_start - 2800, cursor_ms)
        win_hi = orig_end + 2800
        win_words = [
            w
            for w in whisper_words
            if w.end_ms >= win_lo and w.start_ms <= win_hi
        ]
        matched = _match_line_in_local_window(
            draft.original,
            win_words,
            duration_ms=safe_dur,
        )
        if matched is None:
            continue
        coverage, est_start, est_end, _lead_unmatched, tail_unmatched = matched
        if coverage < 0.50 or est_start > est_end:
            continue

        # 单调消费游标护栏：绝不回头抢占上一句已消费区间
        if cursor_ms > 0 and est_start < cursor_ms - 150:
            est_start = cursor_ms
            est_end = max(est_start, est_end)

        # 1. 在 |delta_start| <= 2400ms 护栏内精校 start_ms，并同步更新 end_ms（严禁只移句首不移句尾）
        delta_start = est_start - orig_start
        if abs(delta_start) <= 2400:
            new_start = max(0, min(safe_dur, est_start)) if safe_dur > 0 else max(0, est_start)
            actual_shift = new_start - orig_start
            shifted_end_raw = orig_end + actual_shift
            floor_end = new_start + min_line_dur
            if safe_dur > 0:
                floor_end = min(safe_dur, floor_end)
                shifted_end = max(floor_end, min(safe_dur, shifted_end_raw))
                whisper_end = max(min(safe_dur, new_start + 300), min(safe_dur, est_end))
            else:
                shifted_end = max(floor_end, shifted_end_raw)
                whisper_end = max(new_start + 300, est_end)

            new_end = shifted_end
            if tail_unmatched <= 3 and (whisper_end - new_start) >= min_line_dur:
                if orig_dur >= 6000 and whisper_end + 350 < shifted_end:
                    # 原行含长间奏死亮尾时收口至真实尾词 + 350ms
                    capped_end = max(new_start + max(500, min_line_dur), whisper_end + 350)
                    new_end = min(safe_dur, capped_end) if safe_dur > 0 else capped_end
                else:
                    # 正常演唱行：在合理句长上界内直接采用 Whisper 实测唱完时间
                    max_allowed_end = new_start + max(orig_dur + 2000, 5000)
                    if whisper_end <= max_allowed_end:
                        new_end = whisper_end

            draft.start_ms = new_start
            draft.end_ms = max(new_start, new_end)
            if draft.yrc_words:
                _clamp_yrc_words_to_line(draft, shift_ms=actual_shift)
            cursor_ms = max(cursor_ms, draft.end_ms - 150)
        elif orig_dur >= 6000 and tail_unmatched <= 3 and est_end + 350 < draft.end_ms:
            # 句首超护栏未动，但原行含长间奏死亮尾且尾词可靠时仍收口
            capped_end = max(draft.start_ms + max(500, min_line_dur), est_end + 350)
            draft.end_ms = min(safe_dur, capped_end) if safe_dur > 0 else capped_end
            if draft.yrc_words:
                _clamp_yrc_words_to_line(draft)
            cursor_ms = max(cursor_ms, draft.end_ms - 150)

        draft.whisper_heard = _collect_whisper_text_in_window(
            whisper_words, draft.start_ms, draft.end_ms
        )


def _enforce_token_bounds(tokens: list[TokenItem], start_ms: int, end_ms: int) -> None:
    """强制所有 token 落在 [start_ms, end_ms] 内、严格单调不倒挂，并消除可避免的 0ms 瞬闪 token。"""
    safe_start = max(0, int(start_ms))
    safe_end = max(safe_start, int(end_ms))
    prev_end = safe_start
    for tok in tokens:
        s = max(prev_end, min(safe_end, int(tok.start_ms)))
        e = max(s, min(safe_end, int(tok.end_ms)))
        tok.start_ms = s
        tok.end_ms = e
        prev_end = e

    n = len(tokens)
    line_dur = safe_end - safe_start
    if n < 2 or line_dur < n * 30:
        return
    if not any(tok.end_ms <= tok.start_ms for tok in tokens):
        return

    # 第一轮：对每个连续 0ms 粘连段，优先利用紧邻空闲间隙或向富余邻居借出少量时间
    idx = 0
    while idx < n:
        if tokens[idx].end_ms > tokens[idx].start_ms:
            idx += 1
            continue
        seg_l = idx
        while idx < n and tokens[idx].end_ms <= tokens[idx].start_ms:
            idx += 1
        seg_r = idx - 1
        count = seg_r - seg_l + 1

        seg_t = tokens[seg_l].start_ms
        left_bound = tokens[seg_l - 1].end_ms if seg_l > 0 else safe_start
        right_bound = tokens[seg_r + 1].start_ms if seg_r + 1 < n else safe_end
        left_free = max(0, seg_t - left_bound)
        right_free = max(0, right_bound - seg_t)

        borrow_left = 0
        borrow_right = 0
        if left_free + right_free < count * 30:
            if seg_l > 0:
                left_dur = tokens[seg_l - 1].end_ms - tokens[seg_l - 1].start_ms
                if left_dur > 60:
                    borrow_left = min(count * 80, left_dur // 3)
            if seg_r + 1 < n:
                right_dur = tokens[seg_r + 1].end_ms - tokens[seg_r + 1].start_ms
                if right_dur > 60:
                    borrow_right = min(count * 80, right_dur // 3)

        alloc_start = max(safe_start, left_bound - borrow_left)
        alloc_end = min(safe_end, right_bound + borrow_right)
        if alloc_end - alloc_start >= count:
            if seg_l > 0 and borrow_left > 0:
                tokens[seg_l - 1].end_ms = alloc_start
            if seg_r + 1 < n and borrow_right > 0:
                tokens[seg_r + 1].start_ms = alloc_end

            seg_tokens = tokens[seg_l : seg_r + 1]
            _distribute_tokens_by_weight(seg_tokens, alloc_start, alloc_end)
            # 防止权重悬殊导致舍入后仍出现 0ms，保证每词至少 1ms
            cur_pos = alloc_start
            for k, tok in enumerate(seg_tokens):
                rem = count - 1 - k
                s_ms = max(cur_pos, min(alloc_end - rem - 1, tok.start_ms))
                if k == count - 1:
                    e_ms = alloc_end
                else:
                    e_ms = max(s_ms + 1, min(alloc_end - rem, tok.end_ms))
                tok.start_ms = s_ms
                tok.end_ms = e_ms
                cur_pos = e_ms

    # 第二轮极端兜底：若仍存在 0ms token（如紧邻邻居均 <=60ms），全行保底压缩富余时长
    if any(tok.end_ms <= tok.start_ms for tok in tokens):
        min_tok_ms = min(20, max(1, line_dur // (n * 2)))
        durs = [max(0, tok.end_ms - tok.start_ms) for tok in tokens]
        base_durs = [max(min_tok_ms, d) for d in durs]
        excess = sum(base_durs) - line_dur
        if excess > 0:
            surplus = [max(0, d - min_tok_ms) for d in base_durs]
            total_surplus = sum(surplus)
            if total_surplus > 0:
                ratio = max(0.0, (total_surplus - excess) / total_surplus)
                base_durs = [min_tok_ms + int(round(s * ratio)) for s in surplus]
            else:
                base_durs = [min_tok_ms] * n

        # 精确对齐总时长不超过 line_dur 且每个 token >= 1ms
        diff = sum(base_durs) - line_dur
        if diff > 0:
            for k in sorted(range(n), key=lambda j: base_durs[j], reverse=True):
                can_cut = base_durs[k] - 1
                if can_cut <= 0:
                    continue
                cut = min(can_cut, diff)
                base_durs[k] -= cut
                diff -= cut
                if diff <= 0:
                    break

        cur_ms = safe_start
        for k, (tok, dur) in enumerate(zip(tokens, base_durs)):
            tok.start_ms = cur_ms
            if k == n - 1:
                tok.end_ms = max(cur_ms + 1, safe_end)
            else:
                tok.end_ms = min(safe_end - (n - 1 - k), cur_ms + max(1, dur))
            cur_ms = tok.end_ms


def _distribute_tokens_by_weight(
    seg_tokens: list[TokenItem],
    seg_start: int,
    seg_end: int,
) -> None:
    """在 [seg_start, seg_end] 区间内按日语读音拍数权重平滑分配连续 token 时间。"""
    if not seg_tokens:
        return
    s_bound = max(0, int(seg_start))
    e_bound = max(s_bound, int(seg_end))
    weights = [_estimate_mora_weight(t.surface, t.reading) for t in seg_tokens]
    total_w = sum(weights) or 1.0
    span = e_bound - s_bound
    cursor = float(s_bound)
    prev_end = s_bound
    last_idx = len(seg_tokens) - 1
    for idx, (tok, w) in enumerate(zip(seg_tokens, weights)):
        dur = span * (w / total_w)
        s_ms = max(prev_end, min(e_bound, int(round(cursor))))
        if idx == last_idx:
            e_ms = max(s_ms, e_bound)
        else:
            e_ms = max(s_ms, min(e_bound, int(round(cursor + dur))))
        tok.start_ms = s_ms
        tok.end_ms = e_ms
        prev_end = e_ms
        cursor += dur


def _match_tokens_to_char_grid(
    tokens: list[TokenItem],
    grid_text: str,
    grid_times: list[tuple[int, int]],
    *,
    use_reading: bool,
) -> tuple[list[tuple[int, int] | None], int]:
    """用 SequenceMatcher 将 tokens 单调映射到字符级时间网格，返回 (锚点列表, 有效匹配字符数)。"""
    if not tokens or not grid_text or not grid_times:
        return [None] * len(tokens), 0

    tok_spans: list[tuple[int, int]] = []
    parts: list[str] = []
    cursor = 0
    for tok in tokens:
        if use_reading:
            raw = tok.reading.strip()
            norm = _normalize_text(raw) if raw else _to_hiragana_norm(tok.surface)
        else:
            norm = _normalize_text(tok.surface)
        parts.append(norm)
        tok_spans.append((cursor, cursor + len(norm)))
        cursor += len(norm)

    tok_stream = "".join(parts)
    if not tok_stream:
        return [None] * len(tokens), 0

    char_map: list[int | None] = [None] * len(tok_stream)
    for block in difflib.SequenceMatcher(None, tok_stream, grid_text, autojunk=False).get_matching_blocks():
        if block.size <= 0:
            continue
        for offset in range(block.size):
            char_map[block.a + offset] = block.b + offset

    anchors: list[tuple[int, int] | None] = []
    total_matched = 0
    for a_start, a_end in tok_spans:
        hits = [char_map[pos] for pos in range(a_start, a_end) if char_map[pos] is not None]
        if hits:
            total_matched += len(hits)
            first_g = min(hits)
            last_g = max(hits)
            s_ms = grid_times[first_g][0]
            e_ms = max(s_ms, grid_times[last_g][1])
            anchors.append((s_ms, e_ms))
        else:
            anchors.append(None)

    return anchors, total_matched


def _apply_anchors_and_interpolate(
    tokens: list[TokenItem],
    anchors: list[tuple[int, int] | None],
    line_start: int,
    line_end: int,
) -> None:
    """应用已命中 token 的锚点时间，并在左右锚点之间按拍数权重插值未命中连续段。"""
    safe_start = max(0, int(line_start))
    safe_end = max(safe_start, int(line_end))

    # 先确保已命中锚点本身在句界内且严格单调不倒挂
    norm_anchors: list[tuple[int, int] | None] = []
    prev_end = safe_start
    for anc in anchors:
        if anc is None:
            norm_anchors.append(None)
        else:
            s = max(prev_end, min(safe_end, anc[0]))
            e = max(s, min(safe_end, anc[1]))
            norm_anchors.append((s, e))
            prev_end = e

    n = len(tokens)
    for idx, anc in enumerate(norm_anchors):
        if anc is not None:
            tokens[idx].start_ms, tokens[idx].end_ms = anc

    i = 0
    while i < n:
        if norm_anchors[i] is not None:
            i += 1
            continue
        seg_l = i
        while i < n and norm_anchors[i] is None:
            i += 1
        seg_r = i - 1

        left_ms = safe_start if seg_l == 0 else tokens[seg_l - 1].end_ms
        right_ms = safe_end if seg_r == n - 1 else tokens[seg_r + 1].start_ms
        if right_ms <= left_ms:
            # 防止句尾/句首未命中 token 因相邻锚点顶满句界而退化为 0ms 堆叠
            if (
                seg_r == n - 1
                and seg_l > 0
                and (tokens[seg_l - 1].end_ms - tokens[seg_l - 1].start_ms) >= 200
            ):
                _distribute_tokens_by_weight(
                    tokens[seg_l - 1 : seg_r + 1],
                    tokens[seg_l - 1].start_ms,
                    safe_end,
                )
            elif (
                seg_l == 0
                and seg_r + 1 < n
                and (tokens[seg_r + 1].end_ms - tokens[seg_r + 1].start_ms) >= 200
            ):
                _distribute_tokens_by_weight(
                    tokens[seg_l : seg_r + 2],
                    safe_start,
                    tokens[seg_r + 1].end_ms,
                )
            else:
                _distribute_tokens_by_weight(tokens[seg_l : seg_r + 1], left_ms, left_ms)
        else:
            _distribute_tokens_by_weight(tokens[seg_l : seg_r + 1], left_ms, right_ms)

    _enforce_token_bounds(tokens, safe_start, safe_end)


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


def _align_plain_lines_with_whisper(
    lyric_lines: list[RawLyricLine],
    whisper_words: list[WhisperWord],
    duration_ms: int,
    weights: list[float],
) -> list[tuple[int, int]] | None:
    """用整曲规范化字符时间网格对无时间戳纯文本歌词做单调强制对齐。"""
    if not lyric_lines or not whisper_words:
        return None
    return _align_lines_monotonically_with_whisper(
        [ln.text for ln in lyric_lines],
        whisper_words,
        duration_ms,
        weights,
        prior_intervals=None,
    )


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
        # 若未触发时长错版且存在 Whisper 词流：优先全曲单调强制对齐，覆盖率不足时降级单调游标局部精校
        mismatch = detect_lyrics_duration_mismatch(drafts, duration_ms).lyrics_duration_mismatch
        if whisper_words and not mismatch:
            line_weights = [_estimate_mora_weight(d.original) for d in drafts]
            prior_intervals = [(d.start_ms, d.end_ms) for d in drafts]
            mono_stats: dict[str, float] = {}
            mono_intervals = _align_lines_monotonically_with_whisper(
                [d.original for d in drafts],
                whisper_words,
                duration_ms,
                line_weights,
                prior_intervals=prior_intervals,
                stats_out=mono_stats,
            )
            if mono_intervals is not None:
                plain_lrc_pairs = [
                    (draft, new_s, new_e)
                    for draft, (new_s, new_e) in zip(drafts, mono_intervals)
                    if not draft.yrc_words
                ]
                catastrophic_drift = False
                if plain_lrc_pairs:
                    large_drift_count = sum(
                        1
                        for draft, new_s, _ in plain_lrc_pairs
                        if abs(new_s - draft.start_ms) > 6000
                    )
                    anchor_hit_rate = mono_stats.get("anchor_hit_rate", 1.0)
                    first_pushed_late = (
                        not drafts[0].yrc_words
                        and (mono_intervals[0][0] - drafts[0].start_ms) > 12_000
                        and anchor_hit_rate < 0.55
                    )
                    if (large_drift_count * 2 > len(plain_lrc_pairs)) or first_pushed_late:
                        catastrophic_drift = True
                        logger.warning(
                            "普通 LRC 单调重排疑似灾难性错锚（大偏移句数=%d/%d, 首句偏移=%+dms, 锚点命中率=%.2f），"
                            "放弃全曲覆写并退回局部精校",
                            large_drift_count,
                            len(plain_lrc_pairs),
                            mono_intervals[0][0] - drafts[0].start_ms,
                            anchor_hit_rate,
                        )

                if catastrophic_drift:
                    _refine_timed_drafts_with_whisper(drafts, whisper_words, duration_ms)
                else:
                    # 单句半句截断防护：防止后句异常前探把前句拦腰砍成半句
                    guarded_intervals = list(mono_intervals)
                    for idx in range(1, len(guarded_intervals)):
                        if drafts[idx - 1].yrc_words or drafts[idx].yrc_words:
                            continue
                        prior_prev_s, prior_prev_e = prior_intervals[idx - 1]
                        prior_cur_s, _prior_cur_e = prior_intervals[idx]
                        prior_prev_dur = prior_prev_e - prior_prev_s
                        prev_s, prev_e = guarded_intervals[idx - 1]
                        cur_s, cur_e = guarded_intervals[idx]
                        if (
                            prior_prev_dur >= 2400
                            and (prev_e - prev_s) < prior_prev_dur * 0.55
                            and cur_s < prior_cur_s - 1500
                            and cur_e > prev_s + 800
                        ):
                            cand_a = min(cur_e - 400, prev_s + int(prior_prev_dur * 0.92))
                            cand_b = min(cur_e - 400, prior_cur_s)
                            split_ms = max(prev_e, min(cand_a, cand_b))
                            split_ms = max(prev_s + 400, min(cur_e - 400, split_ms))
                            guarded_intervals[idx - 1] = (prev_s, split_ms)
                            guarded_intervals[idx] = (split_ms, max(split_ms, cur_e))

                    for draft, (new_s, new_e) in zip(drafts, guarded_intervals):
                        if draft.yrc_words:
                            # 保护精确 YRC 逐字轴：仅在温和偏差内同步平移，避免误破坏原逐字轴
                            if abs(new_s - draft.start_ms) <= 2400 and abs(new_e - draft.end_ms) <= 3000:
                                shift = new_s - draft.start_ms
                                draft.start_ms = new_s
                                draft.end_ms = max(new_s, new_e)
                                _clamp_yrc_words_to_line(draft, shift_ms=shift)
                            else:
                                _clamp_yrc_words_to_line(draft)
                        else:
                            draft.start_ms = new_s
                            draft.end_ms = max(new_s, new_e)
                        draft.whisper_heard = _collect_whisper_text_in_window(
                            whisper_words, draft.start_ms, draft.end_ms
                        )
            else:
                _refine_timed_drafts_with_whisper(drafts, whisper_words, duration_ms)

        # 确保严格单调不反转，不把前句粗暴压成 300ms 残废句，并同步平移/钳位每行的 yrc_words
        draft_weights = [_estimate_mora_weight(d.original) for d in drafts]
        for i in range(len(drafts)):
            cur = drafts[i]
            if i == 0:
                if cur.end_ms < cur.start_ms:
                    cur.end_ms = min(duration_ms, cur.start_ms + 500)
                _clamp_yrc_words_to_line(cur)
                continue

            prev = drafts[i - 1]
            if cur.start_ms < prev.start_ms:
                shift = prev.end_ms - cur.start_ms
                cur.start_ms = prev.end_ms
                cur.end_ms = max(cur.start_ms, min(duration_ms, cur.end_ms + shift))
                if cur.end_ms < cur.start_ms + 300:
                    cur.end_ms = min(duration_ms, cur.start_ms + 300)
                _clamp_yrc_words_to_line(cur, shift_ms=shift)
            elif cur.start_ms < prev.end_ms:
                min_prev_dur = max(400, int(draft_weights[i - 1] * 85))
                if cur.start_ms - prev.start_ms >= min_prev_dur:
                    prev.end_ms = cur.start_ms
                else:
                    w_prev = max(draft_weights[i - 1], 0.5)
                    w_cur = max(draft_weights[i], 0.5)
                    union_end = min(duration_ms, max(prev.end_ms, cur.end_ms)) if duration_ms > 0 else max(prev.end_ms, cur.end_ms)
                    split_ms = prev.start_ms + int(
                        round((union_end - prev.start_ms) * (w_prev / (w_prev + w_cur)))
                    )
                    split_ms = max(prev.start_ms, min(union_end, split_ms))
                    shift = split_ms - cur.start_ms
                    prev.end_ms = split_ms
                    cur.start_ms = split_ms
                    cur.end_ms = max(split_ms, union_end)
                    if cur.yrc_words and shift != 0:
                        _clamp_yrc_words_to_line(cur, shift_ms=shift)
                _clamp_yrc_words_to_line(prev)
                if cur.end_ms < cur.start_ms:
                    cur.end_ms = min(duration_ms, cur.start_ms + 500)
                _clamp_yrc_words_to_line(cur)
            else:
                if cur.end_ms < cur.start_ms:
                    cur.end_ms = min(duration_ms, cur.start_ms + 500)
                _clamp_yrc_words_to_line(cur)
        return drafts, offset_ms

    # 情况 2：无时间戳纯文本歌词，优先借 Whisper 整曲字符网格做真实逐句强制对齐，
    # 覆盖率不足时回退按日语假名拍数权重映射到活跃语音区间或全曲占位区间
    weights = [_estimate_mora_weight(ln.text) for ln in lyric_lines]
    total_w = sum(weights) or 1.0

    if whisper_words:
        anchored_intervals = _align_plain_lines_with_whisper(
            lyric_lines,
            whisper_words,
            duration_ms,
            weights,
        )
        if anchored_intervals is not None:
            drafts = []
            for idx, (ln, (s_ms, e_ms)) in enumerate(zip(lyric_lines, anchored_intervals), start=1):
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

    line_start = max(0, int(line_draft.start_ms))
    line_end = max(line_start, int(line_draft.end_ms))

    # 1. 优先用 YRC 逐字/逐词轴（规范化字符网格映射 + 严格边界钳位）
    if line_draft.yrc_words:
        grid_text, grid_times = _build_char_time_grid(
            line_draft.yrc_words,
            min_ms=line_start,
            max_ms=line_end,
            use_kakasi=False,
        )
        if grid_text and grid_times:
            anchors, matched_chars = _match_tokens_to_char_grid(
                tokens, grid_text, grid_times, use_reading=False
            )
            if matched_chars > 0:
                _apply_anchors_and_interpolate(tokens, anchors, line_start, line_end)
                return tokens

        # 若规范化后无匹配（如纯标点或跨书写体），退化为顺序字符网格并严格钳位
        char_times: list[tuple[int, int]] = []
        for yw in line_draft.yrc_words:
            ys = max(line_start, min(line_end, int(yw.start_ms)))
            ye = max(ys, min(line_end, int(yw.end_ms)))
            n = max(len(yw.text), 1)
            step = (ye - ys) / n
            for i in range(n):
                cs = max(line_start, min(line_end, int(round(ys + i * step))))
                ce = max(cs, min(line_end, int(round(ys + (i + 1) * step))))
                char_times.append((cs, ce))
        if char_times:
            pos = 0
            total_chars = len(char_times)
            prev_end = line_start
            for tok in tokens:
                length = max(len(tok.surface), 1)
                start_idx = min(pos, total_chars - 1)
                end_idx = min(pos + length - 1, total_chars - 1)
                s_ms = max(prev_end, min(line_end, char_times[start_idx][0]))
                e_ms = max(s_ms, min(line_end, char_times[end_idx][1]))
                tok.start_ms = s_ms
                tok.end_ms = e_ms
                prev_end = e_ms
                pos += length
            _enforce_token_bounds(tokens, line_start, line_end)
            return tokens

    # 2. 非 YRC 但有句窗内 Whisper 词：字符级网格单调匹配 + 未命中段按拍数权重插值
    in_window = [
        w
        for w in whisper_words
        if w.end_ms >= line_start - 350 and w.start_ms <= line_end + 350
    ]
    if in_window:
        best_anchors: list[tuple[int, int] | None] | None = None
        best_matched = 0

        # 方案 A：原规范化 Whisper 网格 vs token.surface
        raw_grid_text, raw_grid_times = _build_char_time_grid(
            in_window,
            min_ms=line_start,
            max_ms=line_end,
            use_kakasi=False,
        )
        if raw_grid_text and raw_grid_times:
            anc_raw, cnt_raw = _match_tokens_to_char_grid(
                tokens, raw_grid_text, raw_grid_times, use_reading=False
            )
            if cnt_raw > best_matched:
                best_matched = cnt_raw
                best_anchors = anc_raw

        # 方案 B：平假名 Whisper 网格（可选 pykakasi，不可用时安全降级）vs (token.reading or token.surface)
        hira_grid_text, hira_grid_times = _build_char_time_grid(
            in_window,
            min_ms=line_start,
            max_ms=line_end,
            use_kakasi=True,
        )
        if hira_grid_text and hira_grid_times:
            anc_hira, cnt_hira = _match_tokens_to_char_grid(
                tokens, hira_grid_text, hira_grid_times, use_reading=True
            )
            if cnt_hira > best_matched:
                best_matched = cnt_hira
                best_anchors = anc_hira

        if best_anchors is not None and best_matched > 0:
            _apply_anchors_and_interpolate(tokens, best_anchors, line_start, line_end)
            return tokens

    # 3. 无 YRC 且无有效窗口匹配词：按读音拍数权重在 [line_start, line_end] 内平滑分配
    _distribute_tokens_by_weight(tokens, line_start, line_end)
    _enforce_token_bounds(tokens, line_start, line_end)
    return tokens


class VocalAligner:
    """可复用的本地 faster-whisper 纯人声听写与对齐器（按硬件自动选 CUDA/CPU 与模型尺寸）。"""

    def __init__(
        self,
        config: WhisperConfig,
        *,
        force_cpu: bool = False,
        data_dir: str | Path | None = None,
        use_cn_mirror: bool = True,
    ) -> None:
        self._config = config
        self._force_cpu = force_cpu
        self._data_dir = data_dir
        self._use_cn_mirror = use_cn_mirror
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

    def _ensure_loaded(
        self,
        on_progress: Callable[[float, str], None] | None = None,
    ) -> None:
        if self._model is not None:
            return
        ensure_cuda_dll_paths()
        from faster_whisper import WhisperModel

        device, compute_type, model_size = self._resolve_device_and_model()
        self.uses_gpu_vram = device == "cuda"

        dl_progress: Callable[[float, str], None] | None = None
        if on_progress is not None:
            on_progress(0.02, f"正在准备语音对齐模型 ({model_size})...")

            def _map_dl_progress(ratio: float, msg: str) -> None:
                clamped = max(0.0, min(1.0, ratio))
                on_progress(0.02 + 0.08 * clamped, msg)

            dl_progress = _map_dl_progress

        local_model_dir = ensure_whisper_model_cached(
            model_size,
            data_dir=self._data_dir,
            use_cn_mirror=self._use_cn_mirror,
            on_progress=dl_progress,
        )

        # 1. 命中或刚从国内镜像下载至 {data_dir}/models/whisper/... -> 100% 纯离线加载
        if local_model_dir is not None:
            if on_progress is not None:
                on_progress(0.10, f"正在载入语音对齐模型到内存 ({model_size})...")
            logger.info(
                "正在离线加载 faster-whisper 本地模型 %s (device=%s, compute_type=%s)...",
                local_model_dir,
                device,
                compute_type,
            )
            self._model = WhisperModel(
                str(local_model_dir),
                device=device,
                compute_type=compute_type,
                local_files_only=True,
            )
            return

        # 2. 未命中 models/whisper/：先尝试 0 网络本地 HuggingFace 缓存，避免重复联网检查卡顿
        try:
            logger.info(
                "尝试离线加载本地缓存 faster-whisper 模型 %s (device=%s, compute_type=%s)...",
                model_size,
                device,
                compute_type,
            )
            self._model = WhisperModel(
                model_size,
                device=device,
                compute_type=compute_type,
                local_files_only=True,
            )
            if on_progress is not None:
                on_progress(0.10, f"正在载入语音对齐模型到内存 ({model_size})...")
            return
        except Exception as local_exc:
            logger.debug("本地 HF 缓存未命中 %s，准备尝试联网加载: %s", model_size, local_exc)

        # 3. 本地缓存不存在 -> 尝试联网拉取 HF，若失败且未试过国内镜像则自动触发魔搭兜底下载
        try:
            logger.info(
                "正在联网加载 faster-whisper 模型 %s (device=%s, compute_type=%s)...",
                model_size,
                device,
                compute_type,
            )
            self._model = WhisperModel(
                model_size,
                device=device,
                compute_type=compute_type,
            )
            return
        except Exception as online_exc:
            if not self._use_cn_mirror:
                logger.warning(
                    "联网拉取 HuggingFace Whisper 模型 %s 失败，自动尝试阿里魔搭国内镜像兜底下载: %s",
                    model_size,
                    online_exc,
                )
                fallback_dir = ensure_whisper_model_cached(
                    model_size,
                    data_dir=self._data_dir,
                    use_cn_mirror=True,
                    on_progress=dl_progress,
                )
                if fallback_dir is not None:
                    if on_progress is not None:
                        on_progress(0.10, f"正在载入语音对齐模型到内存 ({model_size})...")
                    logger.info(
                        "魔搭兜底下载成功，正在离线加载 faster-whisper 模型 %s (device=%s, compute_type=%s)...",
                        fallback_dir,
                        device,
                        compute_type,
                    )
                    self._model = WhisperModel(
                        str(fallback_dir),
                        device=device,
                        compute_type=compute_type,
                        local_files_only=True,
                    )
                    return
            raise

    def transcribe_vocals(
        self,
        vocals_audio: str | Path,
        *,
        language: str | None = "ja",
        on_progress: Callable[[float, str], None] | None = None,
    ) -> list[WhisperWord]:
        """在纯人声轨上提取带毫秒时间戳的词级听写结果。"""
        self._ensure_loaded(on_progress=on_progress)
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
        language: str | None = "ja",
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
            form_data: dict[str, Any] = {
                "model": self._config.whisper_model,
                "response_format": "verbose_json",
                "timestamp_granularities[]": ["word"],
            }
            if language:
                form_data["language"] = language
            with open(audio_path, "rb") as f:
                resp = client.post(
                    url,
                    headers=headers,
                    data=form_data,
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
        language: str | None = "ja",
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
    data_dir: str | Path | None = None,
    use_cn_mirror: bool = True,
) -> AlignmentBackend:
    """根据 audio_profile 创建对应的对齐后端实例。"""
    profile = audio_profile or config.audio_profile
    if profile == "local_cuda":
        return VocalAligner(
            config.whisper,
            force_cpu=False,
            data_dir=data_dir,
            use_cn_mirror=use_cn_mirror,
        )
    if profile in {"local_directml", "local_cpu"}:
        return VocalAligner(
            config.whisper,
            force_cpu=True,
            data_dir=data_dir,
            use_cn_mirror=use_cn_mirror,
        )
    if profile == "cloud_full":
        return CloudWhisperAligner(config.cloud_audio)
    if profile == "lite_single":
        return SyncedLyricsOrEstimateAligner()
    raise ValueError(f"不支持的 audio_profile: {profile}")
