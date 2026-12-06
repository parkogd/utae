"""测试 Step 3b / 4.5 MV 片头偏移消除、纯文本对齐与逐词时间戳分配。"""

from __future__ import annotations

import asyncio
import io
import json
from pathlib import Path

import pytest

from core.aligner import (
    AlignedLineDraft,
    WhisperWord,
    _estimate_mora_weight,
    align_lines,
    align_tokens_for_line,
    detect_lyrics_duration_mismatch,
    estimate_mv_offset_ms,
    infer_alignment_quality,
)
from core.lyrics_fetcher import RawLyricLine, TimedWord
from core.models import EngineConfig, LineItem, SongData, SongMeta, TokenItem, VocabItem
from core.progress import ProgressReporter
from core.upgrader import realign_song, upgrade_song_analysis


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


def test_align_tokens_anchors_uneven_whisper_words_non_yrc() -> None:
    """非 YRC 句内存在不均匀 Whisper 词时，token 时间应锚定真实词时间而非均匀分配。"""
    draft = AlignedLineDraft(
        id="l_001",
        start_ms=10_000,
        end_ms=14_000,
        original="さくらひらりまいちる",
    )
    tokens = [
        TokenItem(surface="さくら", reading="さくら", romaji="sakura", start_ms=0, end_ms=0),
        TokenItem(surface="ひらり", reading="ひらり", romaji="hirari", start_ms=0, end_ms=0),
        TokenItem(surface="まいちる", reading="まいちる", romaji="maichiru", start_ms=0, end_ms=0),
    ]
    whisper_words = [
        WhisperWord(text="さくら", start_ms=10_000, end_ms=10_350),
        WhisperWord(text="ひらり", start_ms=10_400, end_ms=13_200),
        WhisperWord(text="まいちる", start_ms=13_250, end_ms=14_000),
    ]

    aligned = align_tokens_for_line(draft, tokens, whisper_words)
    dur0 = aligned[0].end_ms - aligned[0].start_ms
    dur1 = aligned[1].end_ms - aligned[1].start_ms
    dur2 = aligned[2].end_ms - aligned[2].start_ms

    # 中间词真实拖长 2800ms，明显长于首词与尾词，且起止时间贴近 Whisper 词时间
    assert aligned[0].start_ms == 10_000
    assert aligned[0].end_ms == 10_350
    assert aligned[1].start_ms == 10_400
    assert aligned[1].end_ms == 13_200
    assert aligned[2].start_ms == 13_250
    assert aligned[2].end_ms == 14_000
    assert dur1 > dur0 * 4
    assert dur1 > dur2 * 2


def test_align_tokens_missed_first_word_and_single_word_never_invert() -> None:
    """漏听首词或仅听到句中 1 词时，句首 token 锚定到 line.start_ms 且全程单调不倒挂。"""
    # 场景 A：漏听首词「よる」，仅听到后两词
    draft_a = AlignedLineDraft(
        id="l_001",
        start_ms=1_000,
        end_ms=5_000,
        original="よるをこえて",
    )
    tokens_a = [
        TokenItem(surface="よる", reading="よる", romaji="yoru", start_ms=0, end_ms=0),
        TokenItem(surface="を", reading="を", romaji="wo", start_ms=0, end_ms=0),
        TokenItem(surface="こえて", reading="こえて", romaji="koete", start_ms=0, end_ms=0),
    ]
    whisper_a = [
        WhisperWord(text="を", start_ms=2_200, end_ms=2_500),
        WhisperWord(text="こえて", start_ms=2_600, end_ms=4_800),
    ]
    res_a = align_tokens_for_line(draft_a, tokens_a, whisper_a)
    assert res_a[0].start_ms == 1_000
    assert res_a[0].end_ms <= res_a[1].start_ms == 2_200
    assert res_a[1].end_ms <= res_a[2].start_ms
    assert res_a[2].end_ms <= 5_000

    # 场景 B：仅听到句中 1 个词「ひらり」
    draft_b = AlignedLineDraft(
        id="l_002",
        start_ms=2_000,
        end_ms=6_000,
        original="さくらひらりちる",
    )
    tokens_b = [
        TokenItem(surface="さくら", reading="さくら", romaji="sakura", start_ms=0, end_ms=0),
        TokenItem(surface="ひらり", reading="ひらり", romaji="hirari", start_ms=0, end_ms=0),
        TokenItem(surface="ちる", reading="ちる", romaji="chiru", start_ms=0, end_ms=0),
    ]
    whisper_b = [
        WhisperWord(text="ひらり", start_ms=3_400, end_ms=4_200),
    ]
    res_b = align_tokens_for_line(draft_b, tokens_b, whisper_b)
    assert res_b[0].start_ms == 2_000
    assert res_b[0].end_ms == 3_400
    assert res_b[1].start_ms == 3_400
    assert res_b[1].end_ms == 4_200
    assert res_b[2].start_ms == 4_200
    assert res_b[2].end_ms == 6_000


