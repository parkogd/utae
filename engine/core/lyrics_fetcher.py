"""Step 3a: 多源歌词瀑布流检索（手动/网易云/LRCLIB/UtaTen/Uta-Net/B站自带信息）与振假名提示提取。"""

from __future__ import annotations

import asyncio
import hashlib
import html
import json
import logging
import re
from dataclasses import dataclass, field
from html.parser import HTMLParser
from pathlib import Path
from typing import Any, Literal
from urllib.parse import urljoin

import httpx
from rapidfuzz import fuzz

from core.models import LyricsCandidate, LyricsSource

logger = logging.getLogger(__name__)

# 清洗 B 站视频标题中的方括号/圆括号/宣传标签，提取核心歌名
_BRACKET_TAG_RE = re.compile(r"【[^】]*】|\[[^\]]*\]|（[^）]*）|\([^)]*\)|『[^』]*』|《[^》]*》")
_NOISE_WORDS_RE = re.compile(
    r"(?:"
    r"\b(?:official|music\s*video|lyric\s*video|mv|pv|2dmv|3dmv|ver\.?|full(?:\s*ver\.?)?|tv\s*size|4k|60fps|hi-?res|cover)\b"
    r"|中文字幕|双语字幕|中日双语|中日字幕|中字|熟肉|官方|高音质|无损|完整版|翻唱|歌ってみた"
    r")",
    re.IGNORECASE,
)
_QUOTED_TITLE_RE = re.compile(r"[「『]([^」』]{1,80})[」』]")
_UPLOADER_NOISE_RE = re.compile(
    r"(字幕|搬运|转载|官方|official|unknown\s*artist|channel|tv|music\s*channel|歌い手|翻唱)",
    re.IGNORECASE,
)

_JP_KANA_RE = re.compile(r"[\u3040-\u309f\u30a0-\u30ff]")
_CJK_RE = re.compile(r"[\u4e00-\u9fff]")

_DEFAULT_UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/131.0.0.0 Safari/537.36"
)

_NETEASE_HEADERS = {
    "User-Agent": _DEFAULT_UA,
    "Referer": "https://music.163.com/",
}
_LRCLIB_HEADERS = {
    "User-Agent": "Utae/0.1.0 (https://github.com/utae-app)",
}
_JP_WEB_HEADERS = {
    "User-Agent": _DEFAULT_UA,
    "Accept-Language": "ja,en-US;q=0.9,en;q=0.8",
}
_BILI_HEADERS = {
    "User-Agent": _DEFAULT_UA,
    "Referer": "https://www.bilibili.com/",
}

# LRC 行级时间戳：[01:23.45] 或 [01:23.456]
_LRC_TIME_RE = re.compile(r"\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]")
# YRC 行级前缀：[start_ms,duration_ms]
_YRC_LINE_RE = re.compile(r"^\[(\d+),(\d+)\](.*)$")
# YRC 词级片段：(start_ms,duration_ms,0)文本
_YRC_WORD_RE = re.compile(r"\((\d+),(\d+),\d+\)([^(]*)")
# 元数据行（作词/作曲/编曲等）过滤
_META_LINE_RE = re.compile(
    r"^(作词|作曲|编曲|制作人|演唱|歌手|混音|母带|词|曲|作詞|作曲|編曲|歌|Lyrics|Music|Composed|Arranged)\s*[:：]",
    re.IGNORECASE,
)
# SRT / VTT 时间行
_SRT_VTT_TIME_RE = re.compile(
    r"(?:(\d{1,2}):)?(\d{2}):(\d{2})[.,](\d{1,3})\s*-->\s*(?:(\d{1,2}):)?(\d{2}):(\d{2})[.,](\d{1,3})"
)
# B 站简介行首时间戳（如 00:12、01:23.45、[01:23]、00:01:23）
_DESC_LEADING_TS_RE = re.compile(r"^[\[\(（]?\d{1,2}:\d{2}(?::\d{2})?(?:[.,]\d{1,3})?[\]\)）]?\s*[-–—|]?\s*")
# B 站简介广告/Staff/链接噪声行过滤
_BILI_NOISE_LINE_RE = re.compile(
    r"(?:"
    r"https?://|www\.|BV1[0-9A-Za-z]{9,}|av\d+|sm\d+|youtu\.be|youtube\.com|twitter\.com|x\.com/|nicovideo\.jp"
    r"|^(?:vocal|vo|music|lyrics?|word|compose|arrange|mix|mastering|illust|illustration|movie|video|encode|sub|subtitle|tuning|guitar|bass|drums|piano|chorus|credit|staff|link|sns|x|twitter|instagram|tiktok)\s*[:：/]"
    r"|^(?:本家|原曲|转载|搬运|投稿|作曲|作词|作詞|编曲|編曲|混音|母带|调教|曲绘|画师|视频|压制|字幕|翻译|校对|时间轴|简介|声明|合作|商务|联系方式|群号|粉丝群)\s*[:：]"
    r"|求三连|一键三连|投币|收藏|点赞|关注UP|感谢观看|版权归|侵删|禁止二传|未经授权"
    r")",
    re.IGNORECASE,
)


class LyricsMissingError(RuntimeError):
    """全部词源均未检索到有效日语歌词且未允许纯听写兜底时抛出的拦截异常。"""


@dataclass
class TimedWord:
    """歌词中的单个带时间轴词片（如网易云 YRC 逐字轴）。"""

    text: str
    start_ms: int
    end_ms: int


@dataclass
class RawLyricLine:
    """抓取或解析出的原始单句歌词。"""

    text: str
    start_ms: int | None = None
    end_ms: int | None = None
    translation: str = ""
    yrc_words: list[TimedWord] = field(default_factory=list)
    ruby_hints: list[tuple[str, str]] = field(default_factory=list)


@dataclass
class FetchedLyrics:
    """Step 3a 产出。"""

    lines: list[RawLyricLine]
    source: str  # 细分标识: "netease_yrc" | "netease_lrc" | "manual_lrc" | "manual_plain" | "lrclib_synced" | "lrclib_plain" | "utaten" | "utanet" | "bilibili_cc" | "bilibili_desc" | "whisper_only"
    lyrics_source: LyricsSource = "whisper_fallback"  # SPEC 3.2 标准 7 枚举值
    netease_id: int | None = None
    title: str = ""
    artist: str = ""


# ---------------------------------------------------------------------------
# 搜索词清洗与日语校验
# ---------------------------------------------------------------------------


def clean_search_title(raw_title: str) -> str:
    """从 B 站复杂标题中提取干净的歌名用于搜索。"""
    cleaned = _BRACKET_TAG_RE.sub(" ", raw_title)
    cleaned = _NOISE_WORDS_RE.sub(" ", cleaned)
    cleaned = re.sub(r"[/|｜／\\]+", " ", cleaned)
    cleaned = re.sub(r"\s+", " ", cleaned).strip(" -_—·「」『』")
    return cleaned or raw_title.strip()


def _is_usable_artist(artist: str) -> bool:
    s = artist.strip()
    if not s or len(s) > 24:
        return False
    return not bool(_UPLOADER_NOISE_RE.search(s))


