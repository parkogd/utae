"""M3.2 离线单测：--inspect-media 只读媒体元数据探测（mock yt-dlp 与 ffprobe）。"""

from __future__ import annotations

import json
import sys
import types
from pathlib import Path
from typing import Any

import pytest

import main as main_module


def test_inspect_media_url_readonly_no_download(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    """--inspect-media --url 仅调用 extract_info(download=False)，不写索引、不建 models/。"""
    captured_calls: list[dict[str, Any]] = []

    class _FakeYoutubeDL:
        def __init__(self, opts: dict[str, Any]) -> None:
            self.opts = opts

        def __enter__(self) -> "_FakeYoutubeDL":
            return self

        def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
            return None

        def extract_info(self, url: str, download: bool = True) -> dict[str, Any]:
            captured_calls.append({"url": url, "download": download, "opts": self.opts})
            return {
                "title": "YOASOBI「夜に駆ける」Official Music Video",
                "uploader": "Ayase / YOASOBI",
                "duration": 261.4,
                "thumbnail": "https://i0.hdslb.com/bfs/archive/sample.jpg",
            }

    fake_yt_dlp = types.ModuleType("yt_dlp")
    fake_yt_dlp.YoutubeDL = _FakeYoutubeDL  # type: ignore[attr-defined]
    monkeypatch.setitem(sys.modules, "yt_dlp", fake_yt_dlp)

    data_dir = tmp_path / "Utae_Data"
    code = main_module.main(
        [
            "--data-dir",
            str(data_dir),
            "--inspect-media",
            "--url",
            "https://www.bilibili.com/video/BV1test12345",
        ]
    )

    assert code == 0
    assert len(captured_calls) == 1
    assert captured_calls[0]["download"] is False
    assert captured_calls[0]["opts"].get("skip_download") is True

    stdout = capsys.readouterr().out
    payload = json.loads(stdout)
    assert payload == {
        "title": "YOASOBI「夜に駆ける」Official Music Video",
        "artist": "Ayase / YOASOBI",
        "duration_sec": 261.4,
        "source_type": "url",
        "thumbnail_url": "https://i0.hdslb.com/bfs/archive/sample.jpg",
    }

    # 严格只读：不创建 library_index.json 与 models/
    assert not (data_dir / "library_index.json").exists()
    assert not (data_dir / "models").exists()


def test_inspect_media_local_audio_uses_ffprobe(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    """--inspect-media --audio 复用 probe_audio_info 返回本地音频时长与元数据。"""
    audio_file = tmp_path / "夜に駆ける.mp3"
    audio_file.write_bytes(b"fake-mp3-data")

    def _fake_probe(path: str | Path, ffmpeg_path: str = "") -> dict[str, Any]:
        assert Path(path) == audio_file
        return {
            "duration_ms": 261250,
            "sample_rate": 48000,
            "channels": 2,
            "codec_name": "mp3",
        }

    monkeypatch.setattr("core.downloader.probe_audio_info", _fake_probe)

    data_dir = tmp_path / "Utae_Data"
    code = main_module.main(
        [
            "--data-dir",
            str(data_dir),
            "--inspect-media",
            "--audio",
            str(audio_file),
        ]
    )

    assert code == 0
    payload = json.loads(capsys.readouterr().out)
    assert payload == {
        "title": "夜に駆ける",
        "artist": "",
        "duration_sec": 261.25,
        "source_type": "local_audio",
        "thumbnail_url": "",
    }
    assert not (data_dir / "library_index.json").exists()
    assert not (data_dir / "models").exists()


def test_inspect_media_error_paths_emit_failed_event(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    """缺少 --url/--audio 或 yt-dlp 失败时，由 _run_tool 输出 failed 事件并返回 1。"""
    data_dir = tmp_path / "Utae_Data"

    # 1. 既未传 --url 也未传 --audio
    code_missing = main_module.main(["--data-dir", str(data_dir), "--inspect-media"])
    assert code_missing == 1
    evt_missing = json.loads(capsys.readouterr().out.strip().splitlines()[-1])
    assert evt_missing["job_id"] == "inspect_media"
    assert evt_missing["stage"] == "failed"

    # 2. 不支持的本地音频扩展名
    bad_file = tmp_path / "lyrics.txt"
    bad_file.write_text("not audio", encoding="utf-8")
    code_bad = main_module.main(
        ["--data-dir", str(data_dir), "--inspect-media", "--audio", str(bad_file)]
    )
    assert code_bad == 1
    evt_bad = json.loads(capsys.readouterr().out.strip().splitlines()[-1])
    assert evt_bad["stage"] == "failed"
    assert "不支持的音频格式" in evt_bad["error"]

    # 3. yt-dlp 抛出网络错误
    class _BrokenYoutubeDL:
        def __init__(self, opts: dict[str, Any]) -> None:
            pass

        def __enter__(self) -> "_BrokenYoutubeDL":
            return self

        def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
            return None

        def extract_info(self, url: str, download: bool = True) -> dict[str, Any]:
            raise RuntimeError("HTTP 412 Precondition Failed")

    fake_yt_dlp = types.ModuleType("yt_dlp")
    fake_yt_dlp.YoutubeDL = _BrokenYoutubeDL  # type: ignore[attr-defined]
    monkeypatch.setitem(sys.modules, "yt_dlp", fake_yt_dlp)

    code_net = main_module.main(
        [
            "--data-dir",
            str(data_dir),
            "--inspect-media",
            "--url",
            "https://www.bilibili.com/video/BV1broken",
        ]
    )
    assert code_net == 1
    evt_net = json.loads(capsys.readouterr().out.strip().splitlines()[-1])
    assert evt_net["stage"] == "failed"
    assert "412" in evt_net["error"]