def test_yrc_tail_overflow_and_overlap_monotonic_clamp() -> None:
    """YRC 词尾溢出与重叠行单调性修复后，所有 yrc_words 与 tokens 均严格在 [line.start_ms, line.end_ms] 内。"""
    lyrics = [
        RawLyricLine(
            text="沈むように",
            start_ms=10_000,
            end_ms=13_500,  # 与第 2 句 12_000 重叠
            yrc_words=[
                TimedWord(text="沈む", start_ms=10_000, end_ms=11_000),
                TimedWord(text="ように", start_ms=11_000, end_ms=14_200),  # 严重溢出句尾与下句
            ],
        ),
        RawLyricLine(
            text="溶けてゆく",
            start_ms=12_000,
            end_ms=15_000,
            yrc_words=[
                TimedWord(text="溶けて", start_ms=12_000, end_ms=13_500),
                TimedWord(text="ゆく", start_ms=13_500, end_ms=16_000),  # 溢出句尾
            ],
        ),
    ]
    drafts, _ = align_lines(lyrics, [], duration_ms=30_000)
    assert drafts[0].end_ms <= drafts[1].start_ms

    for draft, raw_tokens in zip(
        drafts,
        [
            [
                TokenItem(surface="沈む", reading="しずむ", romaji="shizumu", start_ms=0, end_ms=0),
                TokenItem(surface="ように", reading="ように", romaji="youni", start_ms=0, end_ms=0),
            ],
            [
                TokenItem(surface="溶けて", reading="とけて", romaji="tokete", start_ms=0, end_ms=0),
                TokenItem(surface="ゆく", reading="ゆく", romaji="yuku", start_ms=0, end_ms=0),
            ],
        ],
    ):
        for yw in draft.yrc_words:
            assert draft.start_ms <= yw.start_ms <= yw.end_ms <= draft.end_ms
        aligned = align_tokens_for_line(draft, raw_tokens, [])
        prev_end = draft.start_ms
        for tok in aligned:
            assert draft.start_ms <= tok.start_ms <= tok.end_ms <= draft.end_ms
            assert tok.start_ms >= prev_end
            prev_end = tok.end_ms


def test_offset_resists_hallucination_and_chorus_repetition_plus_local_refine() -> None:
    """验证偏移估算抗幻觉首词、抗 10 行重复副歌，以及逐句局部精校与 12s 长间奏死亮尾收口。"""
    # 1. 抗幻觉首词：Whisper 在 t=0 输出不相关幻觉文本，候选不足 2 条时应返回 0 而非误偏移 -15000
    hallucination_lyrics = [
        RawLyricLine(text="沈むように溶けてゆく", start_ms=15_000, end_ms=18_000),
    ]
    hallucination_whisper = [
        WhisperWord(text="ご視聴", start_ms=0, end_ms=800),
        WhisperWord(text="ありがとう", start_ms=800, end_ms=1_500),
        WhisperWord(text="ございました", start_ms=1_500, end_ms=2_400),
    ]
    assert estimate_mv_offset_ms(hallucination_lyrics, hallucination_whisper) == 0

    # 2. 抗 10 行重复副歌：10 行相同副歌 + 4 行唯一歌词，真实偏移 +4000ms
    repeated_lyrics = [
        RawLyricLine(text="ララララララ", start_ms=1_000 + i * 2_000, end_ms=2_500 + i * 2_000)
        for i in range(10)
    ] + [
        RawLyricLine(text="静かな夜に星が降る", start_ms=30_000, end_ms=34_000),
        RawLyricLine(text="君の名前を呼んでいる", start_ms=35_000, end_ms=39_000),
        RawLyricLine(text="届かない声を探して", start_ms=40_000, end_ms=44_000),
        RawLyricLine(text="朝焼けの空へ駆け出す", start_ms=45_000, end_ms=49_000),
    ]
    repeated_whisper = [
        WhisperWord(text="ララララララ", start_ms=25_000, end_ms=26_500),  # 故意错位干扰副歌
        WhisperWord(text="静かな夜に星が降る", start_ms=34_000, end_ms=38_000),
        WhisperWord(text="君の名前を呼んでいる", start_ms=39_050, end_ms=43_000),
        WhisperWord(text="届かない声を探して", start_ms=43_950, end_ms=48_000),
        WhisperWord(text="朝焼けの空へ駆け出す", start_ms=49_000, end_ms=53_000),
    ]
    offset = estimate_mv_offset_ms(repeated_lyrics, repeated_whisper)
    assert 3_800 <= offset <= 4_200

    # 3. 逐句局部精校 + 12s 长间奏死亮尾收口
    long_interlude_lyrics = [
        RawLyricLine(text="静かな夜に星が降る", start_ms=10_000, end_ms=22_000),  # 含 12s 死亮尾
        RawLyricLine(text="君の名前を呼んでいる", start_ms=22_000, end_ms=26_000),
        RawLyricLine(text="届かない声を探して", start_ms=26_000, end_ms=30_000),
    ]
    long_interlude_whisper = [
        WhisperWord(text="静かな夜に", start_ms=10_800, end_ms=12_600),
        WhisperWord(text="星が降る", start_ms=12_650, end_ms=14_500),
        WhisperWord(text="君の名前を呼んでいる", start_ms=22_000, end_ms=25_500),
        WhisperWord(text="届かない声を探して", start_ms=26_000, end_ms=29_500),
    ]
    drafts, _ = align_lines(long_interlude_lyrics, long_interlude_whisper, duration_ms=35_000)
    # 首句被局部精校到 ~10_800，且 12s 死亮尾被收口到 14_500 + 350 = 14_850
    assert 10_600 <= drafts[0].start_ms <= 11_000
    assert drafts[0].end_ms == 14_850