def extract_search_query(raw_title: str, raw_artist: str = "") -> tuple[str, str]:
    """从 B 站混杂标题与 UP 主名中提取 (日文主标题, 歌手名)。"""
    # 先剥离 【...】 / [...] / （...） / (...) / 《...》，但保留「...」以便提取 歌手「歌名」 结构
    stripped_outer = re.sub(r"【[^】]*】|\[[^\]]*\]|（[^）]*）|\([^)]*\)|《[^》]*》", " ", raw_title)
    stripped_outer = _NOISE_WORDS_RE.sub(" ", stripped_outer)
    stripped_outer = re.sub(r"\s+", " ", stripped_outer).strip(" -_—·")

    extracted_title = ""
    extracted_artist = ""

    # 模式 1：歌手「歌名」 或 歌手『歌名』
    m_quote = _QUOTED_TITLE_RE.search(stripped_outer)
    if m_quote:
        cand_title = m_quote.group(1).strip()
        before = stripped_outer[: m_quote.start()].strip(" -_—·/|｜／")
        if cand_title:
            extracted_title = cand_title
            if before and _is_usable_artist(before):
                extracted_artist = before

    # 模式 2：歌手 - 歌名 或 歌手 / 歌名
    if not extracted_title:
        m_sep = re.split(r"\s+[-–—/／|｜]\s+", stripped_outer, maxsplit=1)
        if len(m_sep) == 2:
            left = m_sep[0].strip(" -_—·")
            right = m_sep[1].strip(" -_—·")
            if left and right:
                # 若左侧像歌手名（短且可用）则按 Artist - Title 解析，否则回退 clean_search_title
                if _is_usable_artist(left) and len(left) <= 20:
                    extracted_artist = left
                    extracted_title = clean_search_title(right)
                else:
                    extracted_title = clean_search_title(raw_title)

    if not extracted_title:
        extracted_title = clean_search_title(raw_title)

    final_artist = extracted_artist or (raw_artist.strip() if _is_usable_artist(raw_artist) else "")
    return extracted_title, final_artist


def _lyrics_look_japanese(lines: list[RawLyricLine]) -> bool:
    """校验歌词是否包含足够数量及比例的日语假名，防止误匹配中文歌或纯英文歌。"""
    non_empty = [ln.text.strip() for ln in lines if ln.text.strip()]
    if not non_empty:
        return False

    sample = "".join(non_empty[:30])
    kana_count = len(_JP_KANA_RE.findall(sample))
    cjk_count = len(_CJK_RE.findall(sample))
    cjk_plus_kana = kana_count + cjk_count

    if cjk_plus_kana == 0:
        return False

    kana_ratio = kana_count / cjk_plus_kana
    min_kana = 4 if len(non_empty) <= 2 else 10
    return kana_count >= min_kana and kana_ratio >= 0.15


def _title_similarity(query_title: str, candidate_title: str) -> float:
    q = clean_search_title(query_title).lower()
    c = clean_search_title(candidate_title).lower()
    if not q or not c:
        return 0.0
    ratio = float(fuzz.ratio(q, c))
    # 仅在长度差距不过于悬殊时采纳 partial_ratio，避免短词误匹配无关长标题
    len_ratio = min(len(q), len(c)) / max(len(q), len(c))
    if len_ratio >= 0.45:
        return max(ratio, float(fuzz.partial_ratio(q, c)))
    return ratio


# ---------------------------------------------------------------------------
# LRC / YRC / 纯文本解析（保留既有逻辑）
# ---------------------------------------------------------------------------


def _parse_lrc_timestamp_ms(minute: str, second: str, frac: str | None) -> int:
    ms = 0
    if frac:
        if len(frac) == 1:
            ms = int(frac) * 100
        elif len(frac) == 2:
            ms = int(frac) * 10
        else:
            ms = int(frac[:3])
    return int(minute) * 60_000 + int(second) * 1000 + ms


def parse_lrc(lrc_text: str) -> list[RawLyricLine]:
    """解析标准 LRC 歌词，展开多时间戳行并按时间排序，自动补齐每行 end_ms。"""
    entries: list[tuple[int, str]] = []
    for raw_line in lrc_text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        matches = list(_LRC_TIME_RE.finditer(line))
        if not matches:
            continue
        text = _LRC_TIME_RE.sub("", line).strip()
        if not text or _META_LINE_RE.match(text):
            continue
        for m in matches:
            ts = _parse_lrc_timestamp_ms(m.group(1), m.group(2), m.group(3))
            entries.append((ts, text))

    entries.sort(key=lambda item: item[0])
    result: list[RawLyricLine] = []
    for idx, (start_ms, text) in enumerate(entries):
        next_start = entries[idx + 1][0] if idx + 1 < len(entries) else start_ms + 4000
        end_ms = max(start_ms + 500, min(next_start, start_ms + 12_000))
        result.append(RawLyricLine(text=text, start_ms=start_ms, end_ms=end_ms))
    return result


def parse_yrc(yrc_text: str) -> list[RawLyricLine]:
    """解析网易云 YRC 逐字时间轴歌词。"""
    result: list[RawLyricLine] = []
    for raw_line in yrc_text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("{"):
            continue
        m = _YRC_LINE_RE.match(line)
        if not m:
            continue
        start_ms = int(m.group(1))
        dur_ms = int(m.group(2))
        body = m.group(3)
        words: list[TimedWord] = []
        for wm in _YRC_WORD_RE.finditer(body):
            w_start = int(wm.group(1))
            w_dur = int(wm.group(2))
            w_text = wm.group(3)
            if w_text:
                words.append(TimedWord(text=w_text, start_ms=w_start, end_ms=w_start + max(w_dur, 1)))
        full_text = "".join(w.text for w in words).strip()
        if not full_text or _META_LINE_RE.match(full_text):
            continue
        result.append(
            RawLyricLine(
                text=full_text,
                start_ms=start_ms,
                end_ms=start_ms + max(dur_ms, 500),
                yrc_words=words,
            )
        )
    result.sort(key=lambda item: item.start_ms or 0)
    return result


def parse_plain_lyrics(text: str) -> list[RawLyricLine]:
    """解析纯文本歌词（若自带 LRC 时间轴则自动按 LRC 解析）。"""
    if _LRC_TIME_RE.search(text):
        parsed = parse_lrc(text)
        if parsed:
            return parsed

    lines: list[RawLyricLine] = []
    for raw_line in text.splitlines():
        cleaned = raw_line.strip()
        if not cleaned or _META_LINE_RE.match(cleaned):
            continue
        lines.append(RawLyricLine(text=cleaned))
    return lines


def _attach_translations(lines: list[RawLyricLine], tlyric_text: str) -> None:
    """按最接近时间戳将网易云中文翻译挂载到原文行。"""
    if not tlyric_text or not lines:
        return
    trans_lines = parse_lrc(tlyric_text)
    if not trans_lines:
        return

    for line in lines:
        if line.start_ms is None:
            continue
        best: RawLyricLine | None = None
        best_diff = 1500  # 允许 1.5s 内误差
        for tl in trans_lines:
            if tl.start_ms is None:
                continue
            diff = abs(tl.start_ms - line.start_ms)
            if diff <= best_diff:
                best_diff = diff
                best = tl
        if best is not None:
            line.translation = best.text


# ---------------------------------------------------------------------------
# 优先级 1：网易云音乐
# ---------------------------------------------------------------------------


async def search_netease_song(
    query: str,
    *,
    limit: int = 5,
    timeout: float = 10.0,
    client: httpx.AsyncClient | None = None,
) -> list[dict]:
    """按歌名/歌手搜索网易云音乐歌曲列表。"""
    owns_client = client is None
    if client is None:
        client = httpx.AsyncClient(headers=_NETEASE_HEADERS, timeout=timeout)
    try:
        resp = await client.get(
            "https://music.163.com/api/search/get/web",
            params={"s": query, "type": 1, "limit": limit, "offset": 0},
            headers=_NETEASE_HEADERS,
            timeout=timeout,
        )
        resp.raise_for_status()
        payload = resp.json()
        songs = payload.get("result", {}).get("songs") or []
        results: list[dict] = []
        for s in songs:
            artists = ", ".join(a.get("name", "") for a in (s.get("artists") or []) if a.get("name"))
            album_obj = s.get("album") or {}
            album_name = str(album_obj.get("name") or "") if isinstance(album_obj, dict) else ""
            results.append(
                {
                    "id": int(s["id"]),
                    "title": str(s.get("name") or ""),
                    "artist": artists,
                    "album": album_name,
                    "duration_ms": int(s.get("duration") or 0),
                }
            )
        return results
    finally:
        if owns_client:
            await client.aclose()


