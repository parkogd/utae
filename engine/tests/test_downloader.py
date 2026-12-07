"""测试 Step 1 音源获取模块（本地导入与 yt-dlp 参数构造）。"""

from __future__ import annotations

import copy
from contextlib import contextmanager
from pathlib import Path
from types import SimpleNamespace
from typing import Any, Iterator

import pytest

import core.downloader as downloader_mod
from core.downloader import (
    _extract_info_with_proxy_fallback,
    _rewrite_bilibili_play_info_urls,
    acquire_from_local_file,
    build_yt_dlp_options,
    select_best_bilibili_url,
)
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


def test_select_best_bilibili_url_avoids_pcdn_and_non_standard_port() -> None:
    pcdn_url = "https://xy123.edge.mountaintoys.cn:4483/upgcxcode/audio.m4s"
    upos_url = "https://upos-sz-estgoss.bilivideo.com/upgcxcode/audio.m4s"
    mirror_url = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/audio.m4s"

    item = {
        "baseUrl": pcdn_url,
        "backupUrl": [upos_url, mirror_url],
    }

    best = select_best_bilibili_url(item)
    assert best == mirror_url

    fallback = select_best_bilibili_url(
        item,
        blocked_hosts={"upos-sz-mirrorcos.bilivideo.com"},
    )
    assert fallback == upos_url


def test_rewrite_bilibili_play_info_replaces_pcdn_without_mutating_input() -> None:
    pcdn_audio = "https://node1.edge.mountaintoys.cn:4483/upgcxcode/30280.m4s"
    mirror_audio = "https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/30280.m4s"
    pcdn_flac = "https://xy99.mcdn.bilivideo.cn:4480/upgcxcode/flac.m4s"
    upos_flac = "https://upos-sz-estgoss.bilivideo.com/upgcxcode/flac.m4s"
    pcdn_video = "https://v1.szbdyd.com:2480/upgcxcode/video.m4s"
    mirror_video = "https://upos-sz-mirrorali.bilivideo.com/upgcxcode/video.m4s"

    play_info = {
        "dash": {
            "audio": [
                {
                    "id": 30280,
                    "baseUrl": pcdn_audio,
                    "base_url": pcdn_audio,
                    "backupUrl": [mirror_audio],
                }
            ],
            "flac": {
                "display": True,
                "audio": {
                    "id": 30251,
                    "baseUrl": pcdn_flac,
                    "backup_url": [upos_flac],
                },
            },
            "video": [
                {
                    "id": 80,
                    "baseUrl": pcdn_video,
                    "backupUrl": [mirror_video],
                }
            ],
        }
    }
    snapshot = copy.deepcopy(play_info)

    rewritten = _rewrite_bilibili_play_info_urls(play_info)

    assert rewritten["dash"]["audio"][0]["baseUrl"] == mirror_audio
    assert rewritten["dash"]["audio"][0]["base_url"] == mirror_audio
    assert rewritten["dash"]["flac"]["audio"]["baseUrl"] == upos_flac
    assert rewritten["dash"]["flac"]["audio"]["base_url"] == upos_flac
    assert rewritten["dash"]["video"][0]["baseUrl"] == mirror_video
    assert rewritten["dash"]["video"][0]["base_url"] == mirror_video

    # 确保原始入参未被原地修改
    assert play_info == snapshot


def test_extract_info_retries_with_blocked_host_on_cdn_timeout(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    seen_blocked_snapshots: list[set[str]] = []
    attempts = 0

    @contextmanager
    def _fake_avoidance(blocked_hosts: set[str] | None = None) -> Iterator[None]:
        seen_blocked_snapshots.append(set(blocked_hosts or ()))
        yield

    monkeypatch.setattr(downloader_mod, "_bilibili_pcdn_avoidance", _fake_avoidance)

    class _FakeYoutubeDL:
        def __init__(self, opts: dict[str, Any]) -> None:
            self.opts = opts

        def __enter__(self) -> _FakeYoutubeDL:
            return self

        def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> bool:
            return False

        def extract_info(self, url: str, download: bool = True) -> dict[str, Any]:
            nonlocal attempts
            attempts += 1
            if attempts == 1:
                raise RuntimeError(
                    "HTTPSConnectionPool(host='xy123.edge.mountaintoys.cn', port=4483): "
                    "Connection to xy123.edge.mountaintoys.cn timed out. (connect timeout=20)"
                )
            return {"title": "retry-ok", "url": url, "download": download}

    fake_yt_dlp = SimpleNamespace(YoutubeDL=_FakeYoutubeDL)

    result = _extract_info_with_proxy_fallback(
        fake_yt_dlp,
        "https://www.bilibili.com/video/BV1test",
        {},
        download=True,
    )

    assert attempts == 2
    assert result == {
        "title": "retry-ok",
        "url": "https://www.bilibili.com/video/BV1test",
        "download": True,
    }
    assert seen_blocked_snapshots == [set(), {"xy123.edge.mountaintoys.cn"}]