def test_estimate_mora_weight_kanji_not_shorter_than_kana() -> None:
    """汉字读音拍数权重不应短于对应假名，且小假名与促音/拨音/长音计拍合理。"""
    assert _estimate_mora_weight("夜", "よる") >= _estimate_mora_weight("よる")
    assert _estimate_mora_weight("夜") > _estimate_mora_weight("よ")
    assert _estimate_mora_weight("きょ") < _estimate_mora_weight("きよ")
    assert _estimate_mora_weight("きっと") == 3.0
    assert _estimate_mora_weight("ラーメン") == 4.0


def test_infer_alignment_quality_coverage_guard() -> None:
    """Whisper 词数远低于歌词行数时，不虚标 aligned。"""
    timed_lyrics = [
        RawLyricLine(text=f"歌詞{i}番目", start_ms=i * 3_000, end_ms=i * 3_000 + 2_500)
        for i in range(10)
    ]
    plain_lyrics = [RawLyricLine(text=f"歌詞{i}番目") for i in range(10)]
    sparse_whisper = [WhisperWord(text="歌詞", start_ms=0, end_ms=500)]

    assert infer_alignment_quality(timed_lyrics, sparse_whisper, line_count=10) == "synced_lyrics"
    assert infer_alignment_quality(plain_lyrics, sparse_whisper, line_count=10) == "unaligned_estimate"
    # 词数达标（>= min(10, max(2, int(10 * 0.4))) = 4）才标记 aligned
    enough_whisper = [WhisperWord(text=f"語{i}", start_ms=i * 500, end_ms=i * 500 + 400) for i in range(4)]
    assert infer_alignment_quality(timed_lyrics, enough_whisper, line_count=10) == "aligned"
    # 单句 1 词属于 100% 覆盖（min(1, max(2, 0)) = 1），不应被误降级
    single_line = [RawLyricLine(text="歌詞", start_ms=0, end_ms=1_000)]
    assert infer_alignment_quality(single_line, sparse_whisper, line_count=1) == "aligned"


def test_upgrade_song_analysis_preserves_non_uniform_token_timing(tmp_path: Path) -> None:
    """upgrade_song_analysis 重分词后应继承原有非均匀词级时间轴，不被抹平为均匀插值。"""
    song_id = "song_upgrade_test"
    song_dir = tmp_path / "songs" / song_id
    song_dir.mkdir(parents=True)
    (song_dir / "original.opus").write_bytes(b"OggS_dummy_opus_content")

    old_song = SongData(
        schema_version=1,
        song_id=song_id,
        meta=SongMeta(
            title="テスト曲",
            artist="テスト歌手",
            duration_ms=20_000,
            source_url="",
            lyrics_source="manual",
            audio_mode="single",
            audio_profile="lite_single",
            analysis_profile="local_nlp",
            alignment_quality="aligned",
        ),
        lines=[
            LineItem(
                id="l_001",
                start_ms=10_000,
                end_ms=14_000,
                original="さくらひらりまいちる",
                translation_natural="樱花翩翩飘落",
                translation_literal="樱花轻轻飞散",
                tokens=[
                    TokenItem(surface="さくら", reading="さくら", romaji="sakura", start_ms=10_000, end_ms=10_400),
                    TokenItem(surface="ひらり", reading="ひらり", romaji="hirari", start_ms=10_400, end_ms=13_500),
                    TokenItem(surface="まいちる", reading="まいちる", romaji="maichiru", start_ms=13_500, end_ms=14_000),
                ],
            )
        ],
        vocab={},
    )
    (song_dir / "song_data.json").write_text(old_song.model_dump_json(indent=2), encoding="utf-8")

    class _StubAnalyzer:
        async def analyze(
            self,
            drafts: list[AlignedLineDraft],
            *,
            song_title: str = "",
            song_artist: str = "",
            on_progress=None,
        ) -> tuple[list[LineItem], dict[str, VocabItem]]:
            assert drafts[0].yrc_words, "upgrade_song_analysis 应把旧 token 时间注入 draft.yrc_words"
            new_line = LineItem(
                id=drafts[0].id,
                start_ms=drafts[0].start_ms,
                end_ms=drafts[0].end_ms,
                original=drafts[0].original,
                translation_natural="樱花翩然飘落",
                translation_literal="樱花轻轻飞舞飘落",
                tokens=[
                    # 故意换一种重分词方式（将 まいちる 拆成 まい + ちる），初始时间戳归零
                    TokenItem(surface="さくら", reading="さくら", romaji="sakura", start_ms=0, end_ms=0),
                    TokenItem(surface="ひらり", reading="ひらり", romaji="hirari", start_ms=0, end_ms=0),
                    TokenItem(surface="まい", reading="まい", romaji="mai", start_ms=0, end_ms=0),
                    TokenItem(surface="ちる", reading="ちる", romaji="chiru", start_ms=0, end_ms=0),
                ],
            )
            return [new_line], {}

        def unload(self) -> None:
            return None

    cfg = EngineConfig()
    cfg.tts.enabled = False
    cfg.analysis_profile = "cloud_llm"

    asyncio.run(
        upgrade_song_analysis(
            song_id,
            data_dir=tmp_path,
            config=cfg,
            analyzer=_StubAnalyzer(),
        )
    )

    upgraded = SongData.model_validate_json((song_dir / "song_data.json").read_text(encoding="utf-8"))
    toks = upgraded.lines[0].tokens
    assert len(toks) == 4
    # 「さくら」与「ひらり」精准继承旧非均匀时间轴，「まい」「ちる」继承 13_500..14_000
    assert toks[0].start_ms == 10_000 and toks[0].end_ms == 10_400
    assert toks[1].start_ms == 10_400 and toks[1].end_ms == 13_500
    assert toks[2].start_ms == 13_500
    assert toks[3].end_ms == 14_000
    assert (toks[1].end_ms - toks[1].start_ms) > (toks[0].end_ms - toks[0].start_ms) * 5


