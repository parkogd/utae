"""Utae 电脑端制歌引擎 CLI 入口（SPEC 4.1）。

用法示例（推荐直接调用 venv 解释器，或使用 uv run --no-sync --frozen）：
1. 硬件体检与 5 套预设透明推荐：
   engine\\.venv\\Scripts\\python.exe engine\\main.py --probe --data-dir "E:\\utae\\Utae_Data"

2. 秒级配置与环境诊断：
   engine\\.venv\\Scripts\\python.exe engine\\main.py --check-config --data-dir "E:\\utae\\Utae_Data"

3. 清理外置模型缓存：
   engine\\.venv\\Scripts\\python.exe engine\\main.py --clean-models --data-dir "E:\\utae\\Utae_Data"

4. 批量队列 / 单曲制歌：
   engine\\.venv\\Scripts\\python.exe engine\\main.py --jobs jobs.json --data-dir "D:\\Utae_Data"
   engine\\.venv\\Scripts\\python.exe engine\\main.py --audio "song.mp3" --lyrics "lyrics.txt" --audio-profile lite_single --analysis-profile local_nlp --data-dir "E:\\utae\\Utae_Data"

5. 无损升级（复用资产、绝不触碰 user_notes）：
   engine\\.venv\\Scripts\\python.exe engine\\main.py --upgrade-audio song_20261202_001 --data-dir "E:\\utae\\Utae_Data"
   engine\\.venv\\Scripts\\python.exe engine\\main.py --upgrade-analysis song_20261202_001 --data-dir "E:\\utae\\Utae_Data"
"""

from __future__ import annotations

import argparse
import asyncio
import json
import logging
import os
import shutil
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, TextIO

_DLL_DIR_HANDLES: list[Any] = []


def _register_windows_runtime_dll_dirs() -> None:
    """在 Windows 上预先注册运行时 DLL 搜索目录，避免随包 CRT/依赖加载失败。"""
    if sys.platform != "win32" or not hasattr(os, "add_dll_directory"):
        return

    raw_candidates: list[Path] = []
    try:
        raw_candidates.append(Path(sys.executable).resolve().parent)
    except OSError:
        pass
    try:
        raw_candidates.append(Path(__file__).resolve().parent.parent)
    except OSError:
        pass

    seen: set[Path] = set()
    for directory in raw_candidates:
        if directory in seen:
            continue
        seen.add(directory)
        try:
            if directory.is_dir():
                _DLL_DIR_HANDLES.append(os.add_dll_directory(str(directory)))
        except OSError:
            pass


_register_windows_runtime_dll_dirs()

from core.aligner import (
    AlignmentBackend,
    VocalAligner,
    align_lines,
    align_tokens_for_line,
    create_alignment_backend,
    detect_lyrics_duration_mismatch,
    detect_lyrics_whisper_language,
    infer_alignment_quality,
)
from core.config import load_engine_config
from core.downloader import (
    acquire_from_local_file,
    acquire_from_url,
    inspect_media_from_local_file,
    inspect_media_from_url,
)
from core.llm_analyzer import AnalysisBackend, CloudLLMAnalyzer, analyze_lyrics_with_llm
from core.local_llm_analyzer import LocalLLMAnalyzer
from core.local_nlp_analyzer import LocalNLPAnalyzer
from core.lyrics_fetcher import LyricsMissingError, resolve_lyrics, search_lyrics_candidates
from core.model_cache import clean_model_cache, configure_model_cache
from core.models import EngineConfig, JobSpec, SongData, SongMeta
from core.packager import export_utae, generate_song_id, import_utae, package_song
from core.probe import check_config_and_env, probe_hardware_and_presets
from core.progress import ProgressReporter, setup_logging
from core.separator import DemucsSeparator, SeparationBackend, create_separation_backend
from core.tts_generator import generate_tts_assets, sync_tts_file_fields
from core.upgrader import realign_song, upgrade_song_analysis, upgrade_song_audio

logger = logging.getLogger(__name__)


def _build_separator(config: EngineConfig, data_dir: Path, audio_profile: str) -> SeparationBackend:
    if audio_profile == "local_cuda" and config.demucs.model_name != "bs_roformer":
        # 走模块级 DemucsSeparator 保持既有 monkeypatch 测试 100% 兼容
        return DemucsSeparator(
            config.demucs,
            ffmpeg_path=config.ffmpeg_path,
            force_cpu=False,
            use_cn_mirror=config.use_cn_mirror,
        )
    return create_separation_backend(
        config,
        data_dir=data_dir,
        audio_profile=audio_profile,
        use_cn_mirror=config.use_cn_mirror,
    )


