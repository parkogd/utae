"""Step 1: 音源获取模块（B 站 yt-dlp 抓取 + Cookie 防 412 / 本地音频导入 + 封面处理）。"""

from __future__ import annotations

import logging
import os
import re
import shutil
from contextlib import contextmanager
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterator
from urllib.parse import urlparse

from PIL import Image

from core.audio_utils import probe_audio_info, resolve_ffmpeg_binaries
from core.models import BilibiliConfig

logger = logging.getLogger(__name__)

SUPPORTED_LOCAL_EXTENSIONS = {".mp3", ".flac", ".wav", ".m4a", ".ogg", ".opus", ".aac", ".wma"}


@dataclass
class AcquiredMedia:
    """Step 1 产出：临时原始音轨路径、封面路径、探测元信息与 B 站自带简介/字幕轨道。"""

    audio_path: Path
    cover_path: Path | None
    title: str
    artist: str
    duration_ms: int
    source_url: str
    description: str = ""
    subtitles: dict[str, list[dict]] = field(default_factory=dict)


def _normalize_cover_image(src: Path, dst: Path, max_size: int = 800) -> Path:
    """将任意格式封面图转换为标准 RGB JPEG（最大边 800px，兼顾清晰度与体积）。"""
    dst.parent.mkdir(parents=True, exist_ok=True)
    with Image.open(src) as img:
        rgb = img.convert("RGB")
        rgb.thumbnail((max_size, max_size), Image.Resampling.LANCZOS)
        rgb.save(dst, format="JPEG", quality=88, optimize=True)
    return dst


def _create_placeholder_cover(dst: Path) -> Path:
    """无封面时生成简洁的深色渐变占位封面，确保 songs/{song_id}/cover.jpg 始终存在。"""
    dst.parent.mkdir(parents=True, exist_ok=True)
    img = Image.new("RGB", (600, 600), color=(28, 32, 46))
    img.save(dst, format="JPEG", quality=85)
    return dst


def _resolve_yt_dlp_cachedir() -> str | bool:
    """将 yt-dlp 缓存目录外置到 XDG_CACHE_HOME，未设置时禁用默认全局缓存写入。"""
    xdg = os.environ.get("XDG_CACHE_HOME", "").strip()
    if xdg:
        return str(Path(xdg) / "yt-dlp")
    return False


_BILIBILI_PCDN_HOST_MARKERS = (
    "mcdn.bilivideo.cn",
    ".mcdn.",
    "szbdyd.com",
    "mountaintoys.cn",
    ".edge.",
    "pcdn",
    "biliapi",
)

_FAILED_HOST_PATTERNS = (
    re.compile(r"host=['\"]([^'\"\s:]+)", re.IGNORECASE),
    re.compile(r"connection\s+to\s+([^\s:,'\"/]+)", re.IGNORECASE),
    re.compile(r"https?://([^\s:/'\"]+)", re.IGNORECASE),
)


def _is_bilibili_pcdn_url(url: str) -> bool:
    """判断 B 站媒体流 URL 是否命中 PCDN 家宽节点或非标准端口劣化节点。"""
    if not url:
        return False
    parsed = urlparse(url)
    hostname = (parsed.hostname or "").lower()
    try:
        port = parsed.port
    except ValueError:
        return True
    if port not in (None, 80, 443):
        return True
    return any(marker in hostname for marker in _BILIBILI_PCDN_HOST_MARKERS)


def _score_bilibili_stream_url(url: str) -> int:
    """为 B 站媒体流候选 URL 打分，优先标准 443/80 端口官方 CDN，压低 PCDN 节点。"""
    if not isinstance(url, str) or not url.strip():
        return -1000
    parsed = urlparse(url.strip())
    scheme = (parsed.scheme or "").lower()
    hostname = (parsed.hostname or "").lower()
    if scheme not in ("http", "https") or not hostname:
        return -1000
    if _is_bilibili_pcdn_url(url):
        return -100
    if hostname.endswith(".bilivideo.com") or hostname.endswith(".bilivideo.cn"):
        if "mirror" in hostname:
            return 120
        if "upos-" in hostname:
            return 100
        return 80
    return 20