def test_realign_song_dual_track_lossless_and_preserves_assets(tmp_path: Path) -> None:
    """realign_song 对双轨歌包无损重对轴：保留音轨/封面/TTS/notes，修正句轴与非均匀 token 轴并标记 notes_may_be_stale。"""
    song_id = "song_realign_dual"
    song_dir = tmp_path / "songs" / song_id
    tts_dir = song_dir / "tts"
    notes_dir = tmp_path / "user_data" / "notes"
    tts_dir.mkdir(parents=True)
    notes_dir.mkdir(parents=True)

    vocals_bytes = b"OggS_vocals_payload"
    inst_bytes = b"OggS_instrumental_payload"
    cover_bytes = b"\xff\xd8\xff\xe0_cover_jpg"
    line_tts_bytes = b"OggS_line_tts"
    vocab_tts_bytes = b"OggS_vocab_tts"
    notes_text = json.dumps(
        {"song_id": song_id, "lyrics_offset_ms": 250, "starred_lines": ["l_001"]},
        ensure_ascii=False,
    )

    (song_dir / "vocals.opus").write_bytes(vocals_bytes)
    (song_dir / "instrumental.opus").write_bytes(inst_bytes)
    (song_dir / "cover.jpg").write_bytes(cover_bytes)
    (tts_dir / "l_001.opus").write_bytes(line_tts_bytes)
    (tts_dir / "v_001.opus").write_bytes(vocab_tts_bytes)
    notes_path = notes_dir / f"{song_id}.json"
    notes_path.write_text(notes_text, encoding="utf-8")

    # 构造旧歌包：整体比真实人声早 4000ms，且 token 为均匀平分轴
    old_song = SongData(
        schema_version=1,
        song_id=song_id,
        meta=SongMeta(
            title="夜に駆ける",
            artist="YOASOBI",
            duration_ms=40_000,
            source_url="https://example.com/bv",
            lyrics_source="netease",
            audio_mode="dual",
            audio_profile="local_cuda",
            analysis_profile="cloud_llm",
            alignment_quality="synced_lyrics",
        ),
        lines=[
            LineItem(
                id="l_001",
                start_ms=10_000,
                end_ms=14_000,
                original="さくらひらりまいちる",
                translation_natural="樱花翩翩飘落",
                translation_literal="樱花轻轻飞散",
                tts_file="tts/l_001.opus",
                tokens=[
                    TokenItem(surface="さくら", reading="さくら", romaji="sakura", start_ms=10_000, end_ms=11_333, vocab_id="v_001"),
                    TokenItem(surface="ひらり", reading="ひらり", romaji="hirari", start_ms=11_333, end_ms=12_666),
                    TokenItem(surface="まいちる", reading="まいちる", romaji="maichiru", start_ms=12_666, end_ms=14_000),
                ],
            ),
            LineItem(
                id="l_002",
                start_ms=15_000,
                end_ms=19_000,
                original="よるをこえてゆこう",
                translation_natural="跨越黑夜前行",
                translation_literal="越过夜晚走吧",
                tts_file="",
                tokens=[
                    TokenItem(surface="よるを", reading="よるを", romaji="yoruwo", start_ms=15_000, end_ms=17_000),
                    TokenItem(surface="こえてゆこう", reading="こえてゆこう", romaji="koeteyukou", start_ms=17_000, end_ms=19_000),
                ],
            ),
        ],
        vocab={
            "v_001": VocabItem(
                lemma="桜",
                reading="さくら",
                pos="名词",
                meaning_in_context="樱花",
                tts_file="tts/v_001.opus",
            )
        },
    )
    (song_dir / "song_data.json").write_text(old_song.model_dump_json(indent=2), encoding="utf-8")

    class _StubAligner:
        uses_gpu_vram = False

        def transcribe_vocals(self, vocals_audio, *, language="ja", on_progress=None):
            assert Path(vocals_audio).name == "vocals.opus"
            if on_progress:
                on_progress(1.0, "ok")
            return [
                WhisperWord(text="さくら", start_ms=14_000, end_ms=14_350),
                WhisperWord(text="ひらり", start_ms=14_400, end_ms=17_200),
                WhisperWord(text="まいちる", start_ms=17_250, end_ms=18_000),
                WhisperWord(text="よるを", start_ms=19_000, end_ms=20_200),
                WhisperWord(text="こえてゆこう", start_ms=20_300, end_ms=23_000),
            ]

        def unload(self) -> None:
            return None

    stream = io.StringIO()
    reporter = ProgressReporter(stream=stream)
    cfg = EngineConfig(audio_profile="local_cuda")

    asyncio.run(
        realign_song(
            song_id,
            data_dir=tmp_path,
            config=cfg,
            aligner=_StubAligner(),
            reporter=reporter,
        )
    )

    # 1. 所有静态资产与个人笔记原封不动
    assert (song_dir / "vocals.opus").read_bytes() == vocals_bytes
    assert (song_dir / "instrumental.opus").read_bytes() == inst_bytes
    assert (song_dir / "cover.jpg").read_bytes() == cover_bytes
    assert (tts_dir / "l_001.opus").read_bytes() == line_tts_bytes
    assert (tts_dir / "v_001.opus").read_bytes() == vocab_tts_bytes
    assert notes_path.read_text(encoding="utf-8") == notes_text

    # 2. song_data.json 句轴与 token 轴被修正为贴近 Whisper，且 meta 非对齐字段未变
    realigned = SongData.model_validate_json((song_dir / "song_data.json").read_text(encoding="utf-8"))
    assert realigned.meta.audio_mode == "dual"
    assert realigned.meta.audio_profile == "local_cuda"
    assert realigned.meta.analysis_profile == "cloud_llm"
    assert realigned.meta.lyrics_source == "netease"
    assert realigned.meta.alignment_quality == "aligned"
    assert realigned.lines[0].tts_file == "tts/l_001.opus"
    assert realigned.vocab["v_001"].tts_file == "tts/v_001.opus"

    assert 13_800 <= realigned.lines[0].start_ms <= 14_200
    toks0 = realigned.lines[0].tokens
    assert toks0[0].start_ms == 14_000 and toks0[0].end_ms == 14_350
    assert toks0[1].start_ms == 14_400 and toks0[1].end_ms == 17_200
    assert toks0[2].start_ms == 17_250 and toks0[2].end_ms == 18_000

    # 3. 曲库索引已更新，且 completed 事件带 notes_may_be_stale=True
    assert (tmp_path / "library_index.json").is_file()
    events = [json.loads(line) for line in stream.getvalue().splitlines() if line.strip()]
    completed = [e for e in events if e.get("stage") == "completed"]
    assert len(completed) == 1
    assert completed[0]["song_id"] == song_id
    assert completed[0]["notes_may_be_stale"] is True


