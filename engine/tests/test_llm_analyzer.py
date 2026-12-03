"""测试 Step 4 DeepSeek 解析、分片词典去重、JSON 异常重试与 rhythm_tags 标注。"""

from __future__ import annotations

import json
from types import SimpleNamespace

import pytest

from core.aligner import AlignedLineDraft
from core.llm_analyzer import analyze_lyrics_with_llm, detect_rhythm_tags
from core.models import DeepSeekConfig


def test_detect_rhythm_tags_sokuon_chouon_hatsuon() -> None:
    assert detect_rhythm_tags("きっと") == ["sokuon"]
    assert detect_rhythm_tags("ヒーロー") == ["chouon"]
    assert detect_rhythm_tags("せかい") == []
    assert detect_rhythm_tags("しんぞう") == ["chouon", "hatsuon"]
    assert detect_rhythm_tags("ずっとずっとんー") == ["sokuon", "chouon", "hatsuon"]


class _FakeCompletions:
    def __init__(self, responses: list[str]) -> None:
        self._responses = list(responses)
        self.calls = 0
        self.last_messages: list[dict] = []

    async def create(self, **kwargs):
        idx = min(self.calls, len(self._responses) - 1)
        self.calls += 1
        self.last_messages = kwargs.get("messages") or []
        content = self._responses[idx]
        return SimpleNamespace(
            choices=[SimpleNamespace(message=SimpleNamespace(content=content))]
        )


class _FakeAsyncOpenAI:
    def __init__(self, responses: list[str]) -> None:
        self.chat = SimpleNamespace(completions=_FakeCompletions(responses))

    async def close(self) -> None:
        pass


@pytest.mark.asyncio
async def test_analyze_lyrics_retries_and_deduplicates_vocab() -> None:
    drafts = [
        AlignedLineDraft(
            id="l_001",
            start_ms=1000,
            end_ms=4000,
            original="宇宙を見上げて",
            whisper_heard="そらをみあげて",
        ),
        AlignedLineDraft(
            id="l_002",
            start_ms=4500,
            end_ms=7000,
            original="また宇宙へ",
            whisper_heard="またそらへ",
        ),
    ]

    # 第一次故意返回非法 JSON，触发重试；随后两批都包含同一个词 (宇宙, そら) 验证全局去重
    chunk1_ok = json.dumps(
        {
            "lines": [
                {
                    "id": "l_001",
                    "translation_natural": "仰望天空",
                    "translation_literal": "抬头看宇宙（天空）",
                    "grammar_notes": ["宇宙在此唱作そら（当て字）"],
                    "tokens": [
                        {
                            "surface": "宇宙",
                            "reading": "そら",
                            "romaji": "sora",
                            "vocab_key": "k_1",
                            "is_ateji": True,
                            "rhythm_tags": [],
                        },
                        {
                            "surface": "を",
                            "reading": "を",
                            "romaji": "wo",
                            "vocab_key": None,
                            "is_ateji": False,
                            "rhythm_tags": [],
                        },
                    ],
                }
            ],
            "vocab": {
                "k_1": {
                    "lemma": "宇宙",
                    "reading": "そら",
                    "pos": "名词",
                    "meaning_in_context": "天空、苍穹（歌词特殊唱音）",
                }
            },
        },
        ensure_ascii=False,
    )
    chunk2_ok = json.dumps(
        {
            "lines": [
                {
                    "id": "l_002",
                    "translation_natural": "再次奔向天空",
                    "translation_literal": "再次向宇宙（天空）",
                    "grammar_notes": [],
                    "tokens": [
                        {
                            "surface": "宇宙",
                            "reading": "そら",
                            "romaji": "sora",
                            "vocab_key": "k_99",
                            "is_ateji": True,
                            "rhythm_tags": [],
                        }
                    ],
                }
            ],
            "vocab": {
                "k_99": {
                    "lemma": "宇宙",
                    "reading": "そら",
                    "pos": "名词",
                    "meaning_in_context": "天空、苍穹",
                }
            },
        },
        ensure_ascii=False,
    )

    fake_client = _FakeAsyncOpenAI(["{invalid json", chunk1_ok, chunk2_ok])
    cfg = DeepSeekConfig(api_key="sk-fake", lines_per_chunk=1, max_retries=3)

    lines, vocab = await analyze_lyrics_with_llm(
        drafts,
        song_title="Test",
        song_artist="Tester",
        config=cfg,
        client=fake_client,  # type: ignore[arg-type]
    )

    assert len(lines) == 2
    assert len(vocab) == 1  # 跨分片已全局去重
    assert "v_001" in vocab
    assert lines[0].tokens[0].is_ateji is True
    assert lines[0].tokens[0].vocab_id == "v_001"
    assert lines[1].tokens[0].vocab_id == "v_001"
    assert fake_client.chat.completions.calls == 3


@pytest.mark.asyncio
async def test_analyze_lyrics_passes_ruby_hints_to_llm_payload() -> None:
    drafts = [
        AlignedLineDraft(
            id="l_001",
            start_ms=1000,
            end_ms=4000,
            original="宇宙を見上げて",
            whisper_heard="そらをみあげて",
            ruby_hints=[("宇宙", "そら")],
        )
    ]
    ok_resp = json.dumps(
        {
            "lines": [
                {
                    "id": "l_001",
                    "translation_natural": "仰望天空",
                    "translation_literal": "抬头看宇宙",
                    "grammar_notes": [],
                    "tokens": [
                        {
                            "surface": "宇宙",
                            "reading": "そら",
                            "romaji": "sora",
                            "vocab_key": None,
                            "is_ateji": True,
                            "rhythm_tags": [],
                        }
                    ],
                }
            ],
            "vocab": {},
        },
        ensure_ascii=False,
    )
    fake_client = _FakeAsyncOpenAI([ok_resp])
    cfg = DeepSeekConfig(api_key="sk-fake", lines_per_chunk=10, max_retries=1)
    lines, _ = await analyze_lyrics_with_llm(
        drafts,
        song_title="Test",
        song_artist="Tester",
        config=cfg,
        client=fake_client,  # type: ignore[arg-type]
    )
    assert len(lines) == 1
    user_msg = fake_client.chat.completions.last_messages[1]["content"]
    sent = json.loads(user_msg)
    assert sent["lines"][0]["ruby_hints"] == [{"surface": "宇宙", "reading": "そら"}]