def select_best_bilibili_url(
    item: dict[str, Any],
    *,
    blocked_hosts: set[str] | None = None,
) -> str | None:
    """从单条 B 站 DASH 流信息中优选最稳定的媒体流 URL（避开 PCDN 与黑名单节点）。"""
    if not isinstance(item, dict):
        return None

    candidates: list[str] = []
    seen: set[str] = set()

    def _add_candidate(value: Any) -> None:
        if isinstance(value, str):
            cleaned = value.strip()
            if cleaned and cleaned not in seen:
                seen.add(cleaned)
                candidates.append(cleaned)

    for key in ("baseUrl", "base_url", "url"):
        _add_candidate(item.get(key))

    for key in ("backupUrl", "backup_url"):
        raw_backup = item.get(key)
        if isinstance(raw_backup, str):
            _add_candidate(raw_backup)
        elif isinstance(raw_backup, list):
            for entry in raw_backup:
                _add_candidate(entry)

    if not candidates:
        return None

    normalized_blocked = {h.strip().lower() for h in blocked_hosts if isinstance(h, str) and h.strip()} if blocked_hosts else set()
    if normalized_blocked:
        filtered = [
            cand
            for cand in candidates
            if (urlparse(cand).hostname or "").lower() not in normalized_blocked
        ]
        pool = filtered if filtered else candidates
    else:
        pool = candidates

    return max(pool, key=_score_bilibili_stream_url)


def _rewrite_bilibili_play_info_urls(
    play_info: Any,
    *,
    blocked_hosts: set[str] | None = None,
) -> Any:
    """浅拷贝改写 B 站 play_info['dash'] 中的主 URL，将 PCDN 节点切换为优选官方 CDN。"""
    if not isinstance(play_info, dict) or not isinstance(play_info.get("dash"), dict):
        return play_info

    switched_pairs: list[tuple[str, str]] = []
    switched_seen: set[tuple[str, str]] = set()
    normalized_blocked = {h.strip().lower() for h in blocked_hosts if isinstance(h, str) and h.strip()} if blocked_hosts else set()

    def _rewrite_item(item: Any) -> Any:
        if not isinstance(item, dict):
            return item
        best_url = select_best_bilibili_url(item, blocked_hosts=blocked_hosts)
        if not best_url:
            return item

        orig_url = item.get("baseUrl") or item.get("base_url") or item.get("url")
        if isinstance(orig_url, str) and orig_url.strip() and orig_url.strip() != best_url:
            orig_host = (urlparse(orig_url).hostname or "").lower()
            best_host = (urlparse(best_url).hostname or "").lower()
            if (
                _is_bilibili_pcdn_url(orig_url) or orig_host in normalized_blocked
            ) and not _is_bilibili_pcdn_url(best_url):
                pair = (orig_host or orig_url, best_host or best_url)
                if pair not in switched_seen:
                    switched_seen.add(pair)
                    switched_pairs.append(pair)

        copied = dict(item)
        copied["baseUrl"] = best_url
        copied["base_url"] = best_url
        return copied

    new_play_info = dict(play_info)
    new_dash = dict(play_info["dash"])

    if isinstance(new_dash.get("audio"), list):
        new_dash["audio"] = [_rewrite_item(it) for it in new_dash["audio"]]

    if isinstance(new_dash.get("dolby"), dict):
        new_dolby = dict(new_dash["dolby"])
        if isinstance(new_dolby.get("audio"), list):
            new_dolby["audio"] = [_rewrite_item(it) for it in new_dolby["audio"]]
        new_dash["dolby"] = new_dolby

    if isinstance(new_dash.get("flac"), dict):
        new_flac = dict(new_dash["flac"])
        flac_audio = new_flac.get("audio")
        if isinstance(flac_audio, dict):
            new_flac["audio"] = _rewrite_item(flac_audio)
        elif isinstance(flac_audio, list):
            new_flac["audio"] = [_rewrite_item(it) for it in flac_audio]
        new_dash["flac"] = new_flac

    if isinstance(new_dash.get("video"), list):
        new_dash["video"] = [_rewrite_item(it) for it in new_dash["video"]]

    new_play_info["dash"] = new_dash

    if switched_pairs:
        summary = ", ".join(f"{src} -> {dst}" for src, dst in switched_pairs[:3])
        logger.info("已将 B 站媒体流节点从 PCDN/故障节点切换为官方 CDN: %s", summary)

    return new_play_info


@contextmanager
def _bilibili_pcdn_avoidance(blocked_hosts: set[str] | None = None) -> Iterator[None]:
    """安全上下文管理器：临时包裹 yt-dlp 的 BiliBiliIE.extract_formats 以避开 PCDN 节点。"""
    try:
        from yt_dlp.extractor.bilibili import BiliBiliIE
    except Exception:
        yield
        return

    orig_extract_formats = getattr(BiliBiliIE, "extract_formats", None)
    if not callable(orig_extract_formats):
        yield
        return

    def _wrapped_extract_formats(self: Any, play_info: Any, *args: Any, **kwargs: Any) -> Any:
        rewritten = _rewrite_bilibili_play_info_urls(play_info, blocked_hosts=blocked_hosts)
        return orig_extract_formats(self, rewritten, *args, **kwargs)

    BiliBiliIE.extract_formats = _wrapped_extract_formats
    try:
        yield
    finally:
        BiliBiliIE.extract_formats = orig_extract_formats


