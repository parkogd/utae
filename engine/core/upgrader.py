"""无损升级与重对轴能力：--upgrade-audio / --upgrade-analysis / --realign <song_id>。

严守动静分离红线：
- 仅更新 {data_dir}/songs/{song_id}/ 与 library_index.json；
- 绝不修改、覆盖或删除 {data_dir}/user_data/notes/{song_id}.json！
"""

from __future__ import annotations

import asyncio
import logging
import os
import shutil
import tempfile
from pathlib import Path

from core.aligner import (
    AlignedLineDraft,
    AlignmentBackend,
    align_lines,
    align_tokens_for_line,
    create_alignment_backend,
    detect_lyrics_duration_mismatch,
    detect_lyrics_whisper_language,
    infer_alignment_quality,
)
from core.audio_utils import probe_audio_info
from core.llm_analyzer import AnalysisBackend, CloudLLMAnalyzer
from core.local_llm_analyzer import LocalLLMAnalyzer
from core.local_nlp_analyzer import LocalNLPAnalyzer
from core.lyrics_fetcher import RawLyricLine, TimedWord
from core.models import EngineConfig, LineItem, SongData, VocabItem
from core.packager import package_song, update_library_index
from core.progress import ProgressReporter
from core.separator import SeparationBackend, create_separation_backend
from core.tts_generator import (
    assign_token_tts_ids,
    generate_tts_assets,
    sync_tts_file_fields,
    token_tts_key,
)

logger = logging.getLogger(__name__)


def _create_analysis_backend(config: EngineConfig, data_dir: Path) -> AnalysisBackend:
    if config.analysis_profile == "local_nlp":
        return LocalNLPAnalyzer(config.local_nlp, data_dir=data_dir)
    if config.analysis_profile == "local_llm":
        return LocalLLMAnalyzer(config.local_llm, data_dir=data_dir)
    return CloudLLMAnalyzer(config.deepseek)