def _build_aligner(
    config: EngineConfig,
    audio_profile: str,
    *,
    data_dir: Path | None = None,
) -> AlignmentBackend:
    if audio_profile == "local_cuda":
        # 走模块级 VocalAligner 保持既有 monkeypatch 测试 100% 兼容
        return VocalAligner(
            config.whisper,
            force_cpu=False,
            data_dir=data_dir,
            use_cn_mirror=config.use_cn_mirror,
        )
    return create_alignment_backend(
        config,
        audio_profile=audio_profile,
        data_dir=data_dir,
        use_cn_mirror=config.use_cn_mirror,
    )


def _build_analyzer(config: EngineConfig, data_dir: Path, analysis_profile: str) -> AnalysisBackend:
    if analysis_profile == "local_nlp":
        return LocalNLPAnalyzer(config.local_nlp, data_dir=data_dir)
    if analysis_profile == "local_llm":
        return LocalLLMAnalyzer(config.local_llm, data_dir=data_dir)
    return CloudLLMAnalyzer(config.deepseek)


def _release_vram(*backends: Any) -> None:
    """尽力卸载全部后端释放显存（吞掉卸载异常，不影响错误上报）。"""
    for backend in backends:
        if backend is None:
            continue
        try:
            backend.unload()
        except Exception:  # noqa: BLE001
            logger.debug("卸载后端失败", exc_info=True)