def _is_proxy_connection_error(exc: Exception) -> bool:
    """判断异常是否由不可用的系统代理连接失败导致。"""
    msg = str(exc).lower()
    if (
        "unable to connect to proxy" in msg
        or "proxyerror" in msg
        or "cannot connect to proxy" in msg
    ):
        return True
    return "proxy" in msg and "10061" in msg


def _is_transient_cdn_timeout(exc: Exception) -> bool:
    """判断异常是否为单 CDN 节点连接超时/拒绝/断连等可换源重试的瞬态错误。"""
    msg = str(exc).lower()
    return any(
        marker in msg
        for marker in (
            "timed out",
            "connection refused",
            "remotedisconnected",
            "connection reset",
        )
    )


def _extract_failed_host(exc: Exception) -> str | None:
    """尝试从网络超时/连接异常文本中提取出错的 CDN 主机名。"""
    msg = str(exc)
    for pattern in _FAILED_HOST_PATTERNS:
        match = pattern.search(msg)
        if match:
            host = match.group(1).strip().lower()
            if host:
                return host
    return None


def _extract_info_with_proxy_fallback(
    yt_dlp_mod: Any,
    url: str,
    opts: dict[str, Any],
    *,
    download: bool,
) -> Any:
    """执行 yt-dlp extract_info，支持死代理直连重试与 B 站 CDN 节点超时换源重试。"""
    current_opts = opts
    blocked_hosts: set[str] = set()
    proxy_retried = False
    cdn_retried = False

    while True:
        try:
            with _bilibili_pcdn_avoidance(blocked_hosts):
                with yt_dlp_mod.YoutubeDL(current_opts) as ydl:
                    return ydl.extract_info(url, download=download)
        except Exception as exc:
            if (
                not proxy_retried
                and current_opts.get("proxy") != ""
                and _is_proxy_connection_error(exc)
            ):
                logger.warning("检测到系统代理不可用，正在尝试绕过代理直连重试...")
                current_opts = {**current_opts, "proxy": ""}
                proxy_retried = True
                continue

            if download and not cdn_retried and _is_transient_cdn_timeout(exc):
                failed_host = _extract_failed_host(exc)
                if failed_host:
                    blocked_hosts.add(failed_host)
                    logger.warning(
                        "检测到音频流节点 %s 连接超时/失败，已加入黑名单并切换备用官方 CDN 重试...",
                        failed_host,
                    )
                else:
                    logger.warning("检测到音频流节点连接超时/失败，正在切换备用官方 CDN 重试...")
                cdn_retried = True
                continue

            raise


def build_yt_dlp_options(
    work_dir: Path,
    bilibili_cfg: BilibiliConfig,
    ffmpeg_path: str = "",
    progress_hook: Callable[[dict], None] | None = None,
) -> dict:
    """构造 yt-dlp 参数字典（优先最高音质音轨 + 封面图 + Cookie 防 B 站 412）。"""
    ffmpeg_exe, _ = resolve_ffmpeg_binaries(ffmpeg_path)
    ffmpeg_dir = str(Path(ffmpeg_exe).parent)

    opts: dict = {
        "format": "bestaudio/best",
        "outtmpl": str(work_dir / "source.%(ext)s"),
        "writethumbnail": True,
        "noplaylist": True,
        "quiet": True,
        "no_warnings": True,
        "noprogress": True,
        "socket_timeout": 20,
        "retries": 3,
        "fragment_retries": 3,
        "cachedir": _resolve_yt_dlp_cachedir(),
        "ffmpeg_location": ffmpeg_dir,
        "http_headers": {
            "User-Agent": (
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
                "AppleWebKit/537.36 (KHTML, like Gecko) "
                "Chrome/131.0.0.0 Safari/537.36"
            ),
            "Referer": "https://www.bilibili.com/",
        },
    }

    if bilibili_cfg.cookies_file:
        cookie_path = Path(bilibili_cfg.cookies_file)
        if cookie_path.is_file():
            opts["cookiefile"] = str(cookie_path)
        else:
            logger.warning("配置的 B 站 cookies_file 不存在，将忽略: %s", cookie_path)
    elif bilibili_cfg.cookies_from_browser:
        opts["cookiesfrombrowser"] = (bilibili_cfg.cookies_from_browser.strip(),)

    if progress_hook is not None:
        opts["progress_hooks"] = [progress_hook]

    return opts