async def upgrade_song_audio(
    song_id: str,
    *,
    data_dir: Path,
    config: EngineConfig,
    source_audio_override: str = "",
    separator: SeparationBackend | None = None,
    aligner: AlignmentBackend | None = None,
    reporter: ProgressReporter | None = None,
) -> Path:
    """将单轨歌曲包无损升级为双轨精准对齐（复用原有翻译/词典/封面/TTS，绝不触碰 user_notes）。"""
    song_dir = data_dir / "songs" / song_id
    song_json_path = song_dir / "song_data.json"
    if not song_json_path.is_file():
        raise FileNotFoundError(f"未找到指定歌曲包: {song_dir}")

    if config.audio_profile == "lite_single":
        raise ValueError("升级音频需要双轨档位，请通过 --audio-profile 指定 local_cuda / local_directml / local_cpu / cloud_full。")

    song_data = SongData.model_validate_json(song_json_path.read_text(encoding="utf-8"))

    # 确定升级源音频：优先使用显式传入的高质量音频，其次使用单轨 original.opus
    if source_audio_override.strip():
        src_audio = Path(source_audio_override.strip())
    elif (song_dir / "original.opus").is_file():
        src_audio = song_dir / "original.opus"
    else:
        raise FileNotFoundError(
            f"歌曲 {song_id} 缺少 original.opus（可能已是双轨包）。如需基于新音频重分轨，请传入 --audio <音频路径>。"
        )
    if not src_audio.is_file():
        raise FileNotFoundError(f"指定的升级源音频不存在: {src_audio}")

    owns_sep = separator is None
    owns_align = aligner is None
    sep_backend = separator or create_separation_backend(
        config,
        data_dir=data_dir,
        use_cn_mirror=config.use_cn_mirror,
    )
    align_backend = aligner or create_alignment_backend(
        config,
        data_dir=data_dir,
        use_cn_mirror=config.use_cn_mirror,
    )

    tmp_root = Path(tempfile.mkdtemp(prefix=f"utae_upgrade_audio_{song_id}_"))
    try:
        if reporter:
            reporter.emit("upgrade_audio", "separating", 0.15, f"正在升级 {song_id} 为双轨人声/伴奏分离...")

        sep_res = await asyncio.to_thread(
            sep_backend.separate,
            src_audio,
            tmp_root / "stems",
            on_progress=(
                (lambda r, m: reporter.emit("upgrade_audio", "separating", 0.15 + 0.45 * r, m))
                if reporter
                else None
            ),
        )
        if sep_res.audio_mode != "dual" or not sep_res.vocals_opus or not sep_res.instrumental_opus:
            raise RuntimeError("音频升级未产出双轨 vocals.opus 与 instrumental.opus。")

        # 显存串行：分离后立即卸载分离器再跑对齐
        if owns_sep and sep_backend.uses_gpu_vram:
            sep_backend.unload()

        if reporter:
            reporter.emit("upgrade_audio", "aligning", 0.62, "正在使用 Whisper 重新精准对齐时间轴...")

        # 将既有歌词转为 RawLyricLine：若原先是估算占位轴，则作为无轴重新对齐；否则保留原时间戳做偏移精校
        was_estimated = song_data.meta.alignment_quality == "unaligned_estimate"
        raw_lines = [
            RawLyricLine(
                text=ln.original,
                start_ms=None if was_estimated else ln.start_ms,
                end_ms=None if was_estimated else ln.end_ms,
                translation=ln.translation_natural,
            )
            for ln in song_data.lines
        ]
        whisper_lang = detect_lyrics_whisper_language(raw_lines) if raw_lines else "ja"
        whisper_words = await asyncio.to_thread(
            align_backend.transcribe_vocals,
            sep_res.vocals_opus,
            language=whisper_lang,
            on_progress=(
                (lambda r, m: reporter.emit("upgrade_audio", "aligning", 0.62 + 0.25 * r, m))
                if reporter
                else None
            ),
        )

        duration_ms = sep_res.duration_ms or song_data.meta.duration_ms
        drafts, _ = align_lines(raw_lines, whisper_words, duration_ms)

        for draft, line_item in zip(drafts, song_data.lines):
            line_item.start_ms = draft.start_ms
            line_item.end_ms = draft.end_ms
            align_tokens_for_line(draft, line_item.tokens, whisper_words)

        song_data.meta.duration_ms = duration_ms
        song_data.meta.audio_mode = "dual"
        song_data.meta.audio_profile = config.audio_profile
        song_data.meta.alignment_quality = infer_alignment_quality(
            raw_lines,
            whisper_words,
            line_count=len(drafts),
        )
        duration_check = detect_lyrics_duration_mismatch(drafts, duration_ms)
        song_data.meta.lyrics_duration_mismatch = duration_check.lyrics_duration_mismatch
        song_data.meta.lyrics_span_ms = duration_check.lyrics_span_ms

        # 复用原有封面与 TTS 资产（复制到临时目录，避免 package_song 替换 target_dir 时丢失）
        preserved_cover: Path | None = None
        if (song_dir / "cover.jpg").is_file():
            preserved_cover = tmp_root / "cover.jpg"
            shutil.copy2(song_dir / "cover.jpg", preserved_cover)

        preserved_tts = tmp_root / "tts"
        preserved_tts.mkdir(parents=True, exist_ok=True)
        if (song_dir / "tts").is_dir():
            for opus_f in (song_dir / "tts").glob("*.opus"):
                shutil.copy2(opus_f, preserved_tts / opus_f.name)
        sync_tts_file_fields(song_data.lines, song_data.vocab, preserved_tts)

        if reporter:
            reporter.emit("upgrade_audio", "packaging", 0.92, "正在原子替换双轨歌曲包并更新索引...")

        new_dir = await asyncio.to_thread(
            package_song,
            data_dir=data_dir,
            song_data=song_data,
            vocals_opus=sep_res.vocals_opus,
            instrumental_opus=sep_res.instrumental_opus,
            cover_jpg=preserved_cover,
            tts_dir=preserved_tts,
        )

        if reporter:
            reporter.emit(
                "upgrade_audio",
                "completed",
                1.0,
                f"音频无损升级完成：{song_id} 已升级为双轨 ({config.audio_profile})",
                song_id=song_id,
                notes_may_be_stale=True,
            )
        return new_dir
    finally:
        if owns_sep:
            sep_backend.unload()
        if owns_align:
            align_backend.unload()
        shutil.rmtree(tmp_root, ignore_errors=True)