async def process_single_job(
    job: JobSpec,
    *,
    data_dir: Path,
    config: EngineConfig,
    separator: SeparationBackend,
    aligner: AlignmentBackend,
    analyzer: AnalysisBackend | None = None,
    reporter: ProgressReporter,
    strict_serial_vram: bool = False,
    offline_mode: bool = False,
) -> Path:
    """执行单曲 6 步制歌流水线，返回最终 songs/{song_id}/ 路径。"""
    t0 = time.perf_counter()
    job_id = job.job_id
    song_id = generate_song_id(data_dir, job.song_id)

    eff_audio_profile = job.audio_profile or config.audio_profile
    eff_analysis_profile = job.analysis_profile or config.analysis_profile
    eff_tts_config = (
        config.tts.model_copy(update={"provider": job.tts_provider})
        if job.tts_provider
        else config.tts
    )
    is_pure_local_offline = offline_mode or (
        eff_analysis_profile == "local_nlp" and eff_tts_config.provider == "local_onnx"
    )

    tmp_root = Path(tempfile.mkdtemp(prefix=f"utae_{song_id}_"))
    try:
        # ------------------------------------------------------------------
        # Step 1: 音源获取 (0.00 -> 0.15)
        # ------------------------------------------------------------------
        reporter.emit(job_id, "downloading", 0.02, "正在获取音频与封面...")
        if job.audio_path:
            media = await asyncio.to_thread(
                acquire_from_local_file,
                job.audio_path,
                tmp_root / "source",
                title_override=job.title,
                artist_override=job.artist,
                cover_override=job.cover_path,
                ffmpeg_path=config.ffmpeg_path,
            )
        elif job.source_url:
            media = await asyncio.to_thread(
                acquire_from_url,
                job.source_url,
                tmp_root / "source",
                config.bilibili,
                title_override=job.title,
                artist_override=job.artist,
                cover_override=job.cover_path,
                ffmpeg_path=config.ffmpeg_path,
                on_progress=lambda r, m: reporter.emit(job_id, "downloading", 0.02 + 0.13 * r, m),
            )
        else:
            raise ValueError("任务必须提供 source_url 或 audio_path。")

        reporter.emit(job_id, "downloading", 0.15, f"音源就绪：{media.title}")

        # ------------------------------------------------------------------
        # Step 1.5: 多源歌词瀑布流检索（前置执行，缺词时跳过 GPU 推理） (0.15 -> 0.18)
        # ------------------------------------------------------------------
        reporter.emit(job_id, "fetching_lyrics", 0.16, "正在多源检索日语歌词...")
        fetched_lyrics = await resolve_lyrics(
            title=media.title,
            artist=media.artist,
            duration_ms=media.duration_ms,
            netease_id=job.netease_id,
            lyrics_text=job.lyrics_text,
            lyrics_file=job.lyrics_file,
            bilibili_description=media.description,
            bilibili_subtitles=media.subtitles,
            timeout_seconds=config.lyrics.source_timeout_seconds,
        )

        allow_fallback = (
            job.allow_whisper_fallback
            if job.allow_whisper_fallback is not None
            else config.lyrics.allow_whisper_fallback
        )
        if not fetched_lyrics.lines and not allow_fallback:
            raise LyricsMissingError(
                f"所有词源均未检索到《{fetched_lyrics.title or media.title}》的有效日语歌词。"
                "请通过 --lyrics 手动提供歌词文件，或添加 --allow-whisper-fallback 启用纯人声听写兜底。"
            )

        if fetched_lyrics.lines:
            reporter.emit(
                job_id,
                "fetching_lyrics",
                0.18,
                f"歌词获取成功（来源：{fetched_lyrics.lyrics_source}，共 {len(fetched_lyrics.lines)} 句）",
            )
        else:
            reporter.emit(
                job_id,
                "fetching_lyrics",
                0.18,
                "未检索到外部歌词，已按配置启用纯人声 Whisper 听写兜底...",
            )

        # ------------------------------------------------------------------
        # Step 2: 可插拔人声/伴奏分离（或单轨归一化） (0.18 -> 0.48)
        # ------------------------------------------------------------------
        reporter.emit(job_id, "separating", 0.19, "正在准备人声分离...")
        sep_result = await asyncio.to_thread(
            separator.separate,
            media.audio_path,
            tmp_root / "stems",
            on_progress=lambda r, m: reporter.emit(job_id, "separating", 0.18 + 0.30 * r, m),
        )
        duration_ms = sep_result.duration_ms or media.duration_ms

        # 显存严格串行调度：若启用了本地大模型或严格串行模式，分离完成立刻释放显存
        if strict_serial_vram:
            separator.unload()

        # ------------------------------------------------------------------
        # Step 3: 可插拔听写与逐句对齐 (0.48 -> 0.65)
        # ------------------------------------------------------------------
        reporter.emit(job_id, "aligning", 0.49, "正在执行歌词对齐...")
        align_audio = sep_result.audio_for_alignment or media.audio_path
        whisper_lang = (
            detect_lyrics_whisper_language(fetched_lyrics.lines)
            if fetched_lyrics.lines
            else "ja"
        )
        whisper_words = await asyncio.to_thread(
            aligner.transcribe_vocals,
            align_audio,
            language=whisper_lang,
            on_progress=lambda r, m: reporter.emit(job_id, "aligning", 0.50 + 0.14 * r, m),
        )

        if strict_serial_vram:
            aligner.unload()

        final_title = job.title.strip() or fetched_lyrics.title or media.title
        final_artist = job.artist.strip() or fetched_lyrics.artist or media.artist

        line_drafts, offset_ms = align_lines(fetched_lyrics.lines, whisper_words, duration_ms)
        alignment_quality = infer_alignment_quality(
            fetched_lyrics.lines,
            whisper_words,
            line_count=len(line_drafts),
        )
        duration_check = detect_lyrics_duration_mismatch(line_drafts, duration_ms)

        logger.info(
            "歌词来源=%s (%s), 句数=%d, Whisper词数=%d, MV片头偏移=%dms, 对齐质量=%s, 歌词跨度=%dms, 音频时长=%dms, 时长不一致=%s",
            fetched_lyrics.lyrics_source,
            fetched_lyrics.source,
            len(line_drafts),
            len(whisper_words),
            offset_ms,
            alignment_quality,
            duration_check.lyrics_span_ms,
            duration_check.audio_duration_ms,
            duration_check.lyrics_duration_mismatch,
        )
        align_msg = f"歌词对齐完成（{len(line_drafts)} 句，偏移修正 {offset_ms}ms，质量：{alignment_quality}）"
        if duration_check.lyrics_duration_mismatch:
            align_msg += "；提示：歌词总跨度明显短于音频时长，疑似片段版（Game size）歌词"
        reporter.emit(
            job_id,
            "aligning",
            0.65,
            align_msg,
            lyrics_duration_mismatch=True if duration_check.lyrics_duration_mismatch else None,
            lyrics_span_ms=duration_check.lyrics_span_ms if duration_check.lyrics_duration_mismatch else None,
            audio_duration_ms=duration_check.audio_duration_ms if duration_check.lyrics_duration_mismatch else None,
        )

        # ------------------------------------------------------------------
        # Step 4: 可插拔歌词解析 + Step 4.5 逐词时间轴对齐 (0.65 -> 0.82)
        # ------------------------------------------------------------------
        if eff_analysis_profile == "cloud_llm" and analyzer is None:
            # 保持与既有 monkeypatch("main.analyze_lyrics_with_llm", ...) 100% 兼容
            lines, vocab = await analyze_lyrics_with_llm(
                line_drafts,
                song_title=final_title,
                song_artist=final_artist,
                config=config.deepseek,
                on_progress=lambda r, m: reporter.emit(job_id, "analyzing", 0.65 + 0.15 * r, m),
            )
        else:
            active_analyzer = analyzer or _build_analyzer(config, data_dir, eff_analysis_profile)
            try:
                lines, vocab = await active_analyzer.analyze(
                    line_drafts,
                    song_title=final_title,
                    song_artist=final_artist,
                    on_progress=lambda r, m: reporter.emit(job_id, "analyzing", 0.65 + 0.15 * r, m),
                )
            finally:
                if strict_serial_vram or analyzer is None:
                    active_analyzer.unload()

        for draft, line_item in zip(line_drafts, lines):
            align_tokens_for_line(draft, line_item.tokens, whisper_words)

        reporter.emit(job_id, "analyzing", 0.82, "歌词解析与逐词时间轴对齐完成")

        # ------------------------------------------------------------------
        # Step 5: 可插拔 TTS 预渲染 (0.82 -> 0.95)
        # ------------------------------------------------------------------
        tts_dir = tmp_root / "tts"
        tts_kwargs: dict[str, Any] = {
            "ffmpeg_path": config.ffmpeg_path,
            "on_progress": lambda r, m: reporter.emit(job_id, "tts", 0.82 + 0.13 * r, m),
        }
        if is_pure_local_offline or eff_tts_config.provider != "edge_tts":
            tts_kwargs["data_dir"] = data_dir
            tts_kwargs["offline_mode"] = is_pure_local_offline
        await generate_tts_assets(
            lines,
            vocab,
            tts_dir,
            eff_tts_config,
            **tts_kwargs,
        )
        sync_tts_file_fields(lines, vocab, tts_dir)

        # ------------------------------------------------------------------
        # Step 6: 打包写入只读目录与原子更新索引 (0.95 -> 1.00)
        # ------------------------------------------------------------------
        reporter.emit(job_id, "packaging", 0.96, "正在组装离线歌曲包并更新曲库索引...")
        song_data = SongData(
            schema_version=1,
            song_id=song_id,
            meta=SongMeta(
                title=final_title,
                artist=final_artist,
                duration_ms=duration_ms,
                source_url=media.source_url,
                lyrics_source=fetched_lyrics.lyrics_source,
                audio_mode=sep_result.audio_mode,
                audio_profile=eff_audio_profile,
                analysis_profile=eff_analysis_profile,
                alignment_quality=alignment_quality,
                lyrics_duration_mismatch=duration_check.lyrics_duration_mismatch,
                lyrics_span_ms=duration_check.lyrics_span_ms,
            ),
            lines=lines,
            vocab=vocab,
        )

        song_dir = await asyncio.to_thread(
            package_song,
            data_dir=data_dir,
            song_data=song_data,
            vocals_opus=sep_result.vocals_opus,
            instrumental_opus=sep_result.instrumental_opus,
            original_opus=sep_result.original_opus,
            cover_jpg=media.cover_path,
            tts_dir=tts_dir,
        )

        elapsed = time.perf_counter() - t0
        reporter.emit(
            job_id,
            "completed",
            1.0,
            f"制歌完成（耗时 {elapsed:.1f}s）：{song_dir}",
            song_id=song_id,
        )
        return song_dir
    finally:
        shutil.rmtree(tmp_root, ignore_errors=True)


