"""FFmpeg / FFprobe 路径解析、高质量音频编解码与 ITU-R BS.1770 统一响度归一化工具。"""

from __future__ import annotations

import contextlib
import json
import logging
import math
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Tuple

import numpy as np
from scipy.signal import bilinear, lfilter

logger = logging.getLogger(__name__)

_CACHED_FFMPEG: tuple[str, str] | None = None

DEFAULT_TARGET_LUFS = -14.0
DEFAULT_MAX_PEAK_DB = -1.0


def resolve_ffmpeg_binaries(configured_path: str = "") -> tuple[str, str]:
    """解析可用的 (ffmpeg_exe, ffprobe_exe) 路径。

    查找顺序：
    1. config.json 中配置的 ffmpeg_path（支持传目录或可执行文件）
    1.5 随包内置 engine/bin/ 目录
    2. 系统 PATH 中的 ffmpeg / ffprobe
    3. static-ffmpeg 内置二进制兜底
    """
    global _CACHED_FFMPEG
    if not configured_path and _CACHED_FFMPEG is not None:
        return _CACHED_FFMPEG

    # 1. 配置路径
    if configured_path:
        p = Path(configured_path)
        if p.is_dir():
            ff = p / ("ffmpeg.exe" if shutil.which("cmd") else "ffmpeg")
            fp = p / ("ffprobe.exe" if shutil.which("cmd") else "ffprobe")
        else:
            ff = p
            fp = p.with_name(p.name.replace("ffmpeg", "ffprobe"))
        if ff.is_file():
            return str(ff), str(fp if fp.is_file() else ff)

    # 1.5 随包内置 engine/bin/ 目录
    bundled_bin_dir = Path(__file__).resolve().parent.parent / "bin"
    is_win = sys.platform == "win32" or bool(shutil.which("cmd"))
    bundled_ff = bundled_bin_dir / ("ffmpeg.exe" if is_win else "ffmpeg")
    bundled_fp = bundled_bin_dir / ("ffprobe.exe" if is_win else "ffprobe")
    if bundled_ff.is_file() and bundled_fp.is_file():
        _CACHED_FFMPEG = (str(bundled_ff), str(bundled_fp))
        logger.info("已启用随包内置 FFmpeg: %s", bundled_ff)
        return _CACHED_FFMPEG

    # 2. 系统 PATH
    sys_ff = shutil.which("ffmpeg")
    sys_fp = shutil.which("ffprobe")
    if sys_ff and sys_fp:
        _CACHED_FFMPEG = (sys_ff, sys_fp)
        return _CACHED_FFMPEG

    # 3. static-ffmpeg 兜底
    try:
        import static_ffmpeg

        # static_ffmpeg 首次运行会向 stdout print 下载日志，必须改道到 stderr 以保护 JSONL 流
        with contextlib.redirect_stdout(sys.stderr):
            static_ffmpeg.add_paths()
        ff = shutil.which("ffmpeg")
        fp = shutil.which("ffprobe")
        if ff and fp:
            _CACHED_FFMPEG = (ff, fp)
            logger.info("已启用 static-ffmpeg 内置媒体工具: %s", ff)
            return _CACHED_FFMPEG
    except Exception as exc:
        logger.warning("static-ffmpeg 初始化失败: %s", exc)

    raise FileNotFoundError(
        "未找到 ffmpeg/ffprobe。请安装 ffmpeg 并加入 PATH，或在 config.json 中设置 ffmpeg_path，或确保已安装 static-ffmpeg。"
    )


