"""BS-RoFormer 歌姬 / 二次元人声增强分离引擎单元测试（纯离线、零下载、毫秒级）。"""

from __future__ import annotations

from pathlib import Path

import numpy as np
import pytest

from core import model_cache, separator as separator_mod
from core.model_cache import (
    ROFORMER_MODEL_CHECKPOINTS,
    ensure_roformer_model_cached,
    get_model_cache_paths,
)
from core.models import DemucsConfig, EngineConfig, JobSpec
from core.separator import (
    BSRoformerSeparator,
    DemucsSeparator,
    create_separation_backend,
)


def _build_mini_roformer():
    """构造极小配置的 BSRoformer 用于纯离线快速单测。"""
    from core.bs_roformer import BSRoformer

    # freqs_per_bands=(2, 2, 2, 3) 总和 = 9 == stft_n_fft // 2 + 1 (16 // 2 + 1)
    return BSRoformer(
        dim=16,
        depth=1,
        stereo=True,
        num_stems=1,
        time_transformer_depth=1,
        freq_transformer_depth=1,
        dim_head=8,
        heads=2,
        freqs_per_bands=(2, 2, 2, 3),
        stft_n_fft=16,
        stft_hop_length=4,
        stft_win_length=16,
        stft_normalized=False,
        mask_estimator_depth=2,
        mlp_expansion_factor=2,
        chunk_size=128,
        num_overlap=2,
    )


def test_bs_roformer_mini_forward_and_default_state_dict_contract():
    """验证迷你前向无 NaN/Inf、shape 严格等于输入，且默认配置精确匹配 699 个张量契约。"""
    torch = pytest.importorskip("torch")
    from core.bs_roformer import BS_ROFORMER_RESURRECTION_CONFIG, BSRoformer

    # 1. 迷你模型前向校验（3D batch 输入与 2D 单条输入）
    mini = _build_mini_roformer()
    mini.eval()
    with torch.inference_mode():
        x_3d = torch.randn(2, 2, 128, dtype=torch.float32)
        y_3d = mini(x_3d)
        assert y_3d.shape == x_3d.shape
        assert torch.isfinite(y_3d).all()

        x_2d = torch.randn(2, 96, dtype=torch.float32)
        y_2d = mini(x_2d)
        assert y_2d.shape == x_2d.shape
        assert torch.isfinite(y_2d).all()

    # 2. 默认 Resurrection 配置实例化并校验与 checkpoint 完全对齐的 699 个张量及关键 key 形状
    default_model = BSRoformer(**BS_ROFORMER_RESURRECTION_CONFIG)
    sd = default_model.state_dict()
    assert len(sd) == 699
    assert tuple(sd["layers.0.0.layers.0.0.rotary_embed.freqs"].shape) == (32,)
    assert tuple(sd["layers.0.0.layers.0.0.norm.gamma"].shape) == (256,)
    assert tuple(sd["layers.0.0.layers.0.0.to_qkv.weight"].shape) == (1536, 256)
    assert tuple(sd["layers.0.0.layers.0.0.to_gates.weight"].shape) == (8, 256)
    assert tuple(sd["layers.0.0.layers.0.0.to_out.0.weight"].shape) == (256, 512)
    assert tuple(sd["layers.0.0.layers.0.1.net.1.weight"].shape) == (1024, 256)
    assert tuple(sd["layers.0.0.layers.0.1.net.4.weight"].shape) == (256, 1024)
    assert tuple(sd["final_norm.gamma"].shape) == (256,)
    assert tuple(sd["mask_estimators.0.to_freqs.0.0.0.weight"].shape) == (1024, 256)
    assert tuple(sd["mask_estimators.0.to_freqs.0.0.2.weight"].shape) == (16, 1024)


def test_separate_waveform_bs_roformer_overlap_and_progress():
    """验证滑窗分块拼接后输出长度精确等于输入样本数，且触发单调递增进度回调。"""
    pytest.importorskip("torch")
    from core.bs_roformer import separate_waveform_bs_roformer

    mini = _build_mini_roformer()
    mini.eval()

    rng = np.random.default_rng(42)
    total_samples = 333
    audio_np = rng.standard_normal((2, total_samples)).astype(np.float32) * 0.25

    progress_points: list[float] = []
    vocals_np = separate_waveform_bs_roformer(
        mini,
        audio_np,
        device="cpu",
        chunk_size=128,
        num_overlap=2,
        use_amp=False,
        on_progress=progress_points.append,
    )

    assert vocals_np.dtype == np.float32
    assert vocals_np.shape == (2, total_samples)
    assert np.isfinite(vocals_np).all()
    assert len(progress_points) >= 2
    assert progress_points == sorted(progress_points)
    assert progress_points[-1] == pytest.approx(1.0)