def test_realign_song_rejects_lite_single_without_modifying_song_data(tmp_path: Path) -> None:
    """lite_single 档位下 realign_song 应直接报错且不修改原 song_data.json。"""
    song_id = "song_realign_lite"
    song_dir = tmp_path / "songs" / song_id
    song_dir.mkdir(parents=True)
    (song_dir / "original.opus").write_bytes(b"OggS_single")

    old_song = SongData(
        schema_version=1,
        song_id=song_id,
        meta=SongMeta(
            title="テスト",
            artist="歌手",
            duration_ms=10_000,
            source_url="",
            lyrics_source="manual",
            audio_mode="single",
            audio_profile="lite_single",
            analysis_profile="local_nlp",
            alignment_quality="unaligned_estimate",
        ),
        lines=[LineItem(id="l_001", start_ms=500, end_ms=4000, original="さくら", tokens=[])],
        vocab={},
    )
    original_json = old_song.model_dump_json(indent=2)
    (song_dir / "song_data.json").write_text(original_json, encoding="utf-8")

    cfg = EngineConfig(audio_profile="lite_single")
    with pytest.raises(RuntimeError, match="lite_single"):
        asyncio.run(realign_song(song_id, data_dir=tmp_path, config=cfg))

    assert (song_dir / "song_data.json").read_text(encoding="utf-8") == original_json


