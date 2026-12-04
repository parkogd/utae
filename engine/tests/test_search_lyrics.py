"""M3.1 离线单测：--search-lyrics 多源候选歌词并发聚合、错版预警、容错与 CLI 协议校验。"""

from __future__ import annotations

import asyncio
import json
from pathlib import Path

import httpx
import pytest

import main as main_module
from core.lyrics_fetcher import search_lyrics_candidates

_NETEASE_LRC_FULL = """[00:12.40]沈むように溶けてゆくように
[00:16.80]二人だけの空が広がる夜に
[00:21.00]さよならだけだった
[00:25.00]その一言で全てが分かった
[00:29.50]日が沈み出した空と君の姿
[03:45.00]騒がしい日々に笑えない君に
"""

_LRCLIB_LRC_SHORT = """[00:05.00]沈むように溶けてゆくように
[00:10.00]二人だけの空が広がる夜に
[00:15.00]さよならだけだった
[01:25.00]短いゲームサイズ歌詞
"""

_UTATEN_SEARCH_HTML = """
<html><body>
  <a href="/lyric/jb20051101/">夜に駆ける</a>
  <a href="/lyric/jb20051102/">夜に駆ける (Short)</a>
  <a href="/lyric/jb20051103/">夜に駆ける (Acoustic)</a>
  <a href="/lyric/jb20051104/">夜に駆ける (Live)</a>
  <a href="/lyric/jb20051105/">夜に駆ける (Fifth Should Be Capped)</a>
</body></html>
"""

_UTATEN_LYRIC_HTML = """
<html><body>
<div class="hiragana">
  <span class="ruby"><span class="rb">沈</span><span class="rt">しず</span></span>むように溶けてゆくように<br/>
  二人だけの空が広がる夜に<br/>
  さよならだけだった<br/>
  その一言で全てが分かった<br/>
  日が沈み出した空と君の姿<br/>
  フェンス越しに重なっていた<br/>
</div>
</body></html>
"""

_UTANET_SEARCH_HTML = """
<html><body>
  <a href="/song/281234/">夜に駆ける</a>
</body></html>
"""

_UTANET_LYRIC_HTML = """
<html><body>
<div id="kashi_area">
沈むように溶けてゆくように<br/>
二人だけの空が広がる夜に<br/>
さよならだけだった<br/>
その一言で全てが分かった
</div>
</body></html>
"""


def _build_multi_source_transport(
    *,
    fail_netease: bool = False,
    fail_utaten: bool = False,
    detail_counter: dict[str, int] | None = None,
) -> httpx.MockTransport:
    def _handler(request: httpx.Request) -> httpx.Response:
        url = str(request.url)
        host = request.url.host

        if host == "music.163.com":
            if fail_netease:
                raise httpx.ConnectTimeout("simulated netease timeout")
            if "/api/search/get/web" in url:
                return httpx.Response(
                    200,
                    json={
                        "result": {
                            "songs": [
                                {
                                    "id": 1409311773,
                                    "name": "夜に駆ける",
                                    "artists": [{"name": "YOASOBI"}],
                                    "album": {"name": "THE BOOK"},
                                    "duration": 261000,
                                }
                            ]
                        }
                    },
                )
            if "/api/song/lyric" in url:
                if detail_counter is not None:
                    detail_counter["netease"] = detail_counter.get("netease", 0) + 1
                return httpx.Response(
                    200,
                    json={
                        "lrc": {"lyric": _NETEASE_LRC_FULL},
                        "tlyric": {"lyric": ""},
                    },
                )

        if host == "lrclib.net":
            return httpx.Response(
                200,
                json=[
                    {
                        "id": 67890,
                        "trackName": "夜に駆ける (Game size)",
                        "artistName": "YOASOBI",
                        "albumName": "Single",
                        "duration": 90.0,
                        "instrumental": False,
                        "syncedLyrics": _LRCLIB_LRC_SHORT,
                        "plainLyrics": "",
                    }
                ],
            )

        if host == "utaten.com":
            if fail_utaten:
                return httpx.Response(403, text="Forbidden")
            if "/search" in url:
                return httpx.Response(200, text=_UTATEN_SEARCH_HTML)
            if "/lyric/" in url:
                if detail_counter is not None:
                    detail_counter["utaten"] = detail_counter.get("utaten", 0) + 1
                return httpx.Response(200, text=_UTATEN_LYRIC_HTML)

        if host == "www.uta-net.com":
            if "/search/" in url:
                return httpx.Response(200, text=_UTANET_SEARCH_HTML)
            if "/song/" in url:
                if detail_counter is not None:
                    detail_counter["utanet"] = detail_counter.get("utanet", 0) + 1
                return httpx.Response(200, text=_UTANET_LYRIC_HTML)

        return httpx.Response(404, text="not found")

    return httpx.MockTransport(_handler)