def probe_audio_info(audio_path: str | Path, ffmpeg_path: str = "") -> dict:
    """使用 ffprobe 获取音频时长（毫秒）、采样率与声道数。"""
    _, ffprobe = resolve_ffmpeg_binaries(ffmpeg_path)
    cmd = [
        ffprobe,
        "-v",
        "error",
        "-show_entries",
        "format=duration:stream=codec_name,sample_rate,channels,duration",
        "-of",
        "json",
        str(audio_path),
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True, check=True)
    data = json.loads(proc.stdout)
    fmt_dur = data.get("format", {}).get("duration")
    streams = data.get("streams", [])
    stream_info = streams[0] if streams else {}
    dur_sec = float(fmt_dur or stream_info.get("duration") or 0.0)
    return {
        "duration_ms": int(round(dur_sec * 1000)),
        "sample_rate": int(stream_info.get("sample_rate") or 48000),
        "channels": int(stream_info.get("channels") or 2),
        "codec_name": stream_info.get("codec_name", ""),
    }


def decode_audio_to_float32(
    audio_path: str | Path,
    *,
    sample_rate: int = 44100,
    channels: int = 2,
    ffmpeg_path: str = "",
) -> Tuple[np.ndarray, int]:
    """用 ffmpeg 将任意音频解码为 shape=(channels, num_samples) 的 float32 numpy 数组。"""
    ffmpeg, _ = resolve_ffmpeg_binaries(ffmpeg_path)
    cmd = [
        ffmpeg,
        "-v",
        "error",
        "-i",
        str(audio_path),
        "-f",
        "f32le",
        "-acodec",
        "pcm_f32le",
        "-ac",
        str(channels),
        "-ar",
        str(sample_rate),
        "pipe:1",
    ]
    proc = subprocess.run(cmd, capture_output=True, check=True)
    raw = np.frombuffer(proc.stdout, dtype=np.float32)
    usable = (len(raw) // channels) * channels
    audio = raw[:usable].reshape(-1, channels).T.copy()
    return audio, sample_rate


# ---------------------------------------------------------------------------
# ITU-R BS.1770 K-weighting 响度测量与双轨同增益归一化
# ---------------------------------------------------------------------------


def _k_weighting_coefficients(sample_rate: int) -> tuple[tuple[np.ndarray, np.ndarray], tuple[np.ndarray, np.ndarray]]:
    """计算 ITU-R BS.1770-4 两级 K-weighting 滤波器系数（高频搁架 + RLB 高通）。"""
    # Stage 1: 高频搁架滤波器 (+4dB @ ~1681Hz)
    f0 = 1681.974450955533
    g_db = 3.999843853973347
    q = 0.7071752369554196
    k = math.tan(math.pi * f0 / sample_rate)
    vh = 10.0 ** (g_db / 20.0)
    vb = vh ** 0.4996667741545416
    a0 = 1.0 + k / q + k * k
    b_shelf = np.array(
        [
            (vh + vb * k / q + k * k) / a0,
            2.0 * (k * k - vh) / a0,
            (vh - vb * k / q + k * k) / a0,
        ],
        dtype=np.float64,
    )
    a_shelf = np.array(
        [1.0, 2.0 * (k * k - 1.0) / a0, (1.0 - k / q + k * k) / a0],
        dtype=np.float64,
    )

    # Stage 2: RLB 高通滤波器 (fc ≈ 38Hz)
    f_hp = 38.13547087602444
    q_hp = 0.5003270373238773
    w0 = 2.0 * math.pi * f_hp
    b_hp_s = np.array([1.0, 0.0, 0.0], dtype=np.float64)
    a_hp_s = np.array([1.0, w0 / q_hp, w0 * w0], dtype=np.float64)
    b_hp, a_hp = bilinear(b_hp_s, a_hp_s, fs=sample_rate)

    return (b_shelf, a_shelf), (b_hp, a_hp)


def measure_integrated_lufs(audio: np.ndarray, sample_rate: int = 44100) -> float:
    """估算音频的 ITU-R BS.1770 综合响度 (LUFS)。静音返回 -70.0。"""
    arr = np.asarray(audio, dtype=np.float64)
    if arr.ndim == 1:
        arr = arr[np.newaxis, :]
    if arr.size == 0 or arr.shape[1] < 16:
        return -70.0

    (b_s, a_s), (b_h, a_h) = _k_weighting_coefficients(sample_rate)
    filtered = lfilter(b_s, a_s, arr, axis=1)
    filtered = lfilter(b_h, a_h, filtered, axis=1)

    # 按 400ms 窗、100ms 步长做绝对门限 (-70 LUFS) + 相对门限 (-10 LU) 计算
    block_len = max(1, int(round(0.4 * sample_rate)))
    step_len = max(1, int(round(0.1 * sample_rate)))
    n_samples = filtered.shape[1]

    if n_samples < block_len:
        mean_sq = float(np.sum(np.mean(filtered * filtered, axis=1)))
        if mean_sq <= 1e-12:
            return -70.0
        return -0.691 + 10.0 * math.log10(mean_sq)

    block_energies: list[float] = []
    for start in range(0, n_samples - block_len + 1, step_len):
        seg = filtered[:, start : start + block_len]
        # 立体声通道权重均为 1.0
        energy = float(np.sum(np.mean(seg * seg, axis=1)))
        if energy > 1e-12:
            loudness = -0.691 + 10.0 * math.log10(energy)
            if loudness > -70.0:
                block_energies.append(energy)

    if not block_energies:
        return -70.0

    avg_energy = sum(block_energies) / len(block_energies)
    rel_threshold_lufs = (-0.691 + 10.0 * math.log10(avg_energy)) - 10.0
    rel_threshold_energy = 10.0 ** ((rel_threshold_lufs + 0.691) / 10.0)
    gated = [e for e in block_energies if e >= rel_threshold_energy]
    final_energy = (sum(gated) / len(gated)) if gated else avg_energy
    if final_energy <= 1e-12:
        return -70.0
    return -0.691 + 10.0 * math.log10(final_energy)


def compute_normalization_gain_db(
    audio: np.ndarray,
    sample_rate: int = 44100,
    *,
    target_lufs: float = DEFAULT_TARGET_LUFS,
    max_peak_db: float = DEFAULT_MAX_PEAK_DB,
    max_gain_db: float = 18.0,
    min_gain_db: float = -18.0,
) -> float:
    """计算达到目标 LUFS 且不超过峰值上限的安全增益 (dB)。"""
    arr = np.asarray(audio, dtype=np.float32)
    peak = float(np.max(np.abs(arr))) if arr.size else 0.0
    if peak <= 1e-6:
        return 0.0

    current_lufs = measure_integrated_lufs(arr, sample_rate)
    if current_lufs <= -69.5:
        return 0.0

    desired_gain_db = target_lufs - current_lufs
    peak_limit_linear = 10.0 ** (max_peak_db / 20.0)
    max_safe_gain_db = 20.0 * math.log10(peak_limit_linear / peak)

    gain_db = min(desired_gain_db, max_safe_gain_db, max_gain_db)
    gain_db = max(gain_db, min_gain_db)
    return float(gain_db)


def apply_gain_db(audio: np.ndarray, gain_db: float) -> np.ndarray:
    """按给定 dB 增益缩放音频数组（保持 float32 与相位完全不变）。"""
    if abs(gain_db) < 1e-4:
        return np.asarray(audio, dtype=np.float32)
    scale = float(10.0 ** (gain_db / 20.0))
    return (np.asarray(audio, dtype=np.float32) * scale).astype(np.float32, copy=False)


def normalize_dual_tracks(
    vocals: np.ndarray,
    instrumental: np.ndarray,
    sample_rate: int = 44100,
    *,
    target_lufs: float = DEFAULT_TARGET_LUFS,
    max_peak_db: float = DEFAULT_MAX_PEAK_DB,
) -> tuple[np.ndarray, np.ndarray, float]:
    """双轨统一响度归一化：对 vocals 与 instrumental 施加完全相同的增益值，严格保持相位与叠加还原度。"""
    v = np.asarray(vocals, dtype=np.float32)
    i = np.asarray(instrumental, dtype=np.float32)
    mixed = v + i
    # 同时考虑混合峰值与单轨峰值，避免任一轨单独播放或叠加时削波
    gain_db = compute_normalization_gain_db(
        mixed,
        sample_rate,
        target_lufs=target_lufs,
        max_peak_db=max_peak_db,
    )
    peak_limit = 10.0 ** (max_peak_db / 20.0)
    max_track_peak = max(
        float(np.max(np.abs(v))) if v.size else 0.0,
        float(np.max(np.abs(i))) if i.size else 0.0,
        float(np.max(np.abs(mixed))) if mixed.size else 0.0,
    )
    if max_track_peak > 1e-6:
        safe_ceiling_db = 20.0 * math.log10(peak_limit / max_track_peak)
        gain_db = min(gain_db, safe_ceiling_db)

    return apply_gain_db(v, gain_db), apply_gain_db(i, gain_db), float(gain_db)


def normalize_single_track(
    audio: np.ndarray,
    sample_rate: int = 44100,
    *,
    target_lufs: float = DEFAULT_TARGET_LUFS,
    max_peak_db: float = DEFAULT_MAX_PEAK_DB,
) -> tuple[np.ndarray, float]:
    """单轨响度归一化（用于 lite_single 导出 original.opus）。"""
    arr = np.asarray(audio, dtype=np.float32)
    gain_db = compute_normalization_gain_db(
        arr,
        sample_rate,
        target_lufs=target_lufs,
        max_peak_db=max_peak_db,
    )
    return apply_gain_db(arr, gain_db), float(gain_db)


def encode_float32_to_opus(
    audio: np.ndarray,
    output_path: str | Path,
    *,
    sample_rate: int = 44100,
    bitrate: str = "128k",
    ffmpeg_path: str = "",
) -> Path:
    """将 shape=(channels, num_samples) 的 float32 音频严格编码为 48kHz Opus 文件。

    用于输出 vocals.opus、instrumental.opus 或 original.opus，确保双轨采样点数、编码延迟与相位严格一致。
    """
    ffmpeg, _ = resolve_ffmpeg_binaries(ffmpeg_path)
    out = Path(output_path)
    out.parent.mkdir(parents=True, exist_ok=True)

    if audio.ndim == 1:
        audio = audio[np.newaxis, :]
    channels = audio.shape[0]
    interleaved = np.clip(audio.T, -1.0, 1.0).astype(np.float32, copy=False).tobytes()

    cmd = [
        ffmpeg,
        "-y",
        "-v",
        "error",
        "-f",
        "f32le",
        "-ar",
        str(sample_rate),
        "-ac",
        str(channels),
        "-i",
        "pipe:0",
        "-c:a",
        "libopus",
        "-b:a",
        bitrate,
        "-vbr",
        "on",
        "-application",
        "audio",
        "-ar",
        "48000",
        str(out),
    ]
    subprocess.run(cmd, input=interleaved, capture_output=True, check=True)
    return out


def transcode_audio_to_opus(
    input_path: str | Path,
    output_path: str | Path,
    *,
    bitrate: str = "48k",
    channels: int = 1,
    application: str = "voip",
    ffmpeg_path: str = "",
) -> Path:
    """将语音文件（如 edge-tts 产出的 MP3 或 sherpa-onnx 产出的 WAV）转码为轻量 .opus 文件。"""
    ffmpeg, _ = resolve_ffmpeg_binaries(ffmpeg_path)
    out = Path(output_path)
    out.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        ffmpeg,
        "-y",
        "-v",
        "error",
        "-i",
        str(input_path),
        "-c:a",
        "libopus",
        "-b:a",
        bitrate,
        "-ac",
        str(channels),
        "-ar",
        "48000",
        "-application",
        application,
        str(out),
    ]
    subprocess.run(cmd, capture_output=True, check=True)
    return out