def test_create_separation_backend_routing(tmp_path: Path):
    """验证默认 htdemucs / htdemucs_ft 仍走 DemucsSeparator，仅 bs_roformer 走 BSRoformerSeparator。"""
    # 默认配置：htdemucs -> DemucsSeparator
    cfg_default = EngineConfig(audio_profile="local_cuda")
    assert cfg_default.demucs.model_name == "htdemucs"
    assert isinstance(
        create_separation_backend(cfg_default, data_dir=tmp_path, audio_profile="local_cuda"),
        DemucsSeparator,
    )
    assert isinstance(
        create_separation_backend(cfg_default, data_dir=tmp_path, audio_profile="local_cpu"),
        DemucsSeparator,
    )

    # htdemucs_ft -> 仍然走 DemucsSeparator
    cfg_ft = EngineConfig(
        audio_profile="local_cuda",
        demucs=DemucsConfig(model_name="htdemucs_ft"),
    )
    assert isinstance(
        create_separation_backend(cfg_ft, data_dir=tmp_path, audio_profile="local_cuda"),
        DemucsSeparator,
    )

    # bs_roformer -> local_cuda / local_cpu 均走 BSRoformerSeparator
    cfg_roformer = EngineConfig(
        audio_profile="local_cuda",
        demucs=DemucsConfig(model_name="bs_roformer"),
    )
    sep_cuda = create_separation_backend(cfg_roformer, data_dir=tmp_path, audio_profile="local_cuda")
    sep_cpu = create_separation_backend(cfg_roformer, data_dir=tmp_path, audio_profile="local_cpu")
    assert isinstance(sep_cuda, BSRoformerSeparator)
    assert isinstance(sep_cpu, BSRoformerSeparator)
    assert sep_cpu.uses_gpu_vram is False


def test_bs_roformer_separator_phase_subtraction(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    """验证 BSRoformerSeparator 严格按 instrumental = original - vocals 计算，vocals + inst == original。"""
    pytest.importorskip("torch")
    import core.bs_roformer as bs_roformer_mod

    rng = np.random.default_rng(7)
    original_np = (rng.standard_normal((2, 1024)) * 0.3).astype(np.float32)
    mock_vocals_np = (rng.standard_normal((2, 1024)) * 0.15).astype(np.float32)

    captured_tracks: dict[str, np.ndarray] = {}

    def _fake_decode(input_audio, *, sample_rate=44100, channels=2, ffmpeg_path=""):
        assert sample_rate == 44100
        assert channels == 2
        return original_np.copy(), sample_rate

    def _fake_separate_waveform(model, audio_np, **kwargs):
        return mock_vocals_np.copy()

    def _fake_normalize_dual(vocals, inst, *, sample_rate=44100):
        captured_tracks["vocals"] = vocals.copy()
        captured_tracks["inst"] = inst.copy()
        return vocals, inst, 0.0

    def _fake_encode(audio, out_path, *, sample_rate=44100, bitrate="128k", ffmpeg_path=""):
        out_p = Path(out_path)
        out_p.write_bytes(b"OggS_mock")
        return out_p

    def _fake_probe(audio_path, ffmpeg_path=""):
        return {"duration_ms": 23}

    monkeypatch.setattr(separator_mod, "decode_audio_to_float32", _fake_decode)
    monkeypatch.setattr(bs_roformer_mod, "separate_waveform_bs_roformer", _fake_separate_waveform)
    monkeypatch.setattr(separator_mod, "normalize_dual_tracks", _fake_normalize_dual)
    monkeypatch.setattr(separator_mod, "encode_float32_to_opus", _fake_encode)
    monkeypatch.setattr(separator_mod, "probe_audio_info", _fake_probe)

    sep = BSRoformerSeparator(
        DemucsConfig(model_name="bs_roformer", device="cpu"),
        force_cpu=True,
        data_dir=tmp_path,
    )
    # 注入占位模型跳过权重加载
    sep._model = object()
    sep._device = "cpu"

    res = sep.separate(tmp_path / "dummy.wav", tmp_path / "out")
    assert res.audio_mode == "dual"
    assert res.vocals_opus is not None and res.vocals_opus.name == "vocals.opus"
    assert res.instrumental_opus is not None and res.instrumental_opus.name == "instrumental.opus"
    assert res.original_opus is None

    reconstructed = captured_tracks["vocals"] + captured_tracks["inst"]
    max_err = float(np.max(np.abs(reconstructed - original_np)))
    assert max_err < 1e-5

    sep.unload()
    assert sep._model is None


def test_ensure_roformer_model_cached_hits_local_without_network(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    """验证本地已存在足够大小的 ckpt 文件时 0 网络请求直接返回该路径。"""
    filename, _ = ROFORMER_MODEL_CHECKPOINTS["bs_roformer"]
    roformer_dir = get_model_cache_paths(tmp_path).roformer_dir
    roformer_dir.mkdir(parents=True, exist_ok=True)
    cached_ckpt = roformer_dir / filename
    # 写入超过 _MIN_MODEL_FILE_BYTES (1MB) 的本地占位文件
    cached_ckpt.write_bytes(b"\x00" * (model_cache._MIN_MODEL_FILE_BYTES + 16))

    def _forbid_download(*args, **kwargs):
        raise AssertionError("命中本地缓存时严禁发起任何网络下载请求")

    monkeypatch.setattr(model_cache, "_download_file_stream", _forbid_download)

    resolved = ensure_roformer_model_cached("bs_roformer", data_dir=tmp_path)
    assert resolved == cached_ckpt


def test_job_spec_accepts_demucs_model_override():
    """验证 JobSpec 支持可选 demucs_model 单曲覆盖字段。"""
    default_job = JobSpec(audio_path="a.mp3")
    assert default_job.demucs_model is None

    roformer_job = JobSpec(audio_path="miku.mp3", demucs_model="bs_roformer")
    assert roformer_job.demucs_model == "bs_roformer"