async def fetch_netease_lyrics(
    song_id: int,
    *,
    timeout: float = 10.0,
    client: httpx.AsyncClient | None = None,
) -> FetchedLyrics:
    """根据网易云歌曲 ID 获取 YRC（优先）或 LRC 原文及参考中文译文。"""
    owns_client = client is None
    if client is None:
        client = httpx.AsyncClient(headers=_NETEASE_HEADERS, timeout=timeout)
    try:
        resp = await client.get(
            "https://music.163.com/api/song/lyric",
            params={"id": song_id, "lv": 1, "tv": 1, "yv": 1},
            headers=_NETEASE_HEADERS,
            timeout=timeout,
        )
        resp.raise_for_status()
        payload = resp.json()
        yrc_raw = (payload.get("yrc") or {}).get("lyric") or ""
        lrc_raw = (payload.get("lrc") or {}).get("lyric") or ""
        tlyric_raw = (payload.get("tlyric") or {}).get("lyric") or ""

        lines: list[RawLyricLine] = []
        source = "netease_lrc"
        if yrc_raw.strip():
            lines = parse_yrc(yrc_raw)
            if lines:
                source = "netease_yrc"
        if not lines and lrc_raw.strip():
            lines = parse_lrc(lrc_raw)
            source = "netease_lrc"

        _attach_translations(lines, tlyric_raw)
        return FetchedLyrics(
            lines=lines,
            source=source,
            lyrics_source="netease",
            netease_id=song_id,
        )
    finally:
        if owns_client:
            await client.aclose()


async def _try_netease_source(
    *,
    title: str,
    artist: str,
    netease_id: int | None,
    timeout: float,
    client: httpx.AsyncClient | None,
) -> FetchedLyrics | None:
    if netease_id is not None:
        fetched = await fetch_netease_lyrics(netease_id, timeout=timeout, client=client)
        if fetched.lines:
            fetched.title = title
            fetched.artist = artist
            return fetched

    if not title:
        return None

    queries = [f"{title} {artist}".strip()] if artist else []
    if title not in queries:
        queries.append(title)

    for query in queries:
        matches = await search_netease_song(query, limit=5, timeout=timeout, client=client)
        for match in matches:
            sim = _title_similarity(title, match["title"])
            if sim < 55:
                logger.debug(
                    "跳过不匹配的网易云候选: query='%s', candidate='%s' (sim=%.1f)",
                    title,
                    match["title"],
                    sim,
                )
                continue
            fetched = await fetch_netease_lyrics(match["id"], timeout=timeout, client=client)
            if fetched.lines and _lyrics_look_japanese(fetched.lines):
                fetched.title = match["title"] or title
                fetched.artist = match["artist"] or artist
                return fetched
    return None


# ---------------------------------------------------------------------------
# 优先级 2：LRCLIB (https://lrclib.net/api/search)
# ---------------------------------------------------------------------------


async def fetch_lrclib_lyrics(
    title: str,
    artist: str = "",
    *,
    duration_ms: int = 0,
    timeout: float = 10.0,
    client: httpx.AsyncClient | None = None,
) -> FetchedLyrics | None:
    """从 LRCLIB 检索歌词，优先 syncedLyrics，其次 plainLyrics。"""
    if not title.strip():
        return None

    owns_client = client is None
    if client is None:
        client = httpx.AsyncClient(headers=_LRCLIB_HEADERS, timeout=timeout)

    try:
        param_variants: list[dict[str, str]] = []
        if artist.strip():
            param_variants.append({"track_name": title, "artist_name": artist})
        param_variants.append({"q": title})

        candidates: list[dict] = []
        for params in param_variants:
            resp = await client.get(
                "https://lrclib.net/api/search",
                params=params,
                headers=_LRCLIB_HEADERS,
                timeout=timeout,
            )
            resp.raise_for_status()
            data = resp.json()
            if isinstance(data, list) and data:
                candidates = data
                break

        if not candidates:
            return None

        # 按歌名相似度、是否有同步轴及时间接近度排序
        scored: list[tuple[float, dict]] = []
        for item in candidates:
            if not isinstance(item, dict) or item.get("instrumental"):
                continue
            cand_title = str(item.get("trackName") or item.get("name") or "")
            sim = _title_similarity(title, cand_title)
            if sim < 55:
                continue
            bonus = 10.0 if (item.get("syncedLyrics") or "").strip() else 0.0
            if duration_ms > 0 and item.get("duration"):
                dur_diff_sec = abs(float(item["duration"]) - duration_ms / 1000.0)
                if dur_diff_sec <= 5.0:
                    bonus += 8.0
                elif dur_diff_sec > 30.0:
                    bonus -= 10.0
            scored.append((sim + bonus, item))

        scored.sort(key=lambda pair: pair[0], reverse=True)
        for _, item in scored:
            synced = str(item.get("syncedLyrics") or "").strip()
            plain = str(item.get("plainLyrics") or "").strip()
            lines: list[RawLyricLine] = []
            source = "lrclib_plain"
            if synced:
                lines = parse_lrc(synced)
                if lines:
                    source = "lrclib_synced"
            if not lines and plain:
                lines = parse_plain_lyrics(plain)
                source = "lrclib_plain"

            if lines and _lyrics_look_japanese(lines):
                return FetchedLyrics(
                    lines=lines,
                    source=source,
                    lyrics_source="lrclib",
                    title=str(item.get("trackName") or title),
                    artist=str(item.get("artistName") or artist),
                )
        return None
    finally:
        if owns_client:
            await client.aclose()


# ---------------------------------------------------------------------------
# 优先级 3：UtaTen (utaten.com) + <ruby> 振假名提取
# ---------------------------------------------------------------------------


class _UtaTenSearchParser(HTMLParser):
    """解析 UtaTen 搜索结果页，提取 /lyric/{id}/ 链接与歌名。"""

    def __init__(self) -> None:
        super().__init__()
        self.results: list[dict[str, str]] = []
        self._in_lyric_link = False
        self._current_href = ""
        self._text_buf: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag != "a":
            return
        attr_map = dict(attrs)
        href = attr_map.get("href") or ""
        if re.match(r"^/lyric/[A-Za-z0-9_-]+/?$", href):
            self._in_lyric_link = True
            self._current_href = href
            self._text_buf = []

    def handle_data(self, data: str) -> None:
        if self._in_lyric_link:
            self._text_buf.append(data)

    def handle_endtag(self, tag: str) -> None:
        if tag == "a" and self._in_lyric_link:
            title = re.sub(r"\s+", " ", "".join(self._text_buf)).strip()
            if title and self._current_href:
                self.results.append({"href": self._current_href, "title": title})
            self._in_lyric_link = False
            self._current_href = ""
            self._text_buf = []


