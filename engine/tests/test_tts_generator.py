"""测试 Step 5 edge-tts 并发预渲染与 .opus 转码。"""

from __future__ import annotations

from pathlib import Path

import pytest

from core.models import LineItem, TTSConfig, TokenItem, VocabItem
from core.tts_generator import generate_tts_assets
from core.upgrader import collect_reusable_tts
from tests.conftest import write_sine_wav


@pytest.mark.asyncio
async def test_generate_tts_assets_renders_opus_and_reuses_existing(tmp_path: Path) -> None:
    calls: list[tuple[str, str]] = []

    async def fake_synth(text: str, voice: str, rate: str, out_path: Path) -> None:
        calls.append((text, rate))
        # 写入真实 WAV（ffmpeg 可无差别转码为 .opus）
        write_sine_wav(out_path, duration_sec=0.3, sample_rate=24000)

    lines = [
        LineItem(id="l_001", start_ms=0, end_ms=2000, original="沈むように"),
    ]
    vocab = {
        "v_001": VocabItem(lemma="沈む", reading="しずむ", pos="动词", meaning_in_context="沉沦"),
    }

    tts_dir = tmp_path / "tts"
    cfg = TTSConfig(voice="ja-JP-NanamiNeural", line_rate="-15%", vocab_rate="+0%", max_concurrency=2)

    stats = await generate_tts_assets(lines, vocab, tts_dir, cfg, synthesize_fn=fake_synth)
    assert stats == {"total": 2, "succeeded": 2, "failed": 0}
    assert (tts_dir / "v_001.opus").is_file()
    assert (tts_dir / "l_001.opus").is_file()
    assert vocab["v_001"].tts_file == "tts/v_001.opus"
    assert lines[0].tts_file == "tts/l_001.opus"
    assert ("しずむ", "+0%") in calls
    assert ("沈むように", "-15%") in calls

    # 二次运行跳过已生成文件，不重复请求
    calls.clear()
    stats2 = await generate_tts_assets(lines, vocab, tts_dir, cfg, synthesize_fn=fake_synth)
    assert stats2["succeeded"] == 2
    assert calls == []


@pytest.mark.asyncio
async def test_generate_token_tts_deduplicates_surface_reading_and_reuses_on_upgrade(
    tmp_path: Path,
) -> None:
    """全曲分词按 (surface, reading) 去重生成 t_xxx.opus（含 vocab_id=None），升级时按原词复用。"""
    calls: list[tuple[str, str]] = []

    async def fake_synth(text: str, voice: str, rate: str, out_path: Path) -> None:
        calls.append((text, rate))
        write_sine_wav(out_path, duration_sec=0.25, sample_rate=24000)

    lines = [
        LineItem(
            id="l_001",
            start_ms=0,
            end_ms=2000,
            original="強くすれば",
            tokens=[
                TokenItem(surface="強く", reading="つよく", start_ms=0, end_ms=1000, vocab_id="v_001"),
                TokenItem(surface="すれば", reading="すれば", start_ms=1000, end_ms=2000, vocab_id=None),
            ],
        ),
        LineItem(
            id="l_002",
            start_ms=2000,
            end_ms=4000,
            original="強く",
            tokens=[
                # 重复的 (強く, つよく) 应复用同一个 t_001.opus，不重复合成
                TokenItem(surface="強く", reading="つよく", start_ms=2000, end_ms=4000, vocab_id="v_001"),
            ],
        ),
    ]
    vocab = {
        "v_001": VocabItem(lemma="強い", reading="つよい", pos="形容词", meaning_in_context="坚强地"),
    }

    tts_dir = tmp_path / "tts"
    cfg = TTSConfig(voice="ja-JP-NanamiNeural", line_rate="-15%", vocab_rate="+0%", max_concurrency=2)
    stats = await generate_tts_assets(lines, vocab, tts_dir, cfg, synthesize_fn=fake_synth)

    # 1 vocab + 2 unique tokens (強く/つよく, すれば/すれば) + 2 lines = 5
    assert stats == {"total": 5, "succeeded": 5, "failed": 0}
    assert lines[0].tokens[0].tts_file == "tts/t_001.opus"
    assert lines[0].tokens[1].tts_file == "tts/t_002.opus"
    assert lines[1].tokens[0].tts_file == "tts/t_001.opus"
    assert (tts_dir / "t_001.opus").is_file()
    assert (tts_dir / "t_002.opus").is_file()
    assert ("つよく", "+0%") in calls
    assert ("すれば", "+0%") in calls
    assert calls.count(("つよく", "+0%")) == 1

    # 升级分析后分词顺序变化：すれば 变为首位 t_001，強く 变为 t_002，应按 (surface, reading) 正确复用
    new_lines = [
        LineItem(
            id="l_001",
            start_ms=0,
            end_ms=2000,
            original="すれば強く",
            tokens=[
                TokenItem(surface="すれば", reading="すれば", start_ms=0, end_ms=1000, vocab_id=None),
                TokenItem(surface="強く", reading="つよく", start_ms=1000, end_ms=2000, vocab_id="v_001"),
            ],
        )
    ]
    dest = tmp_path / "upgraded_tts"
    reused = collect_reusable_tts(
        tts_dir,
        old_lines=lines,
        old_vocab=vocab,
        new_lines=new_lines,
        new_vocab=vocab,
        dest_dir=dest,
    )
    assert reused["tokens"] == 2
    assert (dest / "t_001.opus").read_bytes() == (tts_dir / "t_002.opus").read_bytes()
    assert (dest / "t_002.opus").read_bytes() == (tts_dir / "t_001.opus").read_bytes()

    # 默认语速：单句精读放慢至 -18%，单词保持清晰自然 -5%
    default_cfg = TTSConfig()
    assert default_cfg.line_rate == "-18%"
    assert default_cfg.vocab_rate == "-5%"