async def run_batch_jobs(
    jobs: list[JobSpec],
    *,
    data_dir: Path,
    config: EngineConfig,
    reporter: ProgressReporter,
    offline_mode: bool = False,
) -> int:
    """批量运行任务队列：按档位创建可插拔后端，支持显存严格串行调度，全部结束后彻底释放显存。

    返回值约定（兼作 CLI 退出码）：
    - 0: 全部成功，或批量队列中存在成功任务且无异常错误
    - 1: 存在任务执行异常失败
    - 2: 单曲模式或整批队列全部触发 lyrics_missing 拦截
    """
    configure_model_cache(data_dir, use_cn_mirror=config.use_cn_mirror)

    sep_cache: dict[tuple[str, str], SeparationBackend] = {}
    align_cache: dict[str, AlignmentBackend] = {}
    analyzer_cache: dict[str, AnalysisBackend] = {}

    # 预先按默认配置构造，确保与既有单测（即使首曲缺词也会校验 unload）行为一致
    default_sep_key = (config.audio_profile, config.demucs.model_name)
    default_sep = _build_separator(config, data_dir, config.audio_profile)
    default_align = _build_aligner(config, config.audio_profile, data_dir=data_dir)
    sep_cache[default_sep_key] = default_sep
    align_cache[config.audio_profile] = default_align

    failures = 0
    missing_count = 0

    try:
        for job in jobs:
            eff_audio = job.audio_profile or config.audio_profile
            eff_analysis = job.analysis_profile or config.analysis_profile
            eff_demucs_model = job.demucs_model or config.demucs.model_name
            sep_key = (eff_audio, eff_demucs_model)

            if sep_key not in sep_cache:
                sep_config = (
                    config.model_copy(
                        update={
                            "demucs": config.demucs.model_copy(
                                update={"model_name": eff_demucs_model}
                            )
                        }
                    )
                    if eff_demucs_model != config.demucs.model_name
                    else config
                )
                sep_cache[sep_key] = _build_separator(sep_config, data_dir, eff_audio)
            if eff_audio not in align_cache:
                align_cache[eff_audio] = _build_aligner(config, eff_audio, data_dir=data_dir)

            analyzer: AnalysisBackend | None = None
            if eff_analysis != "cloud_llm":
                if eff_analysis not in analyzer_cache:
                    analyzer_cache[eff_analysis] = _build_analyzer(config, data_dir, eff_analysis)
                analyzer = analyzer_cache[eff_analysis]

            # 当同时存在本地 GPU 音频模型与本地 GGUF 大模型时，强制每步显存严格串行加载与卸载
            strict_serial = (
                eff_analysis == "local_llm"
                and config.local_llm.mode == "gguf"
                and sep_cache[sep_key].uses_gpu_vram
            )

            try:
                await process_single_job(
                    job,
                    data_dir=data_dir,
                    config=config,
                    separator=sep_cache[sep_key],
                    aligner=align_cache[eff_audio],
                    analyzer=analyzer,
                    reporter=reporter,
                    strict_serial_vram=strict_serial,
                    offline_mode=offline_mode,
                )
            except LyricsMissingError as exc:
                if strict_serial:
                    _release_vram(sep_cache[sep_key], align_cache[eff_audio], analyzer)
                missing_count += 1
                logger.warning("任务 %s 未命中有效日语歌词，已拦截: %s", job.job_id, exc)
                reporter.emit(
                    job.job_id,
                    "lyrics_missing",
                    1.0,
                    str(exc),
                )
            except Exception as exc:
                if strict_serial:
                    # 严格串行下异常分支也必须及时释放显存，避免下一首加载大模型时 OOM
                    _release_vram(sep_cache[sep_key], align_cache[eff_audio], analyzer)
                failures += 1
                logger.exception("任务 %s 执行失败: %s", job.job_id, exc)
                reporter.emit(
                    job.job_id,
                    "failed",
                    1.0,
                    f"制歌失败: {exc}",
                    error=str(exc),
                )
    finally:
        # 严守 GEMINI.md 架构红线：退出前立即卸载全部模型释放显存
        for sep in sep_cache.values():
            sep.unload()
        for aln in align_cache.values():
            aln.unload()
        for anz in analyzer_cache.values():
            anz.unload()

    if failures > 0:
        return 1
    if jobs and missing_count == len(jobs):
        return 2
    return 0


