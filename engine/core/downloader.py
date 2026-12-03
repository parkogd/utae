"""Step 1: 音源获取模块（B 站 yt-dlp 抓取 + Cookie 防 412 / 本地音频导入 + 封面处理）。"""

from __future__ import annotations

import logging
import shutil
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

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
    with yt_dlp.YoutubeDL(opts) as ydl:
        info = ydl.extract_info(url, download=True)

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