class _UtaTenLyricParser(HTMLParser):
    """解析 UtaTen 歌词页 <div class='hiragana'>，同时还原原文与提取 <ruby> 振假名提示。"""

    def __init__(self) -> None:
        super().__init__()
        self.lines: list[RawLyricLine] = []
        self._in_body = False
        self._body_depth = 0

        self._in_ruby = False
        self._ruby_tag = ""
        self._in_rb = False
        self._in_rt = False
        self._rb_buf: list[str] = []
        self._rt_buf: list[str] = []

        self._line_text_buf: list[str] = []
        self._line_hints: list[tuple[str, str]] = []

    def _flush_ruby(self) -> None:
        rb = "".join(self._rb_buf).strip()
        rt = "".join(self._rt_buf).strip()
        if rb:
            self._line_text_buf.append(rb)
            if rt and rt != rb:
                self._line_hints.append((rb, rt))
        self._in_ruby = False
        self._ruby_tag = ""
        self._in_rb = False
        self._in_rt = False
        self._rb_buf = []
        self._rt_buf = []

    def _flush_line(self) -> None:
        text = re.sub(r"[ \t]+", " ", "".join(self._line_text_buf)).strip()
        if text and not _META_LINE_RE.match(text):
            self.lines.append(RawLyricLine(text=text, ruby_hints=list(self._line_hints)))
        self._line_text_buf = []
        self._line_hints = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attr_map = dict(attrs)
        cls_tokens = set((attr_map.get("class") or "").split())

        if not self._in_body:
            if tag == "div" and ("hiragana" in cls_tokens or "lyricBody" in cls_tokens):
                self._in_body = True
                self._body_depth = 1
            return

        if tag == "div":
            self._body_depth += 1
        elif tag == "br":
            if self._in_ruby:
                self._flush_ruby()
            self._flush_line()
        elif tag == "span" and "ruby" in cls_tokens:
            self._in_ruby = True
            self._ruby_tag = "span"
            self._rb_buf = []
            self._rt_buf = []
        elif tag == "ruby":
            self._in_ruby = True
            self._ruby_tag = "ruby"
            self._rb_buf = []
            self._rt_buf = []
        elif self._in_ruby:
            if (tag == "span" and "rb" in cls_tokens) or tag == "rb":
                self._in_rb = True
            elif (tag == "span" and "rt" in cls_tokens) or tag == "rt":
                self._in_rt = True

    def handle_data(self, data: str) -> None:
        if not self._in_body:
            return
        if self._in_ruby:
            if self._in_rt:
                self._rt_buf.append(data)
            elif self._in_rb or self._ruby_tag == "ruby":
                self._rb_buf.append(data)
            return

        # 普通文本中若直接含换行符也拆行
        if "\n" in data:
            parts = data.split("\n")
            for idx, part in enumerate(parts):
                if part:
                    self._line_text_buf.append(part)
                if idx < len(parts) - 1:
                    self._flush_line()
        else:
            self._line_text_buf.append(data)

    def handle_endtag(self, tag: str) -> None:
        if not self._in_body:
            return
        if self._in_ruby:
            if tag == "rt":
                self._in_rt = False
                return
            if tag == "rb":
                self._in_rb = False
                return
            if tag == "span":
                if self._in_rt:
                    self._in_rt = False
                    return
                if self._in_rb:
                    self._in_rb = False
                    return
                if self._ruby_tag == "span":
                    self._flush_ruby()
                    return
            if tag == "ruby" and self._ruby_tag == "ruby":
                self._flush_ruby()
                return

        if tag == "p":
            self._flush_line()
        elif tag == "div":
            self._body_depth -= 1
            if self._body_depth <= 0:
                if self._in_ruby:
                    self._flush_ruby()
                self._flush_line()
                self._in_body = False


def parse_utaten_search_html(html_text: str) -> list[dict[str, str]]:
    """解析 UtaTen 搜索结果页 HTML，返回去重后的候选歌曲列表。"""
    parser = _UtaTenSearchParser()
    parser.feed(html_text)
    seen: set[str] = set()
    unique: list[dict[str, str]] = []
    for item in parser.results:
        if item["href"] not in seen:
            seen.add(item["href"])
            unique.append(item)
    return unique


def parse_utaten_lyric_html(html_text: str) -> list[RawLyricLine]:
    """解析 UtaTen 歌词详情页 HTML，提取纯文本歌词行与 <ruby> 振假名提示。"""
    parser = _UtaTenLyricParser()
    parser.feed(html_text)
    return parser.lines


async def fetch_utaten_lyrics(
    title: str,
    artist: str = "",
    *,
    timeout: float = 10.0,
    client: httpx.AsyncClient | None = None,
) -> FetchedLyrics | None:
    """从 UtaTen 抓取日语官方歌词及 <ruby> 振假名提示。"""
    if not title.strip():
        return None

    owns_client = client is None
    if client is None:
        client = httpx.AsyncClient(headers=_JP_WEB_HEADERS, timeout=timeout, follow_redirects=True)

    try:
        param_variants: list[dict[str, str]] = []
        if artist.strip():
            param_variants.append({"title": title, "artist_name": artist})
        param_variants.append({"title": title})

        candidates: list[dict[str, str]] = []
        for params in param_variants:
            resp = await client.get(
                "https://utaten.com/search",
                params=params,
                headers=_JP_WEB_HEADERS,
                timeout=timeout,
            )
            resp.raise_for_status()
            candidates = parse_utaten_search_html(resp.text)
            if candidates:
                break

        scored = [(_title_similarity(title, c["title"]), c) for c in candidates]
        scored = [pair for pair in scored if pair[0] >= 55]
        scored.sort(key=lambda pair: pair[0], reverse=True)

        for _, cand in scored[:3]:
            page_url = urljoin("https://utaten.com/", cand["href"])
            page_resp = await client.get(page_url, headers=_JP_WEB_HEADERS, timeout=timeout)
            page_resp.raise_for_status()
            lines = parse_utaten_lyric_html(page_resp.text)
            if lines and _lyrics_look_japanese(lines):
                return FetchedLyrics(
                    lines=lines,
                    source="utaten",
                    lyrics_source="utaten",
                    title=cand["title"] or title,
                    artist=artist,
                )
        return None
    finally:
        if owns_client:
            await client.aclose()


# ---------------------------------------------------------------------------
# 优先级 4：Uta-Net (uta-net.com) 纯文本补漏
# ---------------------------------------------------------------------------


class _UtaNetSearchParser(HTMLParser):
    """解析 Uta-Net 搜索结果页，提取 /song/{id}/ 链接与歌名。"""

    def __init__(self) -> None:
        super().__init__()
        self.results: list[dict[str, str]] = []
        self._in_song_link = False
        self._current_href = ""
        self._text_buf: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag != "a":
            return
        attr_map = dict(attrs)
        href = attr_map.get("href") or ""
        if re.match(r"^/song/\d+/?$", href):
            self._in_song_link = True
            self._current_href = href
            self._text_buf = []

    def handle_data(self, data: str) -> None:
        if self._in_song_link:
            self._text_buf.append(data)

    def handle_endtag(self, tag: str) -> None:
        if tag == "a" and self._in_song_link:
            title = re.sub(r"\s+", " ", "".join(self._text_buf)).strip()
            if title and self._current_href:
                self.results.append({"href": self._current_href, "title": title})
            self._in_song_link = False
            self._current_href = ""
            self._text_buf = []


class _UtaNetLyricParser(HTMLParser):
    """解析 Uta-Net 歌词页 <div id='kashi_area'> 纯文本歌词。"""

    def __init__(self) -> None:
        super().__init__()
        self.lines: list[RawLyricLine] = []
        self._in_kashi = False
        self._depth = 0
        self._buf: list[str] = []

    def _flush_line(self) -> None:
        text = re.sub(r"[ \t]+", " ", "".join(self._buf)).strip()
        if text and not _META_LINE_RE.match(text):
            self.lines.append(RawLyricLine(text=text))
        self._buf = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attr_map = dict(attrs)
        if not self._in_kashi:
            if tag == "div" and attr_map.get("id") == "kashi_area":
                self._in_kashi = True
                self._depth = 1
            return

        if tag == "div":
            self._depth += 1
        elif tag == "br":
            self._flush_line()

    def handle_data(self, data: str) -> None:
        if not self._in_kashi:
            return
        if "\n" in data:
            parts = data.split("\n")
            for idx, part in enumerate(parts):
                if part:
                    self._buf.append(part)
                if idx < len(parts) - 1:
                    self._flush_line()
        else:
            self._buf.append(data)

    def handle_endtag(self, tag: str) -> None:
        if not self._in_kashi:
            return
        if tag == "div":
            self._depth -= 1
            if self._depth <= 0:
                self._flush_line()
                self._in_kashi = False


def parse_utanet_search_html(html_text: str) -> list[dict[str, str]]:
    """解析 Uta-Net 搜索结果页 HTML。"""
    parser = _UtaNetSearchParser()
    parser.feed(html_text)
    seen: set[str] = set()
    unique: list[dict[str, str]] = []
    for item in parser.results:
        if item["href"] not in seen:
            seen.add(item["href"])
            unique.append(item)
    return unique


def parse_utanet_lyric_html(html_text: str) -> list[RawLyricLine]:
    """解析 Uta-Net 歌词详情页 HTML，提取纯文本歌词行。"""
    parser = _UtaNetLyricParser()
    parser.feed(html_text)
    return parser.lines