def collect_reusable_tts(
    old_tts_dir: Path,
    *,
    old_lines: list[LineItem],
    old_vocab: dict[str, VocabItem],
    new_lines: list[LineItem],
    new_vocab: dict[str, VocabItem],
    dest_dir: Path,
) -> dict[str, int]:
    """把旧歌曲包中仍然有效的 TTS 复制到 dest_dir，返回复用统计。

    - 句子音频 l_*.opus：仅当新旧同 id 句子的 original 文本完全一致才复用；
    - 词条音频 v_*.opus：按 (lemma, reading) 显式映射到新词条 id（旧 id 可能已变）；
    - 分词原词音频 t_*.opus：按 (surface, reading) 显式映射到新分词 id，
      不匹配或磁盘不存在则不复制，交由后续渲染补齐。
    """
    stats = {"lines": 0, "vocab": 0, "tokens": 0}
    if not old_tts_dir.is_dir():
        return stats

    dest_dir.mkdir(parents=True, exist_ok=True)

    old_line_text = {ln.id: ln.original.strip() for ln in old_lines}
    for ln in new_lines:
        if old_line_text.get(ln.id) != ln.original.strip():
            continue
        src = old_tts_dir / f"{ln.id}.opus"
        if src.is_file() and src.stat().st_size > 0:
            shutil.copy2(src, dest_dir / src.name)
            stats["lines"] += 1

    old_by_key: dict[tuple[str, str], Path] = {}
    for old_id, item in old_vocab.items():
        src = old_tts_dir / f"{old_id}.opus"
        if src.is_file() and src.stat().st_size > 0:
            old_by_key.setdefault((item.lemma.strip(), item.reading.strip()), src)

    for new_id, item in new_vocab.items():
        src = old_by_key.get((item.lemma.strip(), item.reading.strip()))
        if src is not None:
            shutil.copy2(src, dest_dir / f"{new_id}.opus")
            stats["vocab"] += 1

    old_token_by_key: dict[tuple[str, str], Path] = {}
    for ln in old_lines:
        for tok in ln.tokens:
            if not tok.tts_file.strip():
                continue
            src = old_tts_dir / Path(tok.tts_file.strip()).name
            if src.is_file() and src.stat().st_size > 0:
                old_token_by_key.setdefault(token_tts_key(tok), src)

    new_token_ids = assign_token_tts_ids(new_lines)
    for key, new_tid in new_token_ids.items():
        src = old_token_by_key.get(key)
        if src is not None:
            shutil.copy2(src, dest_dir / f"{new_tid}.opus")
            stats["tokens"] += 1
    return stats


