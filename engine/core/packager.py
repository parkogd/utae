"""Step 6: 组装只读歌曲包 songs/{song_id}/、原子更新 library_index.json、导出/解包 .utae (ZIP)。

严格遵守 SPEC 3.1 与 GEMINI.md 红线：
- 双轨模式 (audio_mode="dual")：仅写入 vocals.opus 与 instrumental.opus，严禁写入 original.opus。
- 单轨模式 (audio_mode="single")：仅写入 original.opus，严禁写入 vocals.opus / instrumental.opus。
- 绝不污染 user_data/。
"""

from __future__ import annotations

import json
import os
import re
import shutil
import zipfile
from datetime import datetime, timezone
from pathlib import Path

from core.models import LibraryIndex, LibraryIndexEntry, SongData

_SAFE_ID_RE = re.compile(r"[^a-zA-Z0-9_-]+")


def _utc_now_iso() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def generate_song_id(data_dir: Path, custom_id: str = "") -> str:
    """生成唯一 song_id（默认格式：song_YYYYMMDD_NNN，对齐 SPEC 3.2）。"""
    songs_root = data_dir / "songs"
    if custom_id.strip():
        cleaned = _SAFE_ID_RE.sub("_", custom_id.strip()).strip("_")
        if cleaned:
            return cleaned

    date_str = datetime.now(timezone.utc).strftime("%Y%m%d")
    prefix = f"song_{date_str}_"
    existing_nums: list[int] = []
    if songs_root.is_dir():
        for child in songs_root.iterdir():
            if child.is_dir() and child.name.startswith(prefix):
                suffix = child.name[len(prefix) :]
                if suffix.isdigit():
                    existing_nums.append(int(suffix))
    next_num = (max(existing_nums) + 1) if existing_nums else 1
    return f"{prefix}{next_num:03d}"