async def fetch_utanet_lyrics(
    title: str,
    artist: str = "",
    *,
    timeout: float = 10.0,
    client: httpx.AsyncClient | None = None,
) -> FetchedLyrics | None:
    """从 Uta-Net 抓取纯文本日语歌词补漏。"""
    if not title.strip():
        return None

    owns_client = client is None
    if client is None:
        client = httpx.AsyncClient(headers=_JP_WEB_HEADERS, timeout=timeout, follow_redirects=True)

    try:
        resp = await client.get(
            "https://www.uta-net.com/search/",
            params={"Keyword": title, "Aselect": "2"},
            headers=_JP_WEB_HEADERS,
            timeout=timeout,
        )
        resp.raise_for_status()
        candidates = parse_utanet_search_html(resp.text)
        scored = [(_title_similarity(title, c["title"]), c) for c in candidates]
        scored = [pair for pair in scored if pair[0] >= 55]
        scored.sort(key=lambda pair: pair[0], reverse=True)

        for _, cand in scored[:3]:
            page_url = urljoin("https://www.uta-net.com/", cand["href"])
            page_resp = await client.get(page_url, headers=_JP_WEB_HEADERS, timeout=timeout)
            page_resp.raise_for_status()
            lines = parse_utanet_lyric_html(page_resp.text)
            if lines and _lyrics_look_japanese(lines):
                return FetchedLyrics(
                    lines=lines,
                    source="utanet",
                    lyrics_source="utanet",
                    title=cand["title"] or title,
                    artist=artist,
                )
        return None
    finally:
        if owns_client:
            await client.aclose()


# ---------------------------------------------------------------------------
# 优先级 5：B 站视频自带信息兜底（CC 字幕 + 视频简介）
# ---------------------------------------------------------------------------


def _split_bilingual_cue(raw_text: str) -> tuple[str, str]:
    """将双语字幕单条内容拆分为 (日语原文, 中文参考译文)。"""
    cleaned = html.unescape(re.sub(r"<[^>]+>", "", raw_text)).strip()
    parts = [p.strip() for p in cleaned.splitlines() if p.strip()]
    if not parts:
        return "", ""
    if len(parts) == 1:
        return parts[0], ""

    jp_parts: list[str] = []
    other_parts: list[str] = []
    for p in parts:
        if _JP_KANA_RE.search(p):
            jp_parts.append(p)
        else:
            other_parts.append(p)

    if jp_parts:
        return " ".join(jp_parts), " ".join(other_parts)
    return parts[0], " ".join(parts[1:])


def _ts_groups_to_ms(h: str | None, m: str, s: str, frac: str) -> int:
    hours = int(h) if h else 0
    ms = int(frac.ljust(3, "0")[:3])
    return ((hours * 60 + int(m)) * 60 + int(s)) * 1000 + ms


def parse_bilibili_subtitle_payload(payload_text: str, ext: str = "") -> list[RawLyricLine]:
    """解析 B 站 CC 字幕（支持 B 站 JSON、SRT 与 WebVTT 格式）。"""
    text = payload_text.strip()
    if not text:
        return []

    lines: list[RawLyricLine] = []

    # 1. B 站原生 JSON 字幕：{"body": [{"from": 1.2, "to": 3.4, "content": "..."}]}
    if ext.lower() == "json" or text.startswith("{"):
        try:
            data = json.loads(text)
            body = data.get("body") if isinstance(data, dict) else None
            if isinstance(body, list):
                for item in body:
                    if not isinstance(item, dict):
                        continue
                    content = str(item.get("content") or "").strip()
                    if not content:
                        continue
                    jp_text, trans = _split_bilingual_cue(content)
                    if not jp_text or _META_LINE_RE.match(jp_text):
                        continue
                    start_ms = max(0, int(round(float(item.get("from", 0.0)) * 1000)))
                    end_ms = max(start_ms + 300, int(round(float(item.get("to", 0.0)) * 1000)))
                    lines.append(
                        RawLyricLine(
                            text=jp_text,
                            start_ms=start_ms,
                            end_ms=end_ms,
                            translation=trans,
                        )
                    )
                lines.sort(key=lambda ln: ln.start_ms or 0)
                return lines
        except (ValueError, TypeError):
            pass

    # 2. SRT / WebVTT 字幕
    blocks = re.split(r"\r?\n\s*\r?\n", text)
    for block in blocks:
        raw_lines = [ln.strip() for ln in block.splitlines() if ln.strip()]
        if not raw_lines:
            continue
        time_idx = -1
        time_match = None
        for idx, ln in enumerate(raw_lines):
            m = _SRT_VTT_TIME_RE.search(ln)
            if m:
                time_idx = idx
                time_match = m
                break
        if time_match is None:
            continue
        cue_body = "\n".join(raw_lines[time_idx + 1 :]).strip()
        if not cue_body:
            continue
        jp_text, trans = _split_bilingual_cue(cue_body)
        if not jp_text or _META_LINE_RE.match(jp_text):
            continue
        start_ms = _ts_groups_to_ms(
            time_match.group(1), time_match.group(2), time_match.group(3), time_match.group(4)
        )
        end_ms = _ts_groups_to_ms(
            time_match.group(5), time_match.group(6), time_match.group(7), time_match.group(8)
        )
        lines.append(
            RawLyricLine(
                text=jp_text,
                start_ms=start_ms,
                end_ms=max(start_ms + 300, end_ms),
                translation=trans,
            )
        )

    lines.sort(key=lambda ln: ln.start_ms or 0)
    return lines


def extract_lyrics_from_bilibili_description(description: str) -> list[RawLyricLine]:
    """从 B 站视频简介中提取多行日语歌词段落，过滤时间戳、链接与无关广告。"""
    if not description or not description.strip():
        return []

    blocks: list[list[str]] = []
    current_block: list[str] = []
    blank_streak = 0

    for raw_line in description.splitlines():
        stripped = raw_line.strip()
        if not stripped:
            blank_streak += 1
            # 允许段落间单空行（副歌/主歌分段），连续 2+ 空行切块
            if blank_streak >= 2 and current_block:
                blocks.append(current_block)
                current_block = []
            continue

        blank_streak = 0
        if _BILI_NOISE_LINE_RE.search(stripped):
            if current_block:
                blocks.append(current_block)
                current_block = []
            continue

        cleaned = _DESC_LEADING_TS_RE.sub("", stripped).strip()
        if not cleaned or _META_LINE_RE.match(cleaned) or _BILI_NOISE_LINE_RE.search(cleaned):
            if current_block:
                blocks.append(current_block)
                current_block = []
            continue

        # 单行过长通常是长段介绍文字，而非歌词
        if len(cleaned) > 80:
            if current_block:
                blocks.append(current_block)
                current_block = []
            continue

        if _JP_KANA_RE.search(cleaned):
            current_block.append(cleaned)
        else:
            # 遇到非日语行（如纯中文说明/分隔线），结束当前块
            if current_block:
                blocks.append(current_block)
                current_block = []

    if current_block:
        blocks.append(current_block)

    # 选择最长且满足日语校验的歌词段落（至少 4 行）
    best_lines: list[RawLyricLine] = []
    for blk in sorted(blocks, key=len, reverse=True):
        if len(blk) < 4:
            continue
        candidate = [RawLyricLine(text=ln) for ln in blk]
        if _lyrics_look_japanese(candidate):
            best_lines = candidate
            break
    return best_lines


def _rank_bilibili_subtitle_langs(subtitles: dict[str, list[dict]]) -> list[tuple[str, list[dict]]]:
    """按日语优先、其次双语/中文字幕排序轨道。"""

    def _priority(lang: str) -> int:
        low = lang.lower()
        if low in {"ja", "ja-jp", "jpn"} or low.startswith("ja-"):
            return 0
        if "ja" in low:
            return 1
        if low in {"zh-cn", "zh-hans", "zh-hant", "zh"} or low.startswith("zh"):
            return 2
        return 3

    items = [(lang, tracks) for lang, tracks in subtitles.items() if tracks]
    items.sort(key=lambda pair: (_priority(pair[0]), pair[0]))
    return items


