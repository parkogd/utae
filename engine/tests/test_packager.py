"""测试 Step 6 只读歌曲包组装、library_index 原子更新与 .utae ZIP 导出/导入往返。"""

from __future__ import annotations

import json
from pathlib import Path

from core.models import LibraryIndex, LineItem, SongData, SongMeta, VocabItem
from core.packager import export_utae, generate_song_id, import_utae, package_song


def test_package_song_and_utae_roundtrip(tmp_path: Path) -> None:
    data_dir = tmp_path / "Utae_Data"
    staging = tmp_path / "staging"
    staging.mkdir()

    vocals = staging / "vocals.opus"
    inst = staging / "instrumental.opus"
    cover = staging / "cover.jpg"
    tts_dir = staging / "tts"
    tts_dir.mkdir()

    vocals.write_bytes(b"OggS-fake-vocals")
    inst.write_bytes(b"OggS-fake-inst")
    cover.write_bytes(b"\xff\xd8\xff\xe0fake-jpg")
    (tts_dir / "v_001.opus").write_bytes(b"OggS-v1")
    (tts_dir / "l_001.opus").write_bytes(b"OggS-l1")

    song_id = generate_song_id(data_dir)
    song_data = SongData(
        song_id=song_id,
        meta=SongMeta(title="夜に駆ける", artist="YOASOBI", duration_ms=12000),
        lines=[LineItem(id="l_001", start_ms=0, end_ms=3000, original="沈むように", tts_file="tts/l_001.opus")],
        vocab={"v_001": VocabItem(lemma="沈む", reading="しずむ", tts_file="tts/v_001.opus")},
    )

    song_dir = package_song(
        data_dir=data_dir,
        song_data=song_data,
        vocals_opus=vocals,
        instrumental_opus=inst,
        cover_jpg=cover,
        tts_dir=tts_dir,
    )

    # 校验目录结构严格符合 SPEC 3.1，无原曲冗余文件
    assert (song_dir / "vocals.opus").is_file()
    assert (song_dir / "instrumental.opus").is_file()
    assert (song_dir / "cover.jpg").is_file()
    assert (song_dir / "song_data.json").is_file()
    assert (song_dir / "tts" / "v_001.opus").is_file()
    assert (song_dir / "tts" / "l_001.opus").is_file()
    assert not any(song_dir.glob("source.*"))

    # 校验 library_index.json
    index_path = data_dir / "library_index.json"
    idx = LibraryIndex.model_validate_json(index_path.read_text(encoding="utf-8"))
    assert len(idx.songs) == 1
    assert idx.songs[0].song_id == song_id
    assert idx.songs[0].vocab_count == 1

    # 校验同日第二首歌 ID 递增
    next_id = generate_song_id(data_dir)
    assert next_id.endswith("_002")

    # 校验 .utae 单文件导出再导入至全新数据目录
    utae_file = tmp_path / f"{song_id}.utae"
    export_utae(song_dir, utae_file)
    assert utae_file.is_file()

    android_data_dir = tmp_path / "Android_Utae_Data"
    imported = import_utae(utae_file, android_data_dir)
    assert imported.song_id == song_id
    assert (android_data_dir / "songs" / song_id / "vocals.opus").is_file()
    assert (android_data_dir / "songs" / song_id / "tts" / "v_001.opus").is_file()
    android_idx = json.loads((android_data_dir / "library_index.json").read_text(encoding="utf-8"))
    assert android_idx["songs"][0]["song_id"] == song_id
