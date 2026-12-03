"""测试数据模型 Schema 校验、配置加载优先级及 .gitignore 安全规则。"""

from __future__ import annotations

import json
from pathlib import Path

from core.config import load_engine_config
from core.models import LineItem, SongData, SongMeta, TokenItem, VocabItem


def test_song_data_schema_matches_spec() -> None:
    """验证 SongData 严格符合 SPEC.md 3.2 的 JSON 结构。"""
    song = SongData(
        schema_version=1,
        song_id="song_20261202_001",
        meta=SongMeta(
            title="夜に駆ける",
            artist="YOASOBI",
            duration_ms=261000,
            source_url="https://www.bilibili.com/video/BV1xx411c7mD",
            created_at="2026-12-02T22:00:00Z",
        ),
        lines=[
            LineItem(
                id="l_001",
                start_ms=12400,
                end_ms=16800,
                original="沈むように溶けてゆくように",
                translation_natural="如同沉沦一般 如同融化一般",
                translation_literal="像沉下去一样 像逐渐融化一样",
                grammar_notes=["〜ように：表示比喻，意为“如同……一般”"],
                tts_file="tts/l_001.opus",
                tokens=[
                    TokenItem(
                        surface="沈む",
                        reading="しずむ",
                        romaji="shizumu",
                        start_ms=12400,
                        end_ms=13200,
                        vocab_id="v_001",
                        is_ateji=False,
                        rhythm_tags=[],
                    )
                ],
            )
        ],
        vocab={
            "v_001": VocabItem(
                lemma="沈む",
                reading="しずむ",
                pos="动词（五段）",
                meaning_in_context="沉没、沉沦（此处形容情绪或夕阳下沉）",
                tts_file="tts/v_001.opus",
            )
        },
    )

    dumped = json.loads(song.model_dump_json())
    assert dumped["schema_version"] == 1
    assert dumped["song_id"] == "song_20261202_001"
    assert dumped["meta"]["lyrics_source"] == "manual"
    assert dumped["lines"][0]["tokens"][0]["vocab_id"] == "v_001"
    assert dumped["vocab"]["v_001"]["tts_file"] == "tts/v_001.opus"

    restored = SongData.model_validate(dumped)
    assert restored == song


def test_lyrics_config_defaults_and_override(tmp_path: Path) -> None:
    """验证 lyrics.allow_whisper_fallback 默认为 False，且可通过 config.json 覆盖。"""
    data_dir = tmp_path / "Utae_Data"
    data_dir.mkdir()
    cfg_default = load_engine_config(data_dir=data_dir, env_file=tmp_path / "nonexistent.env")
    assert cfg_default.lyrics.allow_whisper_fallback is False

    (data_dir / "config.json").write_text(
        json.dumps({"lyrics": {"allow_whisper_fallback": True, "source_timeout_seconds": 6.0}}),
        encoding="utf-8",
    )
    cfg_override = load_engine_config(data_dir=data_dir, env_file=tmp_path / "nonexistent.env")
    assert cfg_override.lyrics.allow_whisper_fallback is True
    assert cfg_override.lyrics.source_timeout_seconds == 6.0


def test_load_config_from_json_and_env_override(tmp_path: Path, monkeypatch) -> None:
    """验证 config.json 读取以及 .env / 环境变量覆盖优先级，且不泄漏占位符。"""
    data_dir = tmp_path / "Utae_Data"
    data_dir.mkdir()
    (data_dir / "config.json").write_text(
        json.dumps(
            {
                "deepseek": {
                    "api_key": "YOUR_DEEPSEEK_API_KEY_HERE",
                    "base_url": "https://api.deepseek.com",
                    "model": "deepseek-chat",
                },
                "tts": {"voice": "ja-JP-KeitaNeural"},
            }
        ),
        encoding="utf-8",
    )

    monkeypatch.delenv("DEEPSEEK_API_KEY", raising=False)
    monkeypatch.delenv("DEEPSEEK_MODEL", raising=False)

    cfg_placeholder = load_engine_config(data_dir=data_dir, env_file=tmp_path / "nonexistent.env")
    assert cfg_placeholder.deepseek.api_key == ""
    assert cfg_placeholder.tts.voice == "ja-JP-KeitaNeural"

    monkeypatch.setenv("DEEPSEEK_API_KEY", "sk-test-secret-123")
    monkeypatch.setenv("DEEPSEEK_MODEL", "deepseek-reasoner")
    cfg_env = load_engine_config(data_dir=data_dir, env_file=tmp_path / "nonexistent.env")
    assert cfg_env.deepseek.api_key == "sk-test-secret-123"
    assert cfg_env.deepseek.model == "deepseek-reasoner"


def test_gitignore_protects_sensitive_files() -> None:
    """安全防线：确保仓库根目录 .gitignore 包含 config.json、.env、cookies.txt、Utae_Data/。"""
    gitignore = Path(__file__).resolve().parents[2] / ".gitignore"
    assert gitignore.is_file()
    content = gitignore.read_text(encoding="utf-8")
    for pattern in ("config.json", ".env", "cookies.txt", "Utae_Data/"):
        assert pattern in content, f".gitignore 缺少必需的忽略项: {pattern}"