async def fetch_bilibili_meta_lyrics(
    *,
    description: str = "",
    subtitles: dict[str, list[dict]] | None = None,
    title: str = "",
    artist: str = "",
    timeout: float = 10.0,
    client: httpx.AsyncClient | None = None,
) -> FetchedLyrics | None:
    """优先级 5：从 B 站 CC 字幕或视频简介提取日语歌词兜底。"""
    # 5a. 优先检查日语/双语 CC 字幕
    if subtitles:
        owns_client = client is None
        http_client = client
        try:
            for lang, tracks in _rank_bilibili_subtitle_langs(subtitles):
                for track in tracks:
                    ext = str(track.get("ext") or "")
                    payload = str(track.get("data") or "")
                    if not payload and track.get("url"):
                        if http_client is None:
                            http_client = httpx.AsyncClient(headers=_BILI_HEADERS, timeout=timeout)
                        try:
                            resp = await http_client.get(
                                str(track["url"]),
                                headers=_BILI_HEADERS,
                                timeout=timeout,
                            )
                            resp.raise_for_status()
                            payload = resp.text
                        except Exception as exc:
                            logger.warning("B 站字幕轨道 (%s) 拉取失败，跳过: %s", lang, exc)
                            continue
                    if not payload:
                        continue
                    lines = parse_bilibili_subtitle_payload(payload, ext=ext)
                    if lines and _lyrics_look_japanese(lines):
                        return FetchedLyrics(
                            lines=lines,
                            source="bilibili_cc",
                            lyrics_source="bilibili_meta",
                            title=title,
                            artist=artist,
                        )
        finally:
            if owns_client and http_client is not None:
                await http_client.aclose()

    # 5b. 其次检查视频简介中的多行日语歌词段落
    desc_lines = extract_lyrics_from_bilibili_description(description)
    if desc_lines:
        return FetchedLyrics(
            lines=desc_lines,
            source="bilibili_desc",
            lyrics_source="bilibili_meta",
            title=title,
            artist=artist,
        )

    return None


# ---------------------------------------------------------------------------
# 统一多源瀑布流入口
# ---------------------------------------------------------------------------


async def resolve_lyrics(
    *,
    title: str = "",
    artist: str = "",
    duration_ms: int = 0,
    netease_id: int | None = None,
    lyrics_text: str = "",
    lyrics_file: str | Path = "",
    bilibili_description: str = "",
    bilibili_subtitles: dict[str, list[dict]] | None = None,
    timeout_seconds: float = 10.0,
    client: httpx.AsyncClient | None = None,
) -> FetchedLyrics:
    """统一 6 级歌词瀑布流检索入口，命中有效日语歌词即停止，单源失败无缝降级。

    优先级：
    0. 手动文本 / 本地 .lrc 文件 (manual)
    1. 网易云音乐 (netease)
    2. LRCLIB (lrclib)
    3. UtaTen + <ruby> 振假名 (utaten)
    4. Uta-Net 纯文本补漏 (utanet)
    5. B 站 CC 字幕 / 视频简介 (bilibili_meta)
    兜底：返回空 lines 与 lyrics_source="whisper_fallback"（是否允许听写由调用方控制）
    """
    # 优先级 0：用户手动传入文本或本地歌词文件
    manual_raw = lyrics_text
    if not manual_raw.strip() and lyrics_file:
        manual_raw = Path(lyrics_file).read_text(encoding="utf-8")

    if manual_raw.strip():
        is_lrc = bool(_LRC_TIME_RE.search(manual_raw))
        return FetchedLyrics(
            lines=parse_plain_lyrics(manual_raw),
            source="manual_lrc" if is_lrc else "manual_plain",
            lyrics_source="manual",
            title=title,
            artist=artist,
        )

    cleaned_title, cleaned_artist = extract_search_query(title, artist)
    logger.info(
        "启动多源歌词瀑布流检索: raw_title='%s' -> query_title='%s', query_artist='%s'",
        title,
        cleaned_title,
        cleaned_artist,
    )

    # 优先级 1：网易云音乐
    try:
        res = await _try_netease_source(
            title=cleaned_title,
            artist=cleaned_artist,
            netease_id=netease_id,
            timeout=timeout_seconds,
            client=client,
        )
        if res is not None:
            logger.info("歌词命中 [优先级 1 / netease]: %s (%d 句)", res.title, len(res.lines))
            return res
    except Exception as exc:
        logger.warning("词源 [netease] 检索失败，降级下一源: %s", exc)

    # 优先级 2：LRCLIB
    try:
        res = await fetch_lrclib_lyrics(
            cleaned_title,
            cleaned_artist,
            duration_ms=duration_ms,
            timeout=timeout_seconds,
            client=client,
        )
        if res is not None:
            logger.info("歌词命中 [优先级 2 / lrclib]: %s (%d 句)", res.title, len(res.lines))
            return res
    except Exception as exc:
        logger.warning("词源 [lrclib] 检索失败，降级下一源: %s", exc)

    # 优先级 3：UtaTen（附带 <ruby> 振假名提示）
    try:
        res = await fetch_utaten_lyrics(
            cleaned_title,
            cleaned_artist,
            timeout=timeout_seconds,
            client=client,
        )
        if res is not None:
            hint_count = sum(len(ln.ruby_hints) for ln in res.lines)
            logger.info(
                "歌词命中 [优先级 3 / utaten]: %s (%d 句, %d 条振假名提示)",
                res.title,
                len(res.lines),
                hint_count,
            )
            return res
    except Exception as exc:
        logger.warning("词源 [utaten] 检索失败，降级下一源: %s", exc)

    # 优先级 4：Uta-Net（纯文本补漏）
    try:
        res = await fetch_utanet_lyrics(
            cleaned_title,
            cleaned_artist,
            timeout=timeout_seconds,
            client=client,
        )
        if res is not None:
            logger.info("歌词命中 [优先级 4 / utanet]: %s (%d 句)", res.title, len(res.lines))
            return res
    except Exception as exc:
        logger.warning("词源 [utanet] 检索失败，降级下一源: %s", exc)

    # 优先级 5：B 站视频自带 CC 字幕 / 视频简介兜底
    try:
        res = await fetch_bilibili_meta_lyrics(
            description=bilibili_description,
            subtitles=bilibili_subtitles,
            title=cleaned_title,
            artist=cleaned_artist or artist,
            timeout=timeout_seconds,
            client=client,
        )
        if res is not None:
            logger.info(
                "歌词命中 [优先级 5 / bilibili_meta (%s)]: %d 句",
                res.source,
                len(res.lines),
            )
            return res
    except Exception as exc:
        logger.warning("词源 [bilibili_meta] 解析失败: %s", exc)

    logger.warning("全部 6 级词源均未检索到有效日语歌词: title='%s'", cleaned_title)
    return FetchedLyrics(
        lines=[],
        source="whisper_only",
        lyrics_source="whisper_fallback",
        title=cleaned_title,
        artist=cleaned_artist or artist,
    )


# ---------------------------------------------------------------------------
# M3.1: 多源候选歌词并发预览 (--search-lyrics)
# ---------------------------------------------------------------------------

_MAX_DETAIL_FETCH_PER_SOURCE = 4
_DURATION_MISMATCH_THRESHOLD_MS = 30_000
_DURATION_MISMATCH_RATIO = 0.72


def _format_lrc_timestamp(ms: int) -> str:
    safe_ms = max(0, int(ms))
    minutes = safe_ms // 60_000
    seconds = (safe_ms % 60_000) // 1000
    centis = (safe_ms % 1000) // 10
    return f"[{minutes:02d}:{seconds:02d}.{centis:02d}]"


