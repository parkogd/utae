"""测试 Step 1 音源获取模块（本地导入与 yt-dlp 参数构造）。"""

from __future__ import annotations

from pathlib import Path

import pytest

from core.downloader import acquire_from_local_file, build_yt_dlp_options
from core.models import BilibiliConfig


def test_acquire_from_local_file(sample_wav: Path, tmp_path: Path) -> None:
    work_dir = tmp_path / "work"
    media = acquire_from_local_file(
        sample_wav,
        work_dir,
        title_override="夜に駆ける",
        artist_override="YOASOBI",
    )
    assert media.audio_path.is_file()
    assert media.cover_path is not None and media.cover_path.is_file()
    assert media.title == "夜に駆ける"
    assert media.artist == "YOASOBI"
    assert 1800 <= media.duration_ms <= 2200
    assert media.source_url == ""


def test_acquire_from_local_file_rejects_bad_ext(tmp_path: Path) -> None:
    bad = tmp_path / "note.txt"
    bad.write_text("not audio", encoding="utf-8")
    with pytest.raises(ValueError, match="不支持的音频格式"):
        acquire_from_local_file(bad, tmp_path / "work")


def test_build_yt_dlp_options_with_cookies(tmp_path: Path) -> None:
    cookies = tmp_path / "cookies.txt"
    cookies.write_text("# Netscape HTTP Cookie File\n", encoding="utf-8")
    opts = build_yt_dlp_options(
        tmp_path / "dl",
        BilibiliConfig(cookies_file=str(cookies)),
    )
    assert opts["cookiefile"] == str(cookies)
    assert opts["format"] == "bestaudio/best"
    assert opts["writethumbnail"] is True
    assert "Referer" in opts["http_headers"]


def test_build_yt_dlp_options_redirects_cachedir_to_external_cache(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    external_cache = tmp_path / "models" / "cache"
    monkeypatch.setenv("XDG_CACHE_HOME", str(external_cache))
    opts_with_env = build_yt_dlp_options(tmp_path / "dl", BilibiliConfig())
    assert opts_with_env["cachedir"] == str(external_cache / "yt-dlp")

    monkeypatch.delenv("XDG_CACHE_HOME", raising=False)
    opts_without_env = build_yt_dlp_options(tmp_path / "dl", BilibiliConfig())
    assert opts_without_env["cachedir"] is False