def _load_jobs_from_file(jobs_path: Path) -> list[JobSpec]:
    raw = json.loads(jobs_path.read_text(encoding="utf-8"))
    if isinstance(raw, dict) and "jobs" in raw:
        raw = raw["jobs"]
    if not isinstance(raw, list):
        raise ValueError("jobs.json 必须是任务数组或包含 'jobs' 数组的对象。")
    return [JobSpec.model_validate(item) for item in raw]


def _build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Utae 电脑端日语歌曲离线包制歌引擎（多后端可插拔）")
    parser.add_argument("--data-dir", required=True, help="外部用户数据根目录（例如 D:\\Utae_Data）")
    parser.add_argument("--config", default="", help="可选：自定义 config.json 路径")

    # 开箱辅助与诊断命令
    parser.add_argument("--probe", action="store_true", help="硬件体检并输出 5 套开箱预设推荐 JSON")
    parser.add_argument("--check-config", action="store_true", help="按当前档位快速体检配置与环境并输出诊断 JSON")
    parser.add_argument(
        "--deep",
        action="store_true",
        help="配合 --check-config：当 LLM 厂商未开放 /models 时，用 max_tokens=1 的 chat 轻量探针校验密钥（会消耗极少 token）",
    )
    parser.add_argument("--clean-models", action="store_true", help="清理 {data_dir}/models/ 下的外置模型与缓存")
    parser.add_argument("--search-lyrics", action="store_true", help="只读模式：多源并发搜索候选歌词并输出 JSON 事件")
    parser.add_argument("--inspect-media", action="store_true", help="只读模式：探测在线链接或本地音频的歌名、歌手与时长并输出 JSON")
    parser.add_argument("--query", default="", help="配合 --search-lyrics：自由搜索关键词（可省略而使用 --title/--artist）")
    parser.add_argument("--duration-sec", type=float, default=None, help="配合 --search-lyrics：目标音频时长（秒），用于片段错版预警")
    parser.add_argument("--limit", type=int, default=10, help="配合 --search-lyrics：最多返回的候选歌词条数（默认 10）")

    # 无损升级与重对轴命令
    parser.add_argument("--upgrade-audio", default="", help="将指定 song_id 从单轨无损升级为双轨精准对齐")
    parser.add_argument("--upgrade-analysis", default="", help="将指定 song_id 无损升级为当前分析档位（如 AI 深度解析）")
    parser.add_argument(
        "--realign",
        default="",
        metavar="SONG_ID",
        help="无损极速重新对轴：复用已有音轨与解析资产，仅重跑 Whisper 语音对齐并原位原子更新 song_data.json",
    )

    # 档位临时覆盖参数
    parser.add_argument(
        "--audio-profile",
        choices=["local_cuda", "local_directml", "local_cpu", "cloud_full", "lite_single"],
        default="",
        help="覆盖 config.json 中的 audio_profile",
    )
    parser.add_argument(
        "--analysis-profile",
        choices=["cloud_llm", "local_llm", "local_nlp"],
        default="",
        help="覆盖 config.json 中的 analysis_profile",
    )
    parser.add_argument(
        "--tts-provider",
        choices=["edge_tts", "local_onnx", "auto"],
        default="",
        help="覆盖 config.json 中的 tts.provider",
    )
    parser.add_argument(
        "--demucs-model",
        choices=["htdemucs", "htdemucs_ft", "bs_roformer"],
        default=None,
        help="覆盖 config.json 中的 demucs.model_name（bs_roformer 为歌姬/二次元人声增强模型）",
    )
    parser.add_argument("--offline", action="store_true", help="纯离线模式（auto TTS 自动切 local_onnx）")

    # 制歌任务参数
    parser.add_argument("--jobs", default="", help="批量任务 JSON 文件路径")
    parser.add_argument("--url", default="", help="单曲模式：B 站视频链接")
    parser.add_argument("--audio", default="", help="单曲模式：本地音频文件路径（也可配合 --upgrade-audio 指定源音频）")
    parser.add_argument("--lyrics", default="", help="单曲模式：本地歌词文件路径（LRC 或纯文本）")
    parser.add_argument("--netease-id", type=int, default=None, help="单曲模式：指定网易云歌曲 ID")
    parser.add_argument("--title", default="", help="单曲模式：自定义歌名")
    parser.add_argument("--artist", default="", help="单曲模式：自定义歌手名")
    parser.add_argument("--cover", default="", help="单曲模式：自定义封面图路径")
    parser.add_argument("--song-id", default="", help="单曲模式：指定 song_id")
    parser.add_argument("--skip-tts", action="store_true", help="跳过 TTS 预渲染（仅调试用）")
    parser.add_argument(
        "--allow-whisper-fallback",
        action="store_true",
        help="全部词源未命中时允许降级为纯人声 Whisper 听写（默认禁止并输出 lyrics_missing）",
    )
    parser.add_argument("--export", default="", help="导出指定 song_id 为单文件 .utae")
    parser.add_argument("--out", default="", help="配合 --export 指定输出 .utae 路径")
    parser.add_argument("--import-utae", default="", help="解包导入单文件 .utae 至曲库")
    parser.add_argument("-v", "--verbose", action="store_true", help="向 stderr 输出详细调试日志")
    return parser