def _lines_to_lrc_text(lines: list[RawLyricLine], *, has_timestamps: bool) -> str:
    """将解析后的歌词行转为可被 --lyrics 100% 消费的标准 LRC 或纯文本。"""
    out: list[str] = []
    for ln in lines:
        text = ln.text.strip()
        if not text:
            continue
        if has_timestamps and ln.start_ms is not None:
            out.append(f"{_format_lrc_timestamp(ln.start_ms)}{text}")
        else:
            out.append(text)
    return "\n".join(out)


def _compute_duration_check(
    candidate_duration_ms: int | None,
    target_duration_sec: float | None,
) -> tuple[float | None, bool | None]:
    """按双向防呆规则计算时长差值与片段错版预警。

    - 无候选时长（如 UtaTen/Uta-Net 纯文本）或未传入 target_duration_sec 时返回 (None, None)，绝不误报。
    - 有候选时长且传入 target_duration_sec > 0 时：
      |cand_ms - target_ms| > 30000 且 min/max < 0.72 判定为 True。
    """
    if target_duration_sec is None or target_duration_sec <= 0:
        return None, None
    if candidate_duration_ms is None or candidate_duration_ms <= 0:
        return None, None

    target_ms = int(round(target_duration_sec * 1000.0))
    if target_ms <= 0:
        return None, None

    delta_sec = round((candidate_duration_ms - target_ms) / 1000.0, 1)
    diff_ms = abs(candidate_duration_ms - target_ms)
    ratio = min(candidate_duration_ms, target_ms) / max(candidate_duration_ms, target_ms)
    mismatch = diff_ms > _DURATION_MISMATCH_THRESHOLD_MS and ratio < _DURATION_MISMATCH_RATIO
    return delta_sec, mismatch


def _build_candidate(
    *,
    cand_id: str,
    source: Literal["netease", "lrclib", "utaten", "utanet"],
    title: str,
    artist: str,
    album: str,
    lines: list[RawLyricLine],
    raw_lrc_text: str,
    api_duration_ms: int | None,
    target_duration_sec: float | None,
    netease_id: int | None = None,
) -> LyricsCandidate | None:
    non_empty_lines = [ln for ln in lines if ln.text.strip()]
    if not non_empty_lines:
        return None

    has_timestamps = any(ln.start_ms is not None for ln in non_empty_lines)
    lyrics_span_ms = 0
    if has_timestamps:
        end_candidates = [
            ln.end_ms if ln.end_ms is not None else (ln.start_ms or 0)
            for ln in non_empty_lines
            if ln.start_ms is not None
        ]
        if end_candidates:
            lyrics_span_ms = max(end_candidates)

    duration_ms: int | None = None
    if api_duration_ms is not None and api_duration_ms > 0:
        duration_ms = int(api_duration_ms)
    elif lyrics_span_ms > 0:
        duration_ms = int(lyrics_span_ms)

    lrc_text = raw_lrc_text.strip()
    if not lrc_text:
        lrc_text = _lines_to_lrc_text(non_empty_lines, has_timestamps=has_timestamps)

    preview_lines = [ln.text.strip() for ln in non_empty_lines[:5]]
    delta_sec, mismatch = _compute_duration_check(duration_ms, target_duration_sec)

    return LyricsCandidate(
        id=cand_id,
        source=source,
        title=title.strip(),
        artist=artist.strip(),
        album=album.strip(),
        duration_ms=duration_ms,
        line_count=len(non_empty_lines),
        has_timestamps=has_timestamps,
        preview_lines=preview_lines,
        lrc_text=lrc_text,
        netease_id=netease_id,
        duration_delta_sec=delta_sec,
        duration_mismatch_warning=mismatch,
    )


async def _fetch_netease_lyric_detail(
    song_id: int,
    *,
    timeout: float,
    client: httpx.AsyncClient,
) -> tuple[list[RawLyricLine], str]:
    """拉取网易云单曲歌词，返回 (解析行, 兼容 --lyrics 的 LRC 文本)。"""
    resp = await client.get(
        "https://music.163.com/api/song/lyric",
        params={"id": song_id, "lv": 1, "tv": 1, "yv": 1},
        headers=_NETEASE_HEADERS,
        timeout=timeout,
    )
    resp.raise_for_status()
    payload = resp.json()
    yrc_raw = str((payload.get("yrc") or {}).get("lyric") or "").strip()
    lrc_raw = str((payload.get("lrc") or {}).get("lyric") or "").strip()

    lines: list[RawLyricLine] = []
    if yrc_raw:
        lines = parse_yrc(yrc_raw)
    if not lines and lrc_raw:
        lines = parse_lrc(lrc_raw)
    if not lines:
        return [], ""

    # 若官方提供了标准 LRC 原文则直接保留；若仅有 YRC 则转为标准 [mm:ss.xx] LRC 便于 --lyrics 消费
    if lrc_raw and _LRC_TIME_RE.search(lrc_raw):
        return lines, lrc_raw
    return lines, _lines_to_lrc_text(lines, has_timestamps=True)


async def _search_netease_candidates(
    *,
    query: str,
    title: str,
    artist: str,
    target_duration_sec: float | None,
    timeout: float,
    client: httpx.AsyncClient,
) -> list[LyricsCandidate]:
    search_q = query.strip() or f"{title} {artist}".strip() or title.strip()
    if not search_q:
        return []

    matches = await search_netease_song(
        search_q,
        limit=_MAX_DETAIL_FETCH_PER_SOURCE,
        timeout=timeout,
        client=client,
    )
    results: list[LyricsCandidate] = []
    for match in matches[:_MAX_DETAIL_FETCH_PER_SOURCE]:
        song_id = int(match["id"])
        try:
            lines, lrc_text = await _fetch_netease_lyric_detail(
                song_id,
                timeout=timeout,
                client=client,
            )
        except Exception as exc:
            logger.debug("网易云候选 %s 歌词拉取失败，跳过: %s", song_id, exc)
            continue
        if not lines:
            continue
        cand = _build_candidate(
            cand_id=f"netease:{song_id}",
            source="netease",
            title=str(match.get("title") or title),
            artist=str(match.get("artist") or artist),
            album=str(match.get("album") or ""),
            lines=lines,
            raw_lrc_text=lrc_text,
            api_duration_ms=int(match.get("duration_ms") or 0) or None,
            target_duration_sec=target_duration_sec,
            netease_id=song_id,
        )
        if cand is not None:
            results.append(cand)
    return results


async def _search_lrclib_candidates(
    *,
    query: str,
    title: str,
    artist: str,
    target_duration_sec: float | None,
    timeout: float,
    client: httpx.AsyncClient,
) -> list[LyricsCandidate]:
    param_variants: list[dict[str, str]] = []
    if title.strip() and artist.strip():
        param_variants.append({"track_name": title.strip(), "artist_name": artist.strip()})
    fallback_q = query.strip() or f"{title} {artist}".strip() or title.strip()
    if fallback_q:
        param_variants.append({"q": fallback_q})
    if not param_variants:
        return []

    raw_items: list[dict] = []
    for params in param_variants:
        resp = await client.get(
            "https://lrclib.net/api/search",
            params=params,
            headers=_LRCLIB_HEADERS,
            timeout=timeout,
        )
        resp.raise_for_status()
        data = resp.json()
        if isinstance(data, list) and data:
            raw_items = data
            break

    results: list[LyricsCandidate] = []
    for item in raw_items:
        if not isinstance(item, dict) or item.get("instrumental"):
            continue
        synced = str(item.get("syncedLyrics") or "").strip()
        plain = str(item.get("plainLyrics") or "").strip()
        lines: list[RawLyricLine] = []
        raw_text = ""
        if synced:
            lines = parse_lrc(synced)
            raw_text = synced
        if not lines and plain:
            lines = parse_plain_lyrics(plain)
            raw_text = plain
        if not lines:
            continue

        item_id = item.get("id")
        if item_id is not None and str(item_id).strip():
            cand_id = f"lrclib:{item_id}"
        else:
            digest = hashlib.sha1(
                f"{item.get('trackName','')}|{item.get('artistName','')}|{raw_text[:80]}".encode("utf-8")
            ).hexdigest()[:12]
            cand_id = f"lrclib:{digest}"

        dur_val = item.get("duration")
        api_dur_ms = int(round(float(dur_val) * 1000)) if dur_val and float(dur_val) > 0 else None

        cand = _build_candidate(
            cand_id=cand_id,
            source="lrclib",
            title=str(item.get("trackName") or item.get("name") or title),
            artist=str(item.get("artistName") or artist),
            album=str(item.get("albumName") or ""),
            lines=lines,
            raw_lrc_text=raw_text,
            api_duration_ms=api_dur_ms,
            target_duration_sec=target_duration_sec,
        )
        if cand is not None:
            results.append(cand)
        if len(results) >= 6:
            break
    return results


