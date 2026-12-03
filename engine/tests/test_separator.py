"""RTX 4060 Ti CUDA 真机 GPU 推理测试（Demucs 分离双轨同长校验 + faster-whisper CUDA + 显存释放）。"""

from __future__ import annotations

from pathlib import Path

import pytest

from core.aligner import VocalAligner
from core.audio_utils import probe_audio_info
from core.model_cache import configure_model_cache
from core.models import DemucsConfig, WhisperConfig
from core.separator import DemucsSeparator
from tests.conftest import write_sine_wav

_GPU_CACHE_DATA_DIR = Path(__file__).resolve().parents[2] / "Utae_Data"


@pytest.mark.gpu
def test_demucs_cuda_separation_phase_and_vram_release(tmp_path: Path) -> None:
    import torch

    assert torch.cuda.is_available(), "本测试需要可用的 NVIDIA CUDA GPU"
    configure_model_cache(_GPU_CACHE_DATA_DIR)

    wav = write_sine_wav(tmp_path / "test_10s.wav", duration_sec=6.0, sample_rate=44100)
    out_dir = tmp_path / "stems"

    separator = DemucsSeparator(DemucsConfig(model_name="htdemucs", device="cuda"))
    try:
        res = separator.separate(wav, out_dir)
        assert res.vocals_opus.is_file()
        assert res.instrumental_opus.is_file()
        # 严守 GEMINI.md：禁止保存第三份原曲文件
        assert sorted(p.name for p in out_dir.iterdir()) == ["instrumental.opus", "vocals.opus"]

        v_info = probe_audio_info(res.vocals_opus)
        i_info = probe_audio_info(res.instrumental_opus)
        assert abs(v_info["duration_ms"] - i_info["duration_ms"]) <= 20
        assert 5800 <= v_info["duration_ms"] <= 6200
    finally:
        separator.unload()

    # 卸载后已分配显存应回落至极低水平（< 50MB）
    allocated_mb = torch.cuda.memory_allocated(0) / (1024 * 1024)
    assert allocated_mb < 50.0


@pytest.mark.gpu
def test_whisper_cuda_loads_and_unloads_cleanly(tmp_path: Path) -> None:
    import torch

    assert torch.cuda.is_available(), "本测试需要可用的 NVIDIA CUDA GPU"
    configure_model_cache(_GPU_CACHE_DATA_DIR)

    wav = write_sine_wav(tmp_path / "short.wav", duration_sec=2.0, sample_rate=16000)
    # 使用轻量 tiny 验证 CUDA + cuBLAS + cuDNN 完整链路，避免单测下载大权重超时
    aligner = VocalAligner(WhisperConfig(model_size="tiny", compute_type="int8_float16", device="cuda"))
    try:
        words = aligner.transcribe_vocals(wav, language="ja")
        assert isinstance(words, list)
    finally:
        aligner.unload()
