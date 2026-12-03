"""测试 Step 3b / 4.5 MV 片头偏移消除、纯文本对齐与逐词时间戳分配。"""

from __future__ import annotations

from core.aligner import (
    WhisperWord,
    align_lines,
    align_tokens_for_line,
    detect_lyrics_duration_mismatch,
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


def test_game_size_lyrics_mismatch_detection_and_no_tail_stretch() -> None:
    """Game size 片段歌词配全曲完整音频时，不把尾句硬拉扯到全曲末尾，并准确标记时长不一致。"""
    # 1. 带时间戳歌词：尾句 end_ms 异常被拉到 240s，应截断合理句长并标记 mismatch
    lrc_lines = [
        RawLyricLine(text="沈むように溶けてゆくように", start_ms=10_000, end_ms=14_000),
        RawLyricLine(text="二人だけの空が広がる夜に", start_ms=15_000, end_ms=240_000),
    ]
    drafts, _ = align_lines(lrc_lines, [], duration_ms=240_000)
    assert drafts[-1].end_ms <= 30_000
    check = detect_lyrics_duration_mismatch(drafts, audio_duration_ms=240_000)
    assert check.lyrics_duration_mismatch is True
    assert check.lyrics_span_ms == drafts[-1].end_ms
    assert check.audio_duration_ms == 240_000

    # 2. 纯文本片段歌词配长音频：不被强行均匀拉扯到 240s 末尾
    plain_lines = [
        RawLyricLine(text="第一句の歌詞"),
        RawLyricLine(text="第二句の歌詞"),
        RawLyricLine(text="第三句の歌詞"),
        RawLyricLine(text="最後のフレーズ"),
    ]
    plain_drafts, _ = align_lines(plain_lines, [], duration_ms=240_000)
    assert plain_drafts[-1].end_ms < 100_000
    plain_check = detect_lyrics_duration_mismatch(plain_drafts, audio_duration_ms=240_000)
    assert plain_check.lyrics_duration_mismatch is True

    # 3. 正常完整歌曲含长尾奏（240s 音频、歌词到 200s，差值 40s 但占比 83% >= 72%）：不应误报
    normal_lines = [
        RawLyricLine(text="第一句の歌詞", start_ms=10_000, end_ms=14_000),
        RawLyricLine(text="最後のフレーズ", start_ms=196_000, end_ms=200_000),
    ]
    normal_drafts, _ = align_lines(normal_lines, [], duration_ms=240_000)
    normal_check = detect_lyrics_duration_mismatch(normal_drafts, audio_duration_ms=240_000)
    assert normal_check.lyrics_duration_mismatch is False