def test_search_lyrics_aggregates_all_sources_and_checks_duration_mismatch() -> None:
    """验证 4 源并发聚合、完整字段、Game size 错版预警、纯文本不误报以及单源详情上限（最多 4 条）。"""
    detail_counter: dict[str, int] = {}
    transport = _build_multi_source_transport(detail_counter=detail_counter)

    async def _run():
        async with httpx.AsyncClient(transport=transport) as client:
            return await search_lyrics_candidates(
                query="夜に駆ける",
                artist="YOASOBI",
                duration_sec=260.0,
                limit=10,
                client=client,
            )

    candidates, source_errors = asyncio.run(_run())
    assert source_errors == {}
    # UtaTen 搜索页返回 5 条，二次拉取详情必须截断至最多 4 条防限流
    assert detail_counter.get("utaten") == 4

    by_source = {c.source: c for c in candidates}
    assert {"netease", "lrclib", "utaten", "utanet"}.issubset(by_source.keys())

    # 1. 网易云完整版：带时间轴、有 netease_id、有 album、时长匹配不预警
    ne = next(c for c in candidates if c.source == "netease")
    assert ne.id == "netease:1409311773"
    assert ne.netease_id == 1409311773
    assert ne.album == "THE BOOK"
    assert ne.duration_ms == 261000
    assert ne.has_timestamps is True
    assert ne.line_count == 6
    assert len(ne.preview_lines) == 5
    assert "[00:12.40]" in ne.lrc_text
    assert ne.duration_delta_sec == 1.0
    assert ne.duration_mismatch_warning is False

    # 2. LRCLIB 90s Game size 配 260s 全曲：必须触发 duration_mismatch_warning=True
    lrc = next(c for c in candidates if c.source == "lrclib")
    assert lrc.id == "lrclib:67890"
    assert lrc.duration_ms == 90000
    assert lrc.has_timestamps is True
    assert lrc.duration_delta_sec == -170.0
    assert lrc.duration_mismatch_warning is True

    # 3. UtaTen / Uta-Net 纯文本无 duration_ms：绝不误报，保持 None
    ut = next(c for c in candidates if c.source == "utaten")
    assert ut.duration_ms is None
    assert ut.has_timestamps is False
    assert ut.duration_delta_sec is None
    assert ut.duration_mismatch_warning is None
    assert ut.line_count == 6
    assert len(ut.preview_lines) == 5
    assert "沈むように溶けてゆくように" in ut.lrc_text

    un = next(c for c in candidates if c.source == "utanet")
    assert un.id == "utanet:281234"
    assert un.duration_ms is None
    assert un.duration_delta_sec is None
    assert un.duration_mismatch_warning is None


def test_search_lyrics_tolerates_single_source_failures() -> None:
    """网易云超时 + UtaTen 403 时，其余词源仍正常返回且记录 source_errors。"""
    transport = _build_multi_source_transport(fail_netease=True, fail_utaten=True)

    async def _run():
        async with httpx.AsyncClient(transport=transport) as client:
            return await search_lyrics_candidates(
                title="夜に駆ける",
                artist="YOASOBI",
                limit=10,
                client=client,
            )

    candidates, source_errors = asyncio.run(_run())
    assert "netease" in source_errors
    assert "utaten" in source_errors
    sources = {c.source for c in candidates}
    assert "lrclib" in sources
    assert "utanet" in sources


def test_cli_search_lyrics_stdout_json_and_read_only(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    """CLI 端到端 --search-lyrics：stdout 输出干净可解析 JSON 事件、不写 library_index.json、不建 models 目录。"""
    data_dir = tmp_path / "Utae_Data"
    transport = _build_multi_source_transport()

    orig_search = search_lyrics_candidates

    async def _patched_search(**kwargs):
        async with httpx.AsyncClient(transport=transport) as client:
            kwargs["client"] = client
            return await orig_search(**kwargs)

    monkeypatch.setattr(main_module, "search_lyrics_candidates", _patched_search)

    rc = main_module.main(
        [
            "--search-lyrics",
            "--query",
            "夜に駆ける",
            "--duration-sec",
            "260",
            "--limit",
            "5",
            "--data-dir",
            str(data_dir),
        ]
    )
    captured = capsys.readouterr()
    assert rc == 0
    payload = json.loads(captured.out.strip())
    assert payload["job_id"] == "search_lyrics"
    assert payload["stage"] == "completed"
    assert payload["query"] == "夜に駆ける"
    assert isinstance(payload["candidates"], list)
    assert len(payload["candidates"]) == 5
    # 只读模式不写入曲库索引与模型目录
    assert not (data_dir / "library_index.json").exists()
    assert not (data_dir / "models").exists()


def test_cli_probe_unexpected_exception_emits_failed_json(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    """--probe / --check-config 遇未捕获异常时输出统一 failed JSON 事件并返回退出码 1。"""
    monkeypatch.setattr(
        main_module,
        "probe_hardware_and_presets",
        lambda *a, **k: (_ for _ in ()).throw(RuntimeError("probe boom")),
    )
    rc = main_module.main(["--probe", "--data-dir", str(tmp_path / "d")])
    captured = capsys.readouterr()
    assert rc == 1
    evt = json.loads(captured.out.strip())
    assert evt["job_id"] == "probe"
    assert evt["stage"] == "failed"
    assert "probe boom" in evt["error"]
