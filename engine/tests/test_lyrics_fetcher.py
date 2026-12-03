"""测试 Step 3a 网易云歌词/YRC/翻译抓取与手动纯文本兜底解析。"""

from __future__ import annotations

import httpx
import pytest
import respx

from core.lyrics_fetcher import (
    RawLyricLine,
    _lyrics_look_japanese,
    clean_search_title,
    extract_lyrics_from_bilibili_description,
    extract_search_query,
    fetch_bilibili_meta_lyrics,
    fetch_lrclib_lyrics,
    fetch_netease_lyrics,
    fetch_utanet_lyrics,
    fetch_utaten_lyrics,
    parse_bilibili_subtitle_payload,
    parse_lrc,
    parse_plain_lyrics,
    parse_utanet_lyric_html,
    parse_utaten_lyric_html,
    parse_yrc,
    resolve_lyrics,
)


def test_clean_search_title_strips_bilibili_tags() -> None:
    raw = "【中文CC字幕】【Leo/need × 鏡音リン】天秤、指先で触れて（天秤，用指尖轻触）【2DMV／『世界计划 多彩舞台』主题原创曲】"
    assert clean_search_title(raw) == "天秤、指先で触れて"


def test_parse_lrc_filters_metadata_and_expands_multi_timestamps() -> None:
    raw = """
[00:00.00] 作词 : Ayase
[00:12.40]沈むように溶けてゆくように
[00:16.80][01:20.00]二人だけの空が広がる夜に
"""
    lines = parse_lrc(raw)
    assert len(lines) == 3
    assert lines[0].text == "沈むように溶けてゆくように"
    assert lines[0].start_ms == 12400
    assert lines[1].start_ms == 16800
    assert lines[2].start_ms == 80000


def test_parse_yrc_word_level_timestamps() -> None:
    raw = "[12400,4400](12400,800,0)沈む(13200,900,0)ように(14100,2700,0)溶けてゆくように"
    lines = parse_yrc(raw)
    assert len(lines) == 1
    assert lines[0].text == "沈むように溶けてゆくように"
    assert len(lines[0].yrc_words) == 3
    assert lines[0].yrc_words[0].text == "沈む"
    assert lines[0].yrc_words[0].start_ms == 12400
    assert lines[0].yrc_words[0].end_ms == 13200


def test_parse_plain_lyrics_fallback() -> None:
    plain = "沈むように溶けてゆくように\n\n二人だけの空が広がる夜に\n"
    lines = parse_plain_lyrics(plain)
    assert len(lines) == 2
    assert lines[0].start_ms is None
    assert lines[1].text == "二人だけの空が広がる夜に"


@pytest.mark.asyncio
async def test_fetch_netease_lyrics_mocked() -> None:
    with respx.mock:
        respx.get("https://music.163.com/api/song/lyric").mock(
            return_value=httpx.Response(
                200,
                json={
                    "yrc": {
                        "lyric": "[12400,4400](12400,800,0)沈む(13200,3600,0)ように"
                    },
                    "lrc": {"lyric": "[00:12.40]沈むように"},
                    "tlyric": {"lyric": "[00:12.40]如同沉沦一般"},
                },
            )
        )
        fetched = await fetch_netease_lyrics(1409311773)
        assert fetched.source == "netease_yrc"
        assert len(fetched.lines) == 1
        assert fetched.lines[0].translation == "如同沉沦一般"
        assert len(fetched.lines[0].yrc_words) == 2


@pytest.mark.asyncio
async def test_resolve_lyrics_prefers_manual_text() -> None:
    fetched = await resolve_lyrics(title="夜に駆ける", lyrics_text="沈むように\n溶けてゆくように")
    assert fetched.source == "manual_plain"
    assert fetched.lyrics_source == "manual"
    assert len(fetched.lines) == 2


def test_extract_search_query_handles_mixed_bilibili_titles() -> None:
    t1, a1 = extract_search_query("【中日字幕】YOASOBI「夜に駆ける」Official Music Video", "某搬运字幕组")
    assert t1 == "夜に駆ける"
    assert a1 == "YOASOBI"

    t2, a2 = extract_search_query("【高音质】ヨルシカ - ただ君に晴れ (MV)", "Unknown Artist")
    assert t2 == "ただ君に晴れ"
    assert a2 == "ヨルシカ"