def test_realign_song_aborts_on_empty_whisper_words(tmp_path: Path) -> None:
    """Whisper 返回空词列表时 realign_song 应报错中止且绝不覆盖原 song_data.json。"""
    song_id = "song_realign_empty"
    song_dir = tmp_path / "songs" / song_id
    song_dir.mkdir(parents=True)
    (song_dir / "vocals.opus").write_bytes(b"OggS_vocals")

    old_song = SongData(
        schema_version=1,
        song_id=song_id,
        meta=SongMeta(
            title="テスト",
            artist="歌手",
            duration_ms=15_000,
            source_url="",
            lyrics_source="netease",
            audio_mode="dual",
            audio_profile="local_cuda",
            analysis_profile="cloud_llm",
            alignment_quality="synced_lyrics",
        ),
        lines=[LineItem(id="l_001", start_ms=2000, end_ms=5000, original="さくら", tokens=[])],
        vocab={},
    )
    original_json = old_song.model_dump_json(indent=2)
    (song_dir / "song_data.json").write_text(original_json, encoding="utf-8")

    class _EmptyAligner:
        uses_gpu_vram = False

        def transcribe_vocals(self, vocals_audio, *, language="ja", on_progress=None):
            return []

        def unload(self) -> None:
            return None

    cfg = EngineConfig(audio_profile="local_cuda")
    with pytest.raises(RuntimeError, match="未识别到有效人声词"):
        asyncio.run(
            realign_song(
                song_id,
                data_dir=tmp_path,
                config=cfg,
                aligner=_EmptyAligner(),
            )
        )

    assert (song_dir / "song_data.json").read_text(encoding="utf-8") == original_json


def test_align_plain_text_lyrics_anchors_uneven_whisper_windows() -> None:
    """无时间戳纯文本歌词在 Whisper 词流充足时，应锚定真实非均匀唱词窗口而非盲目均摊。"""
    lyrics = [
        RawLyricLine(text="さくらひらりまいちる"),
        RawLyricLine(text="きみのなまえをよぶよ"),
        RawLyricLine(text="あさやけのそらへかけだす"),
    ]
    # 第 1 句在 5s..8s，中间有 18s 间奏，第 2 句在 26s..29s，第 3 句在 30s..34s
    whisper_words = [
        WhisperWord(text="さくら", start_ms=5_000, end_ms=6_000),
        WhisperWord(text="ひらり", start_ms=6_100, end_ms=7_000),
        WhisperWord(text="まいちる", start_ms=7_100, end_ms=8_000),
        WhisperWord(text="きみのなまえを", start_ms=26_000, end_ms=27_800),
        WhisperWord(text="よぶよ", start_ms=27_900, end_ms=29_000),
        WhisperWord(text="あさやけのそらへ", start_ms=30_000, end_ms=32_500),
        WhisperWord(text="かけだす", start_ms=32_600, end_ms=34_000),
    ]

    drafts, offset = align_lines(lyrics, whisper_words, duration_ms=45_000)
    assert offset == 0
    assert len(drafts) == 3
    # 若盲目均摊到 5s..34s，第 1 句会拖到 ~14s、第 2 句会在 ~14s..23s；
    # 真实强制对齐后应精准锚定在各自的真实窗口
    assert drafts[0].start_ms == 5_000
    assert drafts[0].end_ms == 8_000
    assert drafts[1].start_ms == 26_000
    assert drafts[1].end_ms == 29_000
    assert drafts[2].start_ms == 30_000
    assert drafts[2].end_ms == 34_000
    assert drafts[0].end_ms <= drafts[1].start_ms <= drafts[1].end_ms <= drafts[2].start_ms <= drafts[2].end_ms