def acquire_from_url(
    url: str,
    work_dir: Path,
    bilibili_cfg: BilibiliConfig,
    *,
    title_override: str = "",
    artist_override: str = "",
    cover_override: str = "",
    ffmpeg_path: str = "",
    on_progress: Callable[[float, str], None] | None = None,
) -> AcquiredMedia:
    """使用 yt-dlp 从 B 站（或其它支持的视频站点）下载最高音质音轨与封面。"""
    import yt_dlp

    work_dir.mkdir(parents=True, exist_ok=True)

    def _hook(d: dict) -> None:
        if on_progress is None:
            return
        if d.get("status") == "downloading":
            total = d.get("total_bytes") or d.get("total_bytes_estimate") or 0
            downloaded = d.get("downloaded_bytes") or 0
            ratio = (downloaded / total) if total > 0 else 0.0
            on_progress(min(ratio, 0.99), "正在下载音频流...")
        elif d.get("status") == "finished":
            on_progress(1.0, "音频流下载完成")

    opts = build_yt_dlp_options(work_dir, bilibili_cfg, ffmpeg_path=ffmpeg_path, progress_hook=_hook)
    info = _extract_info_with_proxy_fallback(yt_dlp, url, opts, download=True)

    if not info:
        raise RuntimeError(f"yt-dlp 未能解析该链接: {url}")

    # 查找下载的音频文件（排除封面图）
    thumb_exts = {".jpg", ".jpeg", ".png", ".webp"}
    audio_candidates = [
        p for p in sorted(work_dir.glob("source.*")) if p.suffix.lower() not in thumb_exts
    ]
    if not audio_candidates:
        raise FileNotFoundError(f"未在 {work_dir} 中找到 yt-dlp 下载的音频文件。")
    audio_path = audio_candidates[0]

    # 处理封面图
    cover_dst = work_dir / "cover.jpg"
    cover_path: Path | None = None
    if cover_override and Path(cover_override).is_file():
        cover_path = _normalize_cover_image(Path(cover_override), cover_dst)
    else:
        thumb_candidates = [
            p for p in sorted(work_dir.glob("source.*")) if p.suffix.lower() in thumb_exts
        ]
        if thumb_candidates:
            try:
                cover_path = _normalize_cover_image(thumb_candidates[0], cover_dst)
            except Exception as exc:
                logger.warning("封面转换失败，将使用默认占位图: %s", exc)
                cover_path = _create_placeholder_cover(cover_dst)
        else:
            cover_path = _create_placeholder_cover(cover_dst)

    audio_info = probe_audio_info(audio_path, ffmpeg_path=ffmpeg_path)
    title = title_override.strip() or str(info.get("title") or "Untitled").strip()
    artist = (
        artist_override.strip()
        or str(info.get("artist") or info.get("uploader") or "Unknown Artist").strip()
    )

    description = str(info.get("description") or "")
    subtitles: dict[str, list[dict]] = {}
    for sub_key in ("subtitles", "automatic_captions"):
        raw_subs = info.get(sub_key)
        if isinstance(raw_subs, dict):
            for lang, tracks in raw_subs.items():
                if not isinstance(tracks, list):
                    continue
                bucket = subtitles.setdefault(str(lang), [])
                for track in tracks:
                    if isinstance(track, dict) and (track.get("url") or track.get("data")):
                        bucket.append(
                            {
                                "url": str(track.get("url") or ""),
                                "ext": str(track.get("ext") or ""),
                                "data": str(track.get("data") or ""),
                                "name": str(track.get("name") or ""),
                            }
                        )

    return AcquiredMedia(
        audio_path=audio_path,
        cover_path=cover_path,
        title=title,
        artist=artist,
        duration_ms=audio_info["duration_ms"],
        source_url=url,
        description=description,
        subtitles=subtitles,
    )