def test_lyrics_look_japanese_rejects_chinese_and_accepts_japanese() -> None:
    chinese_lines = [
        RawLyricLine(text="窗外的麻雀在电线杆上多嘴"),
        RawLyricLine(text="你说这一句很有夏天的感觉"),
        RawLyricLine(text="手中的铅笔在纸上来来回回"),
        RawLyricLine(text="我用几行字形容你是我的谁"),
    ]
    assert _lyrics_look_japanese(chinese_lines) is False

    jp_lines = [
        RawLyricLine(text="沈むように溶けてゆくように"),
        RawLyricLine(text="二人だけの空が広がる夜に"),
        RawLyricLine(text="さよならだけだった"),
        RawLyricLine(text="その一言で全てが分かった"),
    ]
    assert _lyrics_look_japanese(jp_lines) is True


@pytest.mark.asyncio
async def test_fetch_lrclib_prefers_synced_and_skips_instrumental() -> None:
    with respx.mock:
        respx.get("https://lrclib.net/api/search").mock(
            return_value=httpx.Response(
                200,
                json=[
                    {
                        "trackName": "夜に駆ける",
                        "artistName": "YOASOBI",
                        "duration": 261,
                        "instrumental": True,
                        "syncedLyrics": "",
                        "plainLyrics": "",
                    },
                    {
                        "trackName": "夜に駆ける",
                        "artistName": "YOASOBI",
                        "duration": 261,
                        "instrumental": False,
                        "syncedLyrics": "[00:12.40]沈むように溶けてゆくように\n[00:16.80]二人だけの空が広がる夜に",
                        "plainLyrics": "沈むように溶けてゆくように",
                    },
                ],
            )
        )
        fetched = await fetch_lrclib_lyrics("夜に駆ける", "YOASOBI", duration_ms=261_000)
        assert fetched is not None
        assert fetched.lyrics_source == "lrclib"
        assert fetched.source == "lrclib_synced"
        assert len(fetched.lines) == 2
        assert fetched.lines[0].start_ms == 12400


@pytest.mark.asyncio
async def test_fetch_lrclib_falls_back_to_plain_lyrics() -> None:
    with respx.mock:
        respx.get("https://lrclib.net/api/search").mock(
            return_value=httpx.Response(
                200,
                json=[
                    {
                        "trackName": "ただ君に晴れ",
                        "artistName": "ヨルシカ",
                        "instrumental": False,
                        "syncedLyrics": "",
                        "plainLyrics": "夜に浮かんでいた\n海月のような月が爆ぜた",
                    }
                ],
            )
        )
        fetched = await fetch_lrclib_lyrics("ただ君に晴れ")
        assert fetched is not None
        assert fetched.lyrics_source == "lrclib"
        assert fetched.source == "lrclib_plain"
        assert fetched.lines[0].start_ms is None
        assert len(fetched.lines) == 2


def test_parse_utaten_lyric_html_extracts_ruby_hints() -> None:
    html_doc = """
    <html><body>
      <div class="hiragana">
        <span class="ruby"><span class="rb">宇宙</span><span class="rt">そら</span></span>を<span class="ruby"><span class="rb">見上</span><span class="rt">みあ</span></span>げて<br />
        <ruby>本気<rt>マジ</rt></ruby>で走った
      </div>
    </body></html>
    """
    lines = parse_utaten_lyric_html(html_doc)
    assert len(lines) == 2
    assert lines[0].text == "宇宙を見上げて"
    assert lines[0].ruby_hints == [("宇宙", "そら"), ("見上", "みあ")]
    assert lines[1].text == "本気で走った"
    assert lines[1].ruby_hints == [("本気", "マジ")]


def test_parse_utanet_lyric_html_extracts_plain_lines() -> None:
    html_doc = """
    <html><body>
      <div id="kashi_area" itemprop="text">
        沈むように溶けてゆくように<br>
        二人だけの空が広がる夜に
      </div>
    </body></html>
    """
    lines = parse_utanet_lyric_html(html_doc)
    assert len(lines) == 2
    assert lines[0].text == "沈むように溶けてゆくように"
    assert lines[1].text == "二人だけの空が広がる夜に"