def test_local_refine_shifts_end_ms_and_never_collapses_line_to_300ms() -> None:
    """回归测试（群青赞歌实测场景）：局部精校后移句首时必须同步更新句尾，绝不压成 300ms 残废句。"""
    # 前两句旧 LRC 比真实人声早约 1710ms；后三句与人声零偏移，确保全局 offset_ms 稳定为 0，
    # 专门验证 _refine_timed_drafts_with_whisper 的局部句首/句尾联合精校。
    lyrics = [
        RawLyricLine(text="繋がっていたいって", start_ms=22_400, end_ms=24_100),
        RawLyricLine(text="信じられる言葉", start_ms=24_100, end_ms=25_800),
        RawLyricLine(text="静かな夜に星が降る", start_ms=30_000, end_ms=33_000),
        RawLyricLine(text="君の名前を呼んでいる", start_ms=34_000, end_ms=37_000),
        RawLyricLine(text="朝焼けの空へ駆け出す", start_ms=38_000, end_ms=41_000),
    ]
    whisper_words = [
        # l_001 真实唱词 24110..25830（含轻微尾词同音误听：いたいって -> 抱いて）
        WhisperWord(text="繋がって", start_ms=24_110, end_ms=25_050),
        WhisperWord(text="抱いて", start_ms=25_050, end_ms=25_830),
        # l_002 真实唱词 25830..27490
        WhisperWord(text="信じられる", start_ms=25_830, end_ms=26_850),
        WhisperWord(text="言葉", start_ms=26_850, end_ms=27_490),
        # 后三句零偏移锚点
        WhisperWord(text="静かな夜に星が降る", start_ms=30_000, end_ms=33_000),
        WhisperWord(text="君の名前を呼んでいる", start_ms=34_000, end_ms=37_000),
        WhisperWord(text="朝焼けの空へ駆け出す", start_ms=38_000, end_ms=41_000),
    ]

    drafts, applied_offset = align_lines(lyrics, whisper_words, duration_ms=60_000)
    assert abs(applied_offset) <= 200

    # l_001 起点贴近 24110、终点贴近 25830，时长 >= 1400ms（绝不被压成 300ms）
    assert 23_900 <= drafts[0].start_ms <= 24_300
    assert 25_600 <= drafts[0].end_ms <= 26_050
    assert (drafts[0].end_ms - drafts[0].start_ms) >= 1_400

    # l_002 起点贴近 25830、终点贴近 27490，时长 >= 1400ms
    assert 25_650 <= drafts[1].start_ms <= 26_050
    assert 27_250 <= drafts[1].end_ms <= 27_700
    assert (drafts[1].end_ms - drafts[1].start_ms) >= 1_400
    assert drafts[0].end_ms <= drafts[1].start_ms

    # 逐词对齐后所有 token 均有严格正时长，无 0ms 堆叠
    tokens_l1 = [
        TokenItem(surface="繋がって", reading="つながって", romaji="tsunagatte", start_ms=0, end_ms=0),
        TokenItem(surface="いたい", reading="いたい", romaji="itai", start_ms=0, end_ms=0),
        TokenItem(surface="って", reading="って", romaji="tte", start_ms=0, end_ms=0),
    ]
    tokens_l2 = [
        TokenItem(surface="信じられる", reading="しんじられる", romaji="shinjirareru", start_ms=0, end_ms=0),
        TokenItem(surface="言葉", reading="ことば", romaji="kotoba", start_ms=0, end_ms=0),
    ]
    for draft, raw_tokens in ((drafts[0], tokens_l1), (drafts[1], tokens_l2)):
        aligned = align_tokens_for_line(draft, raw_tokens, whisper_words)
        prev_end = draft.start_ms
        for tok in aligned:
            assert tok.end_ms > tok.start_ms, f"发现 0ms 堆叠 token: {tok}"
            assert draft.start_ms <= tok.start_ms <= tok.end_ms <= draft.end_ms
            assert tok.start_ms >= prev_end
            prev_end = tok.end_ms


def test_adjacent_repeat_chorus_lines_never_steal_words_or_collapse() -> None:
    """回归测试（群青赞歌复读副歌）：相邻以「走れ」开头的复读句绝不回头抢词、绝不压成 300ms 跳句。"""
    lyrics = [
        # 故意把旧 LRC 的前两句弄偏超过 3 秒并压成 300ms 坏轴
        RawLyricLine(text="不格好なまんまでいいから", start_ms=72_500, end_ms=72_800),
        RawLyricLine(text="走れ その歩幅で", start_ms=75_500, end_ms=75_800),
        RawLyricLine(text="走れ 声 轟かせてくれ", start_ms=81_740, end_ms=84_320),
        RawLyricLine(text="期待と不安を同じくらい抱きしめて", start_ms=84_320, end_ms=89_500),
    ]
    whisper_words = [
        WhisperWord(text="不格好な", start_ms=76_030, end_ms=77_200),
        WhisperWord(text="まんまで", start_ms=77_200, end_ms=78_300),
        WhisperWord(text="いいから", start_ms=78_300, end_ms=79_420),
        WhisperWord(text="走れ", start_ms=79_420, end_ms=80_200),
        WhisperWord(text="その", start_ms=80_200, end_ms=80_750),
        WhisperWord(text="歩幅で", start_ms=80_750, end_ms=81_740),
        WhisperWord(text="走れ", start_ms=81_740, end_ms=82_450),
        WhisperWord(text="声", start_ms=82_450, end_ms=83_000),
        WhisperWord(text="轟かせてくれ", start_ms=83_000, end_ms=84_320),
        WhisperWord(text="期待と不安を", start_ms=84_320, end_ms=86_200),
        WhisperWord(text="同じくらい", start_ms=86_200, end_ms=87_700),
        WhisperWord(text="抱きしめて", start_ms=87_700, end_ms=89_500),
    ]

    drafts, _ = align_lines(lyrics, whisper_words, duration_ms=100_000)
    assert len(drafts) == 4

    # 四句严格单调顺序对齐到各自真实 Whisper 区间（第 2 句拿第 1 个「走れ」、第 3 句拿第 2 个「走れ」）
    assert 75_800 <= drafts[0].start_ms <= 76_200
    assert 79_200 <= drafts[0].end_ms <= 79_600
    assert 79_200 <= drafts[1].start_ms <= 79_600
    assert 81_500 <= drafts[1].end_ms <= 81_900
    assert 81_500 <= drafts[2].start_ms <= 81_900
    assert 84_100 <= drafts[2].end_ms <= 84_500
    assert 84_100 <= drafts[3].start_ms <= 84_500
    assert 89_300 <= drafts[3].end_ms <= 89_700

    for i, d in enumerate(drafts):
        assert (d.end_ms - d.start_ms) >= 1_000, f"第 {i} 句被异常压缩: {d}"
        if i > 0:
            assert drafts[i - 1].end_ms <= d.start_ms