async def upgrade_song_analysis(
    song_id: str,
    *,
    data_dir: Path,
    config: EngineConfig,
    analyzer: AnalysisBackend | None = None,
    reporter: ProgressReporter | None = None,
) -> Path:
    """将已有歌曲无损升级为新的歌词解析档位（如 local_nlp -> cloud_llm / local_llm），复用全部音轨与时间轴。"""
    song_dir = data_dir / "songs" / song_id
    song_json_path = song_dir / "song_data.json"
    if not song_json_path.is_file():
        raise FileNotFoundError(f"未找到指定歌曲包: {song_dir}")

    song_data = SongData.model_validate_json(song_json_path.read_text(encoding="utf-8"))
    owns_analyzer = analyzer is None
    backend = analyzer or _create_analysis_backend(config, data_dir)

    tmp_root = Path(tempfile.mkdtemp(prefix=f"utae_upgrade_analysis_{song_id}_"))
    try:
        if reporter:
            reporter.emit(
                "upgrade_analysis",
                "analyzing",
                0.15,
                f"正在使用 {config.analysis_profile} 无损升级 {song_id} 的歌词翻译与语境词典...",
            )

        drafts = []
        for ln in song_data.lines:
            raw_yrc = [
                TimedWord(
                    text=tok.surface,
                    start_ms=tok.start_ms,
                    end_ms=tok.end_ms,
                )
                for tok in ln.tokens
                if tok.surface.strip() and 0 <= tok.start_ms <= tok.end_ms
            ]
            preserved_yrc = raw_yrc if any(w.end_ms > w.start_ms for w in raw_yrc) else []
            drafts.append(
                AlignedLineDraft(
                    id=ln.id,
                    start_ms=ln.start_ms,
                    end_ms=ln.end_ms,
                    original=ln.original,
                    reference_translation=ln.translation_natural,
                    yrc_words=preserved_yrc,
                )
            )

        new_lines, new_vocab = await backend.analyze(
            drafts,
            song_title=song_data.meta.title,
            song_artist=song_data.meta.artist,
            on_progress=(
                (lambda r, m: reporter.emit("upgrade_analysis", "analyzing", 0.15 + 0.55 * r, m))
                if reporter
                else None
            ),
        )

        # 在原有句时间窗内重新投影逐词时间戳
        for draft, line_item in zip(drafts, new_lines):
            align_tokens_for_line(draft, line_item.tokens, [])

        # 复用已有 TTS：仅复用「原文未变的句子」与「(lemma, reading) 完全匹配的词条」，
        # 其余一律重新渲染；残留的无效旧文件不会进入新歌曲包（避免 v_xxx 词条发音串台）
        tts_dir = tmp_root / "tts"
        tts_dir.mkdir(parents=True, exist_ok=True)
        reused = collect_reusable_tts(
            song_dir / "tts",
            old_lines=song_data.lines,
            old_vocab=song_data.vocab,
            new_lines=new_lines,
            new_vocab=new_vocab,
            dest_dir=tts_dir,
        )
        logger.info(
            "升级复用 TTS: 句子 %d 条、词条 %d 条、分词 %d 条",
            reused["lines"],
            reused["vocab"],
            reused["tokens"],
        )

        if config.tts.enabled:
            await generate_tts_assets(
                new_lines,
                new_vocab,
                tts_dir,
                config.tts,
                data_dir=data_dir,
                ffmpeg_path=config.ffmpeg_path,
                on_progress=(
                    (lambda r, m: reporter.emit("upgrade_analysis", "tts", 0.72 + 0.18 * r, m))
                    if reporter
                    else None
                ),
            )

        # 无论是否渲染，严格按磁盘实际存在的文件回写 tts_file（缺失置空串 ""）
        sync_tts_file_fields(new_lines, new_vocab, tts_dir)

        # 复制原有音轨与封面至暂存目录以原子写回
        vocals_copy: Path | None = None
        inst_copy: Path | None = None
        orig_copy: Path | None = None
        if song_data.meta.audio_mode == "single":
            orig_copy = tmp_root / "original.opus"
            shutil.copy2(song_dir / "original.opus", orig_copy)
        else:
            vocals_copy = tmp_root / "vocals.opus"
            inst_copy = tmp_root / "instrumental.opus"
            shutil.copy2(song_dir / "vocals.opus", vocals_copy)
            shutil.copy2(song_dir / "instrumental.opus", inst_copy)

        cover_copy: Path | None = None
        if (song_dir / "cover.jpg").is_file():
            cover_copy = tmp_root / "cover.jpg"
            shutil.copy2(song_dir / "cover.jpg", cover_copy)

        song_data.lines = new_lines
        song_data.vocab = new_vocab
        song_data.meta.analysis_profile = config.analysis_profile

        if reporter:
            reporter.emit("upgrade_analysis", "packaging", 0.92, "正在原子更新歌曲解析数据与曲库索引...")

        new_dir = await asyncio.to_thread(
            package_song,
            data_dir=data_dir,
            song_data=song_data,
            vocals_opus=vocals_copy,
            instrumental_opus=inst_copy,
            original_opus=orig_copy,
            cover_jpg=cover_copy,
            tts_dir=tts_dir,
        )

        if reporter:
            reporter.emit(
                "upgrade_analysis",
                "completed",
                1.0,
                f"歌词解析无损升级完成：{song_id} 已升级为 {config.analysis_profile}",
                song_id=song_id,
                notes_may_be_stale=True,
            )
        return new_dir
    finally:
        if owns_analyzer:
            backend.unload()
        shutil.rmtree(tmp_root, ignore_errors=True)


