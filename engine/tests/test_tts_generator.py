"""测试 Step 5 edge-tts 并发预渲染与 .opus 转码。"""

from __future__ import annotations

from pathlib import Path

import pytest

from core.models import LineItem, TTSConfig, VocabItem
from core.tts_generator import generate_tts_assets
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