def _isolate_stdout(*, fd_level: bool) -> TextIO:
    """把真实 stdout 专供 JSON/JSONL 输出，并把默认 sys.stdout 全局改道到 stderr。

    - 进程内：sys.stdout = sys.stderr，任何第三方库的 print() 都不会污染 JSONL 流；
    - fd_level=True（真实 CLI）：额外把 OS 级文件描述符 1 复制保存后重定向到 2，
      连 C/C++ 原生库（onnxruntime / llama.cpp / sherpa-onnx）的 printf 也无法写入真实 stdout。
    """
    if hasattr(sys.stdout, "flush"):
        try:
            sys.stdout.flush()
        except Exception:  # noqa: BLE001
            pass
    if fd_level:
        try:
            saved_fd = os.dup(1)
            os.dup2(2, 1)
            real = os.fdopen(saved_fd, "w", encoding="utf-8", newline="\n", buffering=1)
        except OSError:
            real = sys.stdout
    else:
        real = sys.stdout
        if hasattr(real, "reconfigure"):
            try:
                real.reconfigure(encoding="utf-8")
            except Exception:  # noqa: BLE001
                pass
    if hasattr(sys.stderr, "reconfigure"):
        try:
            sys.stderr.reconfigure(encoding="utf-8")
        except Exception:  # noqa: BLE001
            pass
    sys.stdout = sys.stderr
    return real