async def _search_utaten_candidates(
    *,
    query: str,
    title: str,
    artist: str,
    target_duration_sec: float | None,
    timeout: float,
    client: httpx.AsyncClient,
) -> list[LyricsCandidate]:
    search_title = title.strip() or query.strip()
    if not search_title:
        return []

    params: dict[str, str] = {"title": search_title}
    if artist.strip():
        params["artist_name"] = artist.strip()

    resp = await client.get(
        "https://utaten.com/search",
        params=params,
        headers=_JP_WEB_HEADERS,
        timeout=timeout,
    )
    resp.raise_for_status()
    items = parse_utaten_search_html(resp.text)
    if not items and artist.strip():
        resp = await client.get(
            "https://utaten.com/search",
            params={"title": search_title},
            headers=_JP_WEB_HEADERS,
            timeout=timeout,
        )
        resp.raise_for_status()
        items = parse_utaten_search_html(resp.text)

    results: list[LyricsCandidate] = []
    for item in items[:_MAX_DETAIL_FETCH_PER_SOURCE]:
        href = item["href"]
        slug = href.strip("/").split("/")[-1]
        page_url = urljoin("https://utaten.com/", href)
        try:
            page_resp = await client.get(page_url, headers=_JP_WEB_HEADERS, timeout=timeout)
            page_resp.raise_for_status()
        except Exception as exc:
            logger.debug("UtaTen 候选 %s 详情拉取失败，跳过: %s", slug, exc)
            continue
        lines = parse_utaten_lyric_html(page_resp.text)
        if not lines:
            continue
        cand = _build_candidate(
            cand_id=f"utaten:{slug}",
            source="utaten",
            title=item["title"] or search_title,
            artist=artist,
            album="",
            lines=lines,
            raw_lrc_text="",
            api_duration_ms=None,
            target_duration_sec=target_duration_sec,
        )
        if cand is not None:
            results.append(cand)
    return results


async def _search_utanet_candidates(
    *,
    query: str,
    title: str,
    artist: str,
    target_duration_sec: float | None,
    timeout: float,
    client: httpx.AsyncClient,
) -> list[LyricsCandidate]:
    search_title = title.strip() or query.strip()
    if not search_title:
        return []

    resp = await client.get(
        "https://www.uta-net.com/search/",
        params={"Keyword": search_title, "Aselect": "2"},
        headers=_JP_WEB_HEADERS,
        timeout=timeout,
    )
    resp.raise_for_status()
    items = parse_utanet_search_html(resp.text)

    results: list[LyricsCandidate] = []
    for item in items[:_MAX_DETAIL_FETCH_PER_SOURCE]:
        href = item["href"]
        song_slug = href.strip("/").split("/")[-1]
        page_url = urljoin("https://www.uta-net.com/", href)
        try:
            page_resp = await client.get(page_url, headers=_JP_WEB_HEADERS, timeout=timeout)
            page_resp.raise_for_status()
        except Exception as exc:
            logger.debug("Uta-Net 候选 %s 详情拉取失败，跳过: %s", song_slug, exc)
            continue
        lines = parse_utanet_lyric_html(page_resp.text)
        if not lines:
            continue
        cand = _build_candidate(
            cand_id=f"utanet:{song_slug}",
            source="utanet",
            title=item["title"] or search_title,
            artist=artist,
            album="",
            lines=lines,
            raw_lrc_text="",
            api_duration_ms=None,
            target_duration_sec=target_duration_sec,
        )
        if cand is not None:
            results.append(cand)
    return results


async def search_lyrics_candidates(
    *,
    query: str = "",
    title: str = "",
    artist: str = "",
    duration_sec: float | None = None,
    limit: int = 10,
    timeout_seconds: float = 10.0,
    client: httpx.AsyncClient | None = None,
) -> tuple[list[LyricsCandidate], dict[str, str]]:
    """并发聚合多源候选歌词供用户预览挑选，单源失败或超时绝不拖垮其余源。"""
    raw_query = query.strip()
    raw_title = title.strip()
    raw_artist = artist.strip()

    if not raw_query and not raw_title and not raw_artist:
        raise ValueError("请至少提供 --query 或 --title / --artist 搜索关键词。")

    if raw_title:
        cleaned_title, cleaned_artist = extract_search_query(raw_title, raw_artist)
    elif raw_query:
        cleaned_title, cleaned_artist = extract_search_query(raw_query, raw_artist)
    else:
        cleaned_title, cleaned_artist = raw_artist, ""

    effective_query = raw_query or f"{cleaned_title} {cleaned_artist}".strip() or cleaned_title
    safe_limit = max(1, int(limit))

    owns_client = client is None
    http_client = client or httpx.AsyncClient(timeout=timeout_seconds, follow_redirects=True)
    source_errors: dict[str, str] = {}

    async def _run_source(name: str, coro: Any) -> list[LyricsCandidate]:
        try:
            return await asyncio.wait_for(coro, timeout=timeout_seconds + 2.0)
        except Exception as exc:  # noqa: BLE001
            err_msg = f"{type(exc).__name__}: {exc}"
            logger.warning("候选词源 [%s] 检索失败，已忽略: %s", name, err_msg)
            source_errors[name] = err_msg
            return []

    try:
        batches = await asyncio.gather(
            _run_source(
                "netease",
                _search_netease_candidates(
                    query=effective_query,
                    title=cleaned_title,
                    artist=cleaned_artist,
                    target_duration_sec=duration_sec,
                    timeout=timeout_seconds,
                    client=http_client,
                ),
            ),
            _run_source(
                "lrclib",
                _search_lrclib_candidates(
                    query=effective_query,
                    title=cleaned_title,
                    artist=cleaned_artist,
                    target_duration_sec=duration_sec,
                    timeout=timeout_seconds,
                    client=http_client,
                ),
            ),
            _run_source(
                "utaten",
                _search_utaten_candidates(
                    query=effective_query,
                    title=cleaned_title,
                    artist=cleaned_artist,
                    target_duration_sec=duration_sec,
                    timeout=timeout_seconds,
                    client=http_client,
                ),
            ),
            _run_source(
                "utanet",
                _search_utanet_candidates(
                    query=effective_query,
                    title=cleaned_title,
                    artist=cleaned_artist,
                    target_duration_sec=duration_sec,
                    timeout=timeout_seconds,
                    client=http_client,
                ),
            ),
        )
    finally:
        if owns_client:
            await http_client.aclose()

    deduped: list[LyricsCandidate] = []
    seen_ids: set[str] = set()
    for batch in batches:
        for cand in batch:
            if cand.id in seen_ids:
                continue
            seen_ids.add(cand.id)
            deduped.append(cand)

    source_rank = {"netease": 0, "lrclib": 1, "utaten": 2, "utanet": 3}
    compare_title = cleaned_title or effective_query

    def _sort_key(c: LyricsCandidate) -> tuple[float, int]:
        score = _title_similarity(compare_title, c.title)
        if c.has_timestamps:
            score += 15.0
        if c.duration_mismatch_warning is True:
            score -= 25.0
        elif c.duration_delta_sec is not None and abs(c.duration_delta_sec) <= 5.0:
            score += 10.0
        return (-score, source_rank.get(c.source, 9))

    deduped.sort(key=_sort_key)
    return deduped[:safe_limit], source_errors
