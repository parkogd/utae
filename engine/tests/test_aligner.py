"""测试 Step 3b / 4.5 MV 片头偏移消除、纯文本对齐与逐词时间戳分配。"""

from __future__ import annotations

from core.aligner import (
    WhisperWord,
    align_lines,
    align_tokens_for_line,
    estimate_mv_offset_ms,
)
from core.lyrics_fetcher import RawLyricLine, TimedWord
from core.models import TokenItem


def test_estimate_mv_offset_eliminates_5s_intro() -> None:
    """模拟 B 站 MV 比网易云多出 5000ms 片头，校验偏移估算精度。"""
    lyrics = [
        RawLyricLine(text="沈むように溶けてゆくように", start_ms=10_000, end_ms=14_000),
        RawLyricLine(text="二人だけの空が広がる夜に", start_ms=15_000, end_ms=19_000),
        RawLyricLine(text="さよならだけだった", start_ms=20_000, end_ms=23_000),
    ]
    whisper_words = [
        WhisperWord(text="沈むように", start_ms=15_050, end_ms=17_000),
        WhisperWord(text="溶けてゆくように", start_ms=17_050, end_ms=19_000),
        WhisperWord(text="二人だけの空が", start_ms=20_000, end_ms=22_000),
        WhisperWord(text="広がる夜に", start_ms=22_050, end_ms=24_000),
        WhisperWord(text="さよならだけだった", start_ms=25_000, end_ms=28_000),
    ]

    offset = estimate_mv_offset_ms(lyrics, whisper_words)
    assert 4800 <= offset <= 5200

    drafts, applied_offset = align_lines(lyrics, whisper_words, duration_ms=60_000)
    assert applied_offset == offset
    assert 14_800 <= drafts[0].start_ms <= 15_200
    assert "沈む" in drafts[0].whisper_heard


def test_align_plain_text_lyrics_monotonic() -> None:
    lyrics = [
        RawLyricLine(text="沈むように"),
        RawLyricLine(text="溶けてゆくように"),
    ]
    whisper_words = [
        WhisperWord(text="しずむ", start_ms=5000, end_ms=7000),
        WhisperWord(text="とけてゆく", start_ms=7500, end_ms=12000),
    ]
    drafts, offset = align_lines(lyrics, whisper_words, duration_ms=20_000)
    assert offset == 0
    assert len(drafts) == 2
    assert drafts[0].start_ms == 5000
    assert drafts[0].end_ms <= drafts[1].start_ms
    assert drafts[1].end_ms <= 20_000


def test_align_tokens_uses_yrc_when_present() -> None:
    lyrics = [
        RawLyricLine(
            text="沈むように",
            start_ms=10_000,
            end_ms=12_000,
            yrc_words=[
                TimedWord(text="沈む", start_ms=10_000, end_ms=10_800),
                TimedWord(text="ように", start_ms=10_800, end_ms=12_000),
            ],
        )
    ]
    drafts, _ = align_lines(lyrics, [], duration_ms=30_000)
    tokens = [
        TokenItem(surface="沈む", reading="しずむ", romaji="shizumu", start_ms=0, end_ms=0),
        TokenItem(surface="ように", reading="ように", romaji="youni", start_ms=0, end_ms=0),
    ]
    aligned = align_tokens_for_line(drafts[0], tokens, [])
    assert aligned[0].start_ms == 10_000
    assert aligned[0].end_ms == 10_800
    assert aligned[1].start_ms == 10_800
    assert aligned[1].end_ms == 12_000