def test_align_tokens_guarantees_no_zero_duration_tokens_when_line_has_span() -> None:
    """回归测试：尾词未命中且前词贴死句尾边界时，align_tokens_for_line 仍保证无 0ms 瞬闪 token。"""
    draft = AlignedLineDraft(
        id="l_001",
        start_ms=10_000,
        end_ms=12_400,
        original="答えを握ってる",
    )
    tokens = [
        TokenItem(surface="答え", reading="こたえ", romaji="kotae", start_ms=0, end_ms=0),
        TokenItem(surface="を", reading="を", romaji="wo", start_ms=0, end_ms=0),
        TokenItem(surface="握っ", reading="にぎっ", romaji="nigi", start_ms=0, end_ms=0),
        TokenItem(surface="てる", reading="てる", romaji="teru", start_ms=0, end_ms=0),
    ]
    # 前词「握っ」仅 150ms 且直接贴死句尾 12_400，尾词「てる」未命中 Whisper
    whisper_words = [
        WhisperWord(text="答え", start_ms=10_000, end_ms=11_400),
        WhisperWord(text="を", start_ms=11_400, end_ms=12_250),
        WhisperWord(text="握っ", start_ms=12_250, end_ms=12_400),
    ]

    aligned = align_tokens_for_line(draft, tokens, whisper_words)
    prev_end = draft.start_ms
    for tok in aligned:
        assert tok.end_ms > tok.start_ms, f"发现 0ms 瞬闪 token: {tok}"
        assert draft.start_ms <= tok.start_ms < tok.end_ms <= draft.end_ms
        assert tok.start_ms >= prev_end
        prev_end = tok.end_ms


def test_monotonic_gap_interpolation_does_not_swallow_long_interlude() -> None:
    """回归测试：两锚点间含 12s 纯音乐间奏且夹缝句仅识别出尾词时，不得提前死亮吞噬间奏。"""
    whisper_words = [
        # l_022: 89480..93440（高置信锚点）
        WhisperWord(text="不格好な", start_ms=89_480, end_ms=90_800),
        WhisperWord(text="まんまで", start_ms=90_800, end_ms=92_100),
        WhisperWord(text="いいから", start_ms=92_100, end_ms=93_440),
        # 93440..108690 为超长纯音乐间奏与 l_023 轻声漏听前段；仅尾词被识别
        WhisperWord(text="手を振る", start_ms=108_690, end_ms=109_790),
        # l_024: 109790..112250（高置信锚点）
        WhisperWord(text="朝焼けの", start_ms=109_790, end_ms=110_950),
        WhisperWord(text="空へ駆け出すよ", start_ms=110_950, end_ms=112_250),
    ]

    # 场景 1：带旧 LRC 时间戳（旧 LRC 把 12s 间奏死亮拉进了 l_023）
    timed_lyrics = [
        RawLyricLine(text="不格好なまんまでいいから", start_ms=89_480, end_ms=93_440),
        RawLyricLine(text="しずかなよるのむこうで手を振る", start_ms=93_440, end_ms=109_790),
        RawLyricLine(text="朝焼けの空へ駆け出すよ", start_ms=109_790, end_ms=112_250),
    ]
    timed_drafts, _ = align_lines(timed_lyrics, whisper_words, duration_ms=120_000)
    assert len(timed_drafts) == 3
    l22, l23, l24 = timed_drafts
    assert l22.end_ms <= 93_600
    assert l23.start_ms >= 103_000, f"l_023 提前在间奏亮起: {l23}"
    assert 108_690 <= l23.end_ms <= 109_790
    assert 1_500 <= (l23.end_ms - l23.start_ms) < 6_500
    assert l22.end_ms <= l23.start_ms < l23.end_ms <= l24.start_ms

    # 场景 2：无时间戳纯文本歌词，同样应将 l_023 锚定在尾词合理区间而不吞噬间奏
    plain_lyrics = [
        RawLyricLine(text="不格好なまんまでいいから"),
        RawLyricLine(text="しずかなよるのむこうで手を振る"),
        RawLyricLine(text="朝焼けの空へ駆け出すよ"),
    ]
    plain_drafts, _ = align_lines(plain_lyrics, whisper_words, duration_ms=120_000)
    assert len(plain_drafts) == 3
    p22, p23, p24 = plain_drafts
    assert p22.end_ms <= 93_600
    assert p23.start_ms >= 103_000, f"纯文本 l_023 提前在间奏亮起: {p23}"
    assert 108_690 <= p23.end_ms <= 109_790
    assert 1_500 <= (p23.end_ms - p23.start_ms) < 6_500
    assert p22.end_ms <= p23.start_ms < p23.end_ms <= p24.start_ms