async def realign_song(
    song_id: str,
    *,
    data_dir: Path,
    config: EngineConfig,
    aligner: AlignmentBackend | None = None,
    reporter: ProgressReporter | None = None,
) -> Path:
    """无损极速重新对轴：复用现有音轨与解析资产，仅重跑 Whisper 对齐并原位原子回写 song_data.json。"""
    song_dir = data_dir / "songs" / song_id
    song_json_path = song_dir / "song_data.json"
    if not song_json_path.is_file():
        raise FileNotFoundError(f"未找到指定歌曲包: {song_dir}")

    if aligner is None and config.audio_profile == "lite_single":
        raise RuntimeError(
            "当前音频档位为 lite_single（未启用语音识别对齐后端），无法执行重新对轴。"
            "请先在设置中切回 local_cuda / local_directml / local_cpu / cloud_full 档位后再试。"
        )

    song_data = SongData.model_validate_json(song_json_path.read_text(encoding="utf-8"))

    vocals_path = song_dir / "vocals.opus"
    original_path = song_dir / "original.opus"
    is_single_fallback = False
    if vocals_path.is_file():
        target_audio = vocals_path
    elif original_path.is_file():
        target_audio = original_path
        is_single_fallback = True
    else:
        raise FileNotFoundError(
            f"歌曲 {song_id} 缺少可用音轨（未找到 vocals.opus 或 original.opus）。"
        )

    duration_ms = song_data.meta.duration_ms
    try:
        audio_info = await asyncio.to_thread(
            probe_audio_info,
            target_audio,
            config.ffmpeg_path,
        )
        probed_ms = int(audio_info.get("duration_ms") or 0)
        if probed_ms > 0:
            duration_ms = probed_ms
    except Exception:  # noqa: BLE001
        logger.debug("探测音轨时长失败，回退使用 song_data.meta.duration_ms=%d", duration_ms)

    owns_align = aligner is None
    align_backend = aligner or create_alignment_backend(
        config,
        data_dir=data_dir,
        use_cn_mirror=config.use_cn_mirror,
    )

    try:
        if reporter:
            start_msg = (
                f"正在基于单轨原曲 original.opus 对 {song_id} 重新执行 Whisper 语音对齐..."
                if is_single_fallback
                else f"正在基于纯人声轨 vocals.opus 对 {song_id} 重新执行 Whisper 语音对齐..."
            )
            reporter.emit("realign", "aligning", 0.10, start_msg)

        was_estimated = song_data.meta.alignment_quality == "unaligned_estimate"
        raw_lines = [
            RawLyricLine(
                text=ln.original,
                start_ms=None if was_estimated else ln.start_ms,
                end_ms=None if was_estimated else ln.end_ms,
                translation=ln.translation_natural,
            )
            for ln in song_data.lines
        ]
        whisper_lang = detect_lyrics_whisper_language(raw_lines) if raw_lines else "ja"
        whisper_words = await asyncio.to_thread(
            align_backend.transcribe_vocals,
            target_audio,
            language=whisper_lang,
            on_progress=(
                (lambda r, m: reporter.emit("realign", "aligning", 0.15 + 0.65 * r, m))
                if reporter
                else None
            ),
        )

        if not whisper_words:
            raise RuntimeError(
                "Whisper 未识别到有效人声词，已中止重对轴以保留原有时间轴（未覆盖 song_data.json）。"
            )

        drafts, offset_ms = align_lines(raw_lines, whisper_words, duration_ms=duration_ms)
        if len(drafts) != len(song_data.lines):
            raise RuntimeError(
                f"重对轴句数异常（预期 {len(song_data.lines)} 句，实际 {len(drafts)} 句），已中止以避免破坏原数据。"
            )

        for draft, line_item in zip(drafts, song_data.lines):
            line_item.start_ms = draft.start_ms
            line_item.end_ms = draft.end_ms
            align_tokens_for_line(draft, line_item.tokens, whisper_words)

        song_data.meta.duration_ms = duration_ms
        song_data.meta.alignment_quality = infer_alignment_quality(
            raw_lines,
            whisper_words,
            line_count=len(song_data.lines),
        )
        duration_check = detect_lyrics_duration_mismatch(drafts, duration_ms)
        song_data.meta.lyrics_duration_mismatch = duration_check.lyrics_duration_mismatch
        song_data.meta.lyrics_span_ms = duration_check.lyrics_span_ms

        if reporter:
            reporter.emit("realign", "packaging", 0.90, "正在原子更新歌曲时间轴与曲库索引...")

        tmp_json = song_dir / "song_data.json.tmp"
        tmp_json.write_text(song_data.model_dump_json(indent=2) + "\n", encoding="utf-8")
        os.replace(tmp_json, song_json_path)
        await asyncio.to_thread(update_library_index, data_dir, song_data)

        if reporter:
            reporter.emit(
                "realign",
                "completed",
                1.0,
                (
                    f"重新对轴完成：{song_id}（质量：{song_data.meta.alignment_quality}，"
                    f"Whisper 词数：{len(whisper_words)}，全局偏移修正：{offset_ms:+d}ms，"
                    f"共 {len(song_data.lines)} 句）"
                ),
                song_id=song_id,
                notes_may_be_stale=True,
            )
        return song_dir
    finally:
        if owns_align:
            align_backend.unload()