def _emit_failed(reporter: ProgressReporter, job_id: str, exc: BaseException) -> None:
    reporter.emit(job_id, "failed", 1.0, f"{job_id} 执行失败: {exc}", error=str(exc))


def main(argv: list[str] | None = None) -> int:
    original_stdout = sys.stdout
    real_stdout = _isolate_stdout(fd_level=argv is None)
    try:
        return _main_impl(argv, real_stdout)
    finally:
        sys.stdout = original_stdout
        if real_stdout is not original_stdout:
            try:
                real_stdout.flush()
            except Exception:  # noqa: BLE001
                pass
            try:
                real_stdout.close()
            except Exception:  # noqa: BLE001
                pass


def _write_json(out: TextIO, payload: Any) -> None:
    out.write(json.dumps(payload, ensure_ascii=False, indent=2) + "\n")
    out.flush()


def _run_tool(reporter: ProgressReporter, job_id: str, fn: Any) -> int:
    """工具/升级命令统一异常包装：失败时输出 JSONL failed 事件并返回退出码 1。"""
    try:
        return fn()
    except Exception as exc:  # noqa: BLE001
        logger.exception("%s 失败: %s", job_id, exc)
        _emit_failed(reporter, job_id, exc)
        return 1


def _main_impl(argv: list[str] | None, out: TextIO) -> int:
    parser = _build_arg_parser()
    args = parser.parse_args(argv)
    setup_logging(verbose=args.verbose)

    data_dir = Path(args.data_dir)
    data_dir.mkdir(parents=True, exist_ok=True)
    reporter = ProgressReporter(stream=out)

    # 工具模式：清理外置模型缓存
    if args.clean_models:
        def _clean() -> int:
            _write_json(out, clean_model_cache(data_dir))
            return 0

        return _run_tool(reporter, "clean_models", _clean)

    # 工具模式：导出 / 导入 .utae
    if args.export:
        def _export() -> int:
            song_dir = data_dir / "songs" / args.export
            out_path = Path(args.out) if args.out else Path(f"{args.export}.utae")
            exported = export_utae(song_dir, out_path)
            reporter.emit("export", "completed", 1.0, f"已导出 .utae 文件: {exported}", song_id=args.export)
            return 0

        return _run_tool(reporter, "export", _export)

    if args.import_utae:
        def _import() -> int:
            song_data = import_utae(args.import_utae, data_dir)
            reporter.emit(
                "import",
                "completed",
                1.0,
                f"已导入歌曲: {song_data.meta.title}",
                song_id=song_data.song_id,
            )
            return 0

        return _run_tool(reporter, "import", _import)

    try:
        config = load_engine_config(data_dir=data_dir, config_path=args.config or None)
    except Exception as exc:  # noqa: BLE001
        logger.error("配置加载失败: %s", exc)
        _emit_failed(reporter, "config", exc)
        return 1

    if args.audio_profile:
        config.audio_profile = args.audio_profile  # type: ignore[assignment]
    if args.analysis_profile:
        config.analysis_profile = args.analysis_profile  # type: ignore[assignment]
    if args.tts_provider:
        config.tts.provider = args.tts_provider  # type: ignore[assignment]
    if args.demucs_model:
        config.demucs.model_name = args.demucs_model
    if args.skip_tts:
        config.tts.enabled = False
    if args.allow_whisper_fallback:
        config.lyrics.allow_whisper_fallback = True

    # 只读模式：--search-lyrics 多源候选歌词预览（不制歌、不写 library_index.json、不建模型目录）
    if args.search_lyrics:
        def _search_lyrics() -> int:
            raw_query = (args.query or "").strip()
            raw_title = (args.title or "").strip()
            raw_artist = (args.artist or "").strip()
            if not raw_query and not raw_title and not raw_artist:
                raise ValueError("使用 --search-lyrics 时请至少提供 --query 或 --title / --artist。")
            effective_q = raw_query or f"{raw_title} {raw_artist}".strip()
            candidates, source_errors = asyncio.run(
                search_lyrics_candidates(
                    query=raw_query,
                    title=raw_title,
                    artist=raw_artist,
                    duration_sec=args.duration_sec,
                    limit=args.limit,
                    timeout_seconds=config.lyrics.source_timeout_seconds,
                )
            )
            reporter.emit(
                "search_lyrics",
                "completed",
                1.0,
                f"多源歌词检索完成，共返回 {len(candidates)} 条候选",
                query=effective_q,
                candidates=candidates,
                source_errors=source_errors or None,
            )
            return 0

        return _run_tool(reporter, "search_lyrics", _search_lyrics)

    # 只读模式：--inspect-media 媒体元数据探测（不下载音频、不写 library_index.json、不建模型目录）
    if args.inspect_media:
        def _inspect_media() -> int:
            raw_url = (args.url or "").strip()
            raw_audio = (args.audio or "").strip()
            if not raw_url and not raw_audio:
                raise ValueError("使用 --inspect-media 时请提供 --url 或 --audio。")
            if raw_audio:
                payload = inspect_media_from_local_file(
                    raw_audio,
                    ffmpeg_path=config.ffmpeg_path,
                )
            else:
                payload = inspect_media_from_url(
                    raw_url,
                    config.bilibili,
                )
            _write_json(out, payload)
            return 0

        return _run_tool(reporter, "inspect_media", _inspect_media)

    # 强制模型缓存外置至 {data_dir}/models/ 并应用国内镜像开关
    configure_model_cache(data_dir, use_cn_mirror=config.use_cn_mirror)

    # 体检模式：--probe
    if args.probe:
        def _probe() -> int:
            report = probe_hardware_and_presets(data_dir, config)
            _write_json(out, report)
            return 0

        return _run_tool(reporter, "probe", _probe)

    # 配置诊断模式：--check-config
    if args.check_config:
        def _check() -> int:
            diag = check_config_and_env(
                data_dir, config, check_network=not args.offline, deep=args.deep
            )
            _write_json(out, diag)
            return 0 if diag["ok"] else 1

        return _run_tool(reporter, "check_config", _check)

    # 无损升级模式：--upgrade-audio / --upgrade-analysis
    if args.upgrade_audio:
        def _up_audio() -> int:
            asyncio.run(
                upgrade_song_audio(
                    args.upgrade_audio,
                    data_dir=data_dir,
                    config=config,
                    source_audio_override=args.audio,
                    reporter=reporter,
                )
            )
            return 0

        return _run_tool(reporter, "upgrade_audio", _up_audio)

    if args.upgrade_analysis:
        def _up_analysis() -> int:
            asyncio.run(
                upgrade_song_analysis(
                    args.upgrade_analysis,
                    data_dir=data_dir,
                    config=config,
                    reporter=reporter,
                )
            )
            return 0

        return _run_tool(reporter, "upgrade_analysis", _up_analysis)

    if args.realign:
        def _realign() -> int:
            asyncio.run(
                realign_song(
                    args.realign,
                    data_dir=data_dir,
                    config=config,
                    reporter=reporter,
                )
            )
            return 0

        return _run_tool(reporter, "realign", _realign)

    jobs: list[JobSpec]
    if args.jobs:
        try:
            jobs = _load_jobs_from_file(Path(args.jobs))
        except Exception as exc:  # noqa: BLE001
            logger.error("读取任务队列文件失败: %s", exc)
            _emit_failed(reporter, "jobs", exc)
            return 1
    elif args.url or args.audio:
        jobs = [
            JobSpec(
                job_id="1",
                source_url=args.url,
                audio_path=args.audio,
                lyrics_file=args.lyrics,
                netease_id=args.netease_id,
                title=args.title,
                artist=args.artist,
                cover_path=args.cover,
                song_id=args.song_id,
            )
        ]
    else:
        parser.error(
            "请指定 --jobs / --url / --audio，或使用 --probe / --check-config / --clean-models / --search-lyrics / --upgrade-audio / --upgrade-analysis / --realign / --export / --import-utae。"
        )
        return 2

    try:
        return asyncio.run(
            run_batch_jobs(
                jobs,
                data_dir=data_dir,
                config=config,
                reporter=reporter,
                offline_mode=args.offline,
            )
        )
    except Exception as exc:  # noqa: BLE001
        logger.exception("批量制歌异常终止: %s", exc)
        _emit_failed(reporter, "batch", exc)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