def _atomic_write_text(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_suffix(path.suffix + ".tmp")
    tmp_path.write_text(content, encoding="utf-8")
    os.replace(tmp_path, path)


def update_library_index(data_dir: Path, song_data: SongData) -> Path:
    """原子更新 {data_dir}/library_index.json（按 song_id 去重覆盖，最新排前）。"""
    index_path = data_dir / "library_index.json"
    if index_path.is_file():
        try:
            index = LibraryIndex.model_validate_json(index_path.read_text(encoding="utf-8"))
        except Exception:
            index = LibraryIndex()
    else:
        index = LibraryIndex()

    entry = LibraryIndexEntry(
        song_id=song_data.song_id,
        title=song_data.meta.title,
        artist=song_data.meta.artist,
        duration_ms=song_data.meta.duration_ms,
        source_url=song_data.meta.source_url,
        cover_file="cover.jpg",
        created_at=song_data.meta.created_at,
        line_count=len(song_data.lines),
        vocab_count=len(song_data.vocab),
        audio_mode=song_data.meta.audio_mode,
        analysis_profile=song_data.meta.analysis_profile,
        alignment_quality=song_data.meta.alignment_quality,
    )

    index.songs = [s for s in index.songs if s.song_id != song_data.song_id]
    index.songs.insert(0, entry)
    index.updated_at = _utc_now_iso()

    _atomic_write_text(
        index_path,
        json.dumps(index.model_dump(), ensure_ascii=False, indent=2) + "\n",
    )
    return index_path


def package_song(
    *,
    data_dir: Path,
    song_data: SongData,
    vocals_opus: Path | None = None,
    instrumental_opus: Path | None = None,
    original_opus: Path | None = None,
    cover_jpg: Path | None = None,
    tts_dir: Path | None = None,
) -> Path:
    """组装只读歌曲包 {data_dir}/songs/{song_id}/ 并更新总索引。"""
    songs_root = data_dir / "songs"
    songs_root.mkdir(parents=True, exist_ok=True)
    # 同时确保 user_data/notes 目录存在，保持 SPEC 3.1 完整目录规范
    (data_dir / "user_data" / "notes").mkdir(parents=True, exist_ok=True)

    audio_mode = song_data.meta.audio_mode
    if audio_mode == "single":
        if not original_opus or not original_opus.is_file():
            raise ValueError("单轨模式 (audio_mode='single') 必须提供有效的 original_opus 文件。")
    else:
        if not vocals_opus or not vocals_opus.is_file() or not instrumental_opus or not instrumental_opus.is_file():
            raise ValueError("双轨模式 (audio_mode='dual') 必须同时提供 vocals_opus 与 instrumental_opus 文件。")

    target_dir = songs_root / song_data.song_id
    staging_dir = songs_root / f".staging_{song_data.song_id}"
    if staging_dir.exists():
        shutil.rmtree(staging_dir)
    staging_dir.mkdir(parents=True, exist_ok=True)

    try:
        if audio_mode == "single":
            assert original_opus is not None
            shutil.copy2(original_opus, staging_dir / "original.opus")
        else:
            assert vocals_opus is not None and instrumental_opus is not None
            shutil.copy2(vocals_opus, staging_dir / "vocals.opus")
            shutil.copy2(instrumental_opus, staging_dir / "instrumental.opus")

        if cover_jpg and cover_jpg.is_file():
            shutil.copy2(cover_jpg, staging_dir / "cover.jpg")

        target_tts = staging_dir / "tts"
        target_tts.mkdir(parents=True, exist_ok=True)
        if tts_dir and tts_dir.is_dir():
            for opus_file in tts_dir.glob("*.opus"):
                shutil.copy2(opus_file, target_tts / opus_file.name)

        song_json_str = json.dumps(song_data.model_dump(), ensure_ascii=False, indent=2) + "\n"
        (staging_dir / "song_data.json").write_text(song_json_str, encoding="utf-8")

        if target_dir.exists():
            shutil.rmtree(target_dir)
        os.replace(staging_dir, target_dir)
    except Exception:
        if staging_dir.exists():
            shutil.rmtree(staging_dir, ignore_errors=True)
        raise

    update_library_index(data_dir, song_data)
    return target_dir


def export_utae(song_dir: str | Path, output_utae_path: str | Path) -> Path:
    """将 songs/{song_id}/ 打包导出为单文件 .utae (ZIP)，用于隔离网络兜底传输。"""
    src_dir = Path(song_dir)
    if not (src_dir / "song_data.json").is_file():
        raise FileNotFoundError(f"无效的歌曲包目录（缺少 song_data.json）: {src_dir}")

    out_path = Path(output_utae_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)

    with zipfile.ZipFile(out_path, "w", compression=zipfile.ZIP_STORED) as zf:
        for file_path in sorted(src_dir.rglob("*")):
            if file_path.is_file():
                rel = file_path.relative_to(src_dir).as_posix()
                zf.write(file_path, arcname=rel)
    return out_path


def import_utae(utae_path: str | Path, data_dir: str | Path) -> SongData:
    """校验并解包单文件 .utae (ZIP) 至 {data_dir}/songs/{song_id}/，并更新索引。"""
    zip_path = Path(utae_path)
    root_dir = Path(data_dir)
    if not zip_path.is_file():
        raise FileNotFoundError(f".utae 文件不存在: {zip_path}")

    with zipfile.ZipFile(zip_path, "r") as zf:
        names = set(zf.namelist())
        if "song_data.json" not in names:
            raise ValueError("无效的 .utae 包：缺少 song_data.json")

        song_data = SongData.model_validate_json(zf.read("song_data.json").decode("utf-8"))
        if song_data.meta.audio_mode == "single":
            if "original.opus" not in names:
                raise ValueError("无效的单轨 .utae 包：缺少 original.opus")
        else:
            if "vocals.opus" not in names or "instrumental.opus" not in names:
                raise ValueError("无效的 .utae 包：缺少 vocals.opus 或 instrumental.opus")

        songs_root = root_dir / "songs"
        songs_root.mkdir(parents=True, exist_ok=True)
        target_dir = songs_root / song_data.song_id
        staging_dir = songs_root / f".import_{song_data.song_id}"
        if staging_dir.exists():
            shutil.rmtree(staging_dir)
        staging_dir.mkdir(parents=True, exist_ok=True)

        try:
            staging_resolved = staging_dir.resolve()
            for member in zf.infolist():
                if member.is_dir():
                    continue
                dest = (staging_dir / member.filename).resolve()
                # 防止 Zip Slip 路径穿越
                if not str(dest).startswith(str(staging_resolved)):
                    raise ValueError(f"检测到不安全的压缩包路径: {member.filename}")
                dest.parent.mkdir(parents=True, exist_ok=True)
                with zf.open(member, "r") as src_f, open(dest, "wb") as dst_f:
                    shutil.copyfileobj(src_f, dst_f)

            if target_dir.exists():
                shutil.rmtree(target_dir)
            os.replace(staging_dir, target_dir)
        except Exception:
            if staging_dir.exists():
                shutil.rmtree(staging_dir, ignore_errors=True)
            raise

    update_library_index(root_dir, song_data)
    return song_data