def acquire_from_local_file(
    local_audio_path: str | Path,
    work_dir: Path,
    *,
    title_override: str = "",
    artist_override: str = "",
    cover_override: str = "",
    ffmpeg_path: str = "",
) -> AcquiredMedia:
    """导入本地音频文件（MP3/FLAC/WAV/M4A 等），准备标准封面并探测时长。"""
    src = Path(local_audio_path)
    if not src.is_file():
        raise FileNotFoundError(f"本地音频文件不存在: {src}")
    if src.suffix.lower() not in SUPPORTED_LOCAL_EXTENSIONS:
        raise ValueError(
            f"不支持的音频格式 '{src.suffix}'，支持格式: {sorted(SUPPORTED_LOCAL_EXTENSIONS)}"
        )

    work_dir.mkdir(parents=True, exist_ok=True)
    dst_audio = work_dir / f"source{src.suffix.lower()}"
    shutil.copy2(src, dst_audio)

    cover_dst = work_dir / "cover.jpg"
    if cover_override and Path(cover_override).is_file():
        cover_path = _normalize_cover_image(Path(cover_override), cover_dst)
    else:
        cover_path = _create_placeholder_cover(cover_dst)

    audio_info = probe_audio_info(dst_audio, ffmpeg_path=ffmpeg_path)
    title = title_override.strip() or src.stem
    artist = artist_override.strip() or "Unknown Artist"

    return AcquiredMedia(
        audio_path=dst_audio,
        cover_path=cover_path,
        title=title,
        artist=artist,
        duration_ms=audio_info["duration_ms"],
        source_url="",
    )


def _apply_bilibili_cookie_options(opts: dict[str, Any], bilibili_cfg: BilibiliConfig) -> None:
    """为 yt-dlp 参数注入 B 站 Cookie 配置（支持文件或浏览器提取）。"""
    if bilibili_cfg.cookies_file:
        cookie_path = Path(bilibili_cfg.cookies_file)
        if cookie_path.is_file():
            opts["cookiefile"] = str(cookie_path)
        else:
            logger.warning("配置的 B 站 cookies_file 不存在，将忽略: %s", cookie_path)
    elif bilibili_cfg.cookies_from_browser:
        opts["cookiesfrombrowser"] = (bilibili_cfg.cookies_from_browser.strip(),)


def inspect_media_from_url(
    url: str,
    bilibili_cfg: BilibiliConfig,
) -> dict[str, Any]:
    """只读探测在线链接元数据（使用 yt-dlp extract_info(download=False)，绝不下载音视频）。"""
    import yt_dlp

    cleaned_url = url.strip()
    if not cleaned_url:
        raise ValueError("在线链接不能为空。")

    opts: dict[str, Any] = {
        "noplaylist": True,
        "quiet": True,
        "no_warnings": True,
        "noprogress": True,
        "skip_download": True,
        "socket_timeout": 20,
        "retries": 3,
        "fragment_retries": 3,
        "cachedir": _resolve_yt_dlp_cachedir(),
        "http_headers": {
            "User-Agent": (
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
                "AppleWebKit/537.36 (KHTML, like Gecko) "
                "Chrome/131.0.0.0 Safari/537.36"
            ),
            "Referer": "https://www.bilibili.com/",
        },
    }
    _apply_bilibili_cookie_options(opts, bilibili_cfg)

    info = _extract_info_with_proxy_fallback(yt_dlp, cleaned_url, opts, download=False)

    if not isinstance(info, dict) or not info:
        raise RuntimeError(f"yt-dlp 未能解析该链接的元数据: {cleaned_url}")

    raw_dur = info.get("duration")
    duration_sec: float | None = None
    if isinstance(raw_dur, (int, float)) and raw_dur > 0:
        duration_sec = round(float(raw_dur), 3)

    title = str(info.get("title") or "").strip()
    artist = str(
        info.get("artist") or info.get("creator") or info.get("uploader") or ""
    ).strip()
    thumbnail_url = str(info.get("thumbnail") or "").strip()

    return {
        "title": title,
        "artist": artist,
        "duration_sec": duration_sec,
        "source_type": "url",
        "thumbnail_url": thumbnail_url,
    }


def inspect_media_from_local_file(
    local_audio_path: str | Path,
    *,
    ffmpeg_path: str = "",
) -> dict[str, Any]:
    """只读探测本地音频文件的标题与时长（复用 ffprobe，不拷贝或写入文件）。"""
    src = Path(local_audio_path)
    if not src.is_file():
        raise FileNotFoundError(f"本地音频文件不存在: {src}")
    if src.suffix.lower() not in SUPPORTED_LOCAL_EXTENSIONS:
        raise ValueError(
            f"不支持的音频格式 '{src.suffix}'，支持格式: {sorted(SUPPORTED_LOCAL_EXTENSIONS)}"
        )

    audio_info = probe_audio_info(src, ffmpeg_path=ffmpeg_path)
    dur_ms = int(audio_info.get("duration_ms") or 0)
    duration_sec = round(dur_ms / 1000.0, 3) if dur_ms > 0 else None

    return {
        "title": src.stem,
        "artist": "",
        "duration_sec": duration_sec,
        "source_type": "local_audio",
        "thumbnail_url": "",
    }