def test_parse_bilibili_subtitle_json_and_srt_bilingual() -> None:
    bili_json = """
    {"body": [
      {"from": 1.2, "to": 3.5, "content": "沈むように溶けてゆくように\\n如同沉沦一般融化一般"},
      {"from": 4.0, "to": 6.8, "content": "二人だけの空が広がる夜に\\n在只有两人的夜空中"}
    ]}
    """
    lines = parse_bilibili_subtitle_payload(bili_json, ext="json")
    assert len(lines) == 2
    assert lines[0].text == "沈むように溶けてゆくように"
    assert lines[0].translation == "如同沉沦一般融化一般"
    assert lines[0].start_ms == 1200

    srt_text = """1
00:00:12,400 --> 00:00:16,800
沈むように溶けてゆくように
如同沉沦一般

2
00:00:17,000 --> 00:00:21,500
二人だけの空が広がる夜に
"""
    srt_lines = parse_bilibili_subtitle_payload(srt_text, ext="srt")
    assert len(srt_lines) == 2
    assert srt_lines[0].start_ms == 12400
    assert srt_lines[0].translation == "如同沉沦一般"


def test_extract_lyrics_from_bilibili_description_filters_ads_and_timestamps() -> None:
    desc = """
    原曲：https://www.youtube.com/watch?v=xxxx
    Vocal: 某歌手
    Music: 某P主
    求三连支持一下！

    00:12 沈むように溶けてゆくように
    00:16 二人だけの空が広がる夜に
    00:21 さよならだけだった
    00:25 その一言で全てが分かった

    粉丝群：123456
    """
    lines = extract_lyrics_from_bilibili_description(desc)
    assert len(lines) == 4
    assert lines[0].text == "沈むように溶けてゆくように"
    assert lines[3].text == "その一言で全てが分かった"


@pytest.mark.asyncio
async def test_waterfall_graceful_fallback_on_timeout_and_http_errors() -> None:
    """模拟 网易云超时 -> LRCLIB 403 -> UtaTen 404 -> Uta-Net 命中，验证无缝降级不阻塞。"""
    utanet_search_html = '<a href="/song/999999/">星屑のセレナーデ</a>'
    utanet_page_html = """
    <div id="kashi_area">
      星屑のセレナーデが響く夜<br>
      誰も知らない場所へ歩いていく<br>
      風の音だけがそっと背中を押す<br>
      明日になればきっと笑えるから
    </div>
    """
    with respx.mock:
        respx.get("https://music.163.com/api/search/get/web").mock(
            side_effect=httpx.ConnectTimeout("netease timeout")
        )
        respx.get("https://lrclib.net/api/search").mock(
            return_value=httpx.Response(403, text="Forbidden")
        )
        respx.get("https://utaten.com/search").mock(
            return_value=httpx.Response(404, text="Not Found")
        )
        respx.get("https://www.uta-net.com/search/").mock(
            return_value=httpx.Response(200, text=utanet_search_html)
        )
        respx.get("https://www.uta-net.com/song/999999/").mock(
            return_value=httpx.Response(200, text=utanet_page_html)
        )

        fetched = await resolve_lyrics(title="星屑のセレナーデ", artist="冷门歌手")
        assert fetched.lyrics_source == "utanet"
        assert fetched.source == "utanet"
        assert len(fetched.lines) == 4


@pytest.mark.asyncio
async def test_waterfall_falls_back_to_bilibili_description_and_then_missing() -> None:
    desc = """
    沈むように溶けてゆくように
    二人だけの空が広がる夜に
    さよならだけだった
    その一言で全てが分かった
    """
    with respx.mock:
        respx.get("https://music.163.com/api/search/get/web").mock(return_value=httpx.Response(200, json={"result": {"songs": []}}))
        respx.get("https://lrclib.net/api/search").mock(return_value=httpx.Response(200, json=[]))
        respx.get("https://utaten.com/search").mock(return_value=httpx.Response(200, text="<html></html>"))
        respx.get("https://www.uta-net.com/search/").mock(return_value=httpx.Response(200, text="<html></html>"))

        fetched_bili = await resolve_lyrics(title="完全冷门曲", bilibili_description=desc)
        assert fetched_bili.lyrics_source == "bilibili_meta"
        assert fetched_bili.source == "bilibili_desc"
        assert len(fetched_bili.lines) == 4

        fetched_empty = await resolve_lyrics(title="完全不存在的曲子")
        assert fetched_empty.lines == []
        assert fetched_empty.lyrics_source == "whisper_fallback"
