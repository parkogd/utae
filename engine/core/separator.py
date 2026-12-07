"""Step 2: 可插拔人声/伴奏分离后端（CUDA / DirectML ONNX / CPU / Cloud Replicate / Skip 单轨）。

严格遵守 GEMINI.md 架构红线：
- 双轨模式只保存相位对齐且同增益归一化的 vocals.opus 和 instrumental.opus，严禁保存第三份原曲。
- 单轨模式 (lite_single) 只保存 original.opus，绝不冗余存储。
- 所有本地模型推理完毕后可通过 unload() 立即释放显存/内存。
"""

from __future__ import annotations

import gc
import logging
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Protocol, runtime_checkable

import httpx
import numpy as np

from core.audio_utils import (
    decode_audio_to_float32,
    encode_float32_to_opus,
    normalize_dual_tracks,
    normalize_single_track,
    probe_audio_info,
)
from core.model_cache import (
    ensure_demucs_model_cached,
    ensure_roformer_model_cached,
    get_model_cache_paths,
)
from core.models import AudioMode, CloudAudioConfig, DemucsConfig, EngineConfig

logger = logging.getLogger(__name__)


@dataclass
class SeparationResult:
    """分离产物路径与音频时长。"""

    vocals_opus: Path | None
    instrumental_opus: Path | None
    vocals_wav_for_whisper: Path | None
    duration_ms: int
    audio_mode: AudioMode = "dual"
    original_opus: Path | None = None
    applied_gain_db: float = 0.0

    @property
    def audio_for_alignment(self) -> Path | None:
        """返回供对齐阶段使用的音频路径（优先纯人声轨，单轨时回退原曲轨）。"""
        return self.vocals_opus or self.original_opus


@runtime_checkable
class SeparationBackend(Protocol):
    """可插拔人声分离后端协议。"""

    uses_gpu_vram: bool

    def separate(
        self,
        input_audio: str | Path,
        output_dir: str | Path,
        *,
        bitrate: str = "128k",
        on_progress: Callable[[float, str], None] | None = None,
    ) -> SeparationResult: ...

    def unload(self) -> None: ...


class DemucsSeparator:
    """可复用的 Demucs 本地人声分离器（支持 CUDA 与纯 CPU 模式）。"""

    def __init__(
        self,
        config: DemucsConfig,
        ffmpeg_path: str = "",
        *,
        force_cpu: bool = False,
        use_cn_mirror: bool = True,
    ) -> None:
        self._config = config
        self._ffmpeg_path = ffmpeg_path
        self._force_cpu = force_cpu
        self._use_cn_mirror = use_cn_mirror
        self._model = None
        self._device: str = "cpu"
        self.uses_gpu_vram: bool = (not force_cpu) and config.device.startswith("cuda")

    def _ensure_loaded(
        self,
        on_progress: Callable[[float, str], None] | None = None,
    ) -> None:
        if self._model is not None:
            return
        import torch
        from demucs.pretrained import get_model

        want_cuda = (
            (not self._force_cpu)
            and self._config.device.startswith("cuda")
            and torch.cuda.is_available()
        )
        self._device = self._config.device if want_cuda else "cpu"
        self.uses_gpu_vram = self._device.startswith("cuda")
        if (not self._force_cpu) and self._config.device.startswith("cuda") and not want_cuda:
            logger.warning("未检测到可用 CUDA，Demucs 将回退到 CPU 模式。")

        dl_progress: Callable[[float, str], None] | None = None
        if on_progress is not None:
            on_progress(0.01, f"正在准备人声分离模型 ({self._config.model_name})...")

            def _map_dl_progress(ratio: float, msg: str) -> None:
                clamped = max(0.0, min(1.0, ratio))
                on_progress(0.01 + 0.04 * clamped, msg)

            dl_progress = _map_dl_progress

        cached_ok = ensure_demucs_model_cached(
            self._config.model_name,
            use_cn_mirror=self._use_cn_mirror,
            on_progress=dl_progress,
        )

        if on_progress is not None:
            on_progress(0.05, f"正在载入人声分离模型到内存 ({self._config.model_name})...")

        logger.info("正在加载 Demucs 模型 %s (%s)...", self._config.model_name, self._device)
        model = None
        if cached_ok:
            try:
                from demucs.pretrained import REMOTE_ROOT, _parse_remote_files
                from demucs.repo import AnyModelRepo, BagOnlyRepo, RemoteRepo

                models = _parse_remote_files(REMOTE_ROOT / "files.txt")
                model_repo = RemoteRepo(models)
                bag_repo = BagOnlyRepo(REMOTE_ROOT, model_repo)
                model = AnyModelRepo(model_repo, bag_repo).get_model(self._config.model_name)
                model.eval()
            except Exception as exc:
                logger.warning(
                    "纯离线加载 Demucs 模型 %s 失败，回退至 get_model(): %s",
                    self._config.model_name,
                    exc,
                )
                model = None

        if model is None:
            model = get_model(self._config.model_name)
        model.to(self._device)
        model.eval()
        self._model = model

    def separate(
        self,
        input_audio: str | Path,
        output_dir: str | Path,
        *,
        bitrate: str = "128k",
        on_progress: Callable[[float, str], None] | None = None,
    ) -> SeparationResult:
        """分离人声与伴奏，输出相位、采样点数一致且同增益归一化的 vocals.opus 与 instrumental.opus。"""
        import torch
        from demucs.apply import apply_model

        self._ensure_loaded(on_progress=on_progress)
        assert self._model is not None

        out_dir = Path(output_dir)
        out_dir.mkdir(parents=True, exist_ok=True)

        if on_progress:
            on_progress(0.05, "正在解码源音频...")

        sr = int(getattr(self._model, "samplerate", 44100))
        channels = int(getattr(self._model, "audio_channels", 2))
        wav_np, _ = decode_audio_to_float32(
            input_audio, sample_rate=sr, channels=channels, ffmpeg_path=self._ffmpeg_path
        )

        # 归一化后送入 Demucs，推理后还原幅度，保证与原曲电平一致
        wav_tensor = torch.from_numpy(wav_np).to(self._device)
        ref = wav_tensor.mean(0)
        ref_mean = ref.mean()
        ref_std = ref.std() + 1e-8
        normalized = (wav_tensor - ref_mean) / ref_std

        if on_progress:
            on_progress(0.15, f"正在使用 {self._device.upper()} 分离人声与伴奏...")

        with torch.no_grad():
            sources = apply_model(
                self._model,
                normalized[None],
                device=self._device,
                shifts=1,
                split=True,
                overlap=0.25,
                progress=False,
            )[0]

        sources = sources * ref_std + ref_mean
        source_names: list[str] = list(self._model.sources)
        if "vocals" not in source_names:
            raise RuntimeError(f"Demucs 模型 {self._config.model_name} 不包含 vocals 音轨: {source_names}")

        vocals_idx = source_names.index("vocals")
        vocals_tensor = sources[vocals_idx]
        inst_indices = [i for i in range(len(source_names)) if i != vocals_idx]
        instrumental_tensor = torch.stack([sources[i] for i in inst_indices], dim=0).sum(dim=0)

        vocals_np = vocals_tensor.detach().cpu().numpy().astype(np.float32, copy=False)
        inst_np = instrumental_tensor.detach().cpu().numpy().astype(np.float32, copy=False)

        del wav_tensor, normalized, sources, vocals_tensor, instrumental_tensor
        if self._device.startswith("cuda") and torch.cuda.is_available():
            torch.cuda.empty_cache()

        if on_progress:
            on_progress(0.75, "正在执行双轨同增益响度归一化并编码 Opus...")

        vocals_norm, inst_norm, gain_db = normalize_dual_tracks(vocals_np, inst_np, sample_rate=sr)

        vocals_opus = encode_float32_to_opus(
            vocals_norm,
            out_dir / "vocals.opus",
            sample_rate=sr,
            bitrate=bitrate,
            ffmpeg_path=self._ffmpeg_path,
        )
        instrumental_opus = encode_float32_to_opus(
            inst_norm,
            out_dir / "instrumental.opus",
            sample_rate=sr,
            bitrate=bitrate,
            ffmpeg_path=self._ffmpeg_path,
        )

        info = probe_audio_info(vocals_opus, ffmpeg_path=self._ffmpeg_path)
        if on_progress:
            on_progress(1.0, f"人声与伴奏分离完成（统一增益 {gain_db:+.1f} dB）")

        return SeparationResult(
            vocals_opus=vocals_opus,
            instrumental_opus=instrumental_opus,
            vocals_wav_for_whisper=None,
            duration_ms=info["duration_ms"],
            audio_mode="dual",
            original_opus=None,
            applied_gain_db=gain_db,
        )

    def unload(self) -> None:
        """卸载模型并彻底释放 GPU 显存。"""
        if self._model is not None:
            del self._model
            self._model = None
        gc.collect()
        try:
            import torch

            if torch.cuda.is_available():
                torch.cuda.empty_cache()
                torch.cuda.ipc_collect()
        except Exception:
            pass


class BSRoformerSeparator:
    """BS-RoFormer 歌姬 / 二次元人声增强本地分离器（支持 CUDA FP16 与 CPU 推理）。

    严守两轨无冗余与严格相位对齐红线：
    - 伴奏轨严格按 `instrumental = original - vocals` 相减计算，确保两轨相加 100% 还原原曲；
    - 仅保存同增益归一化的 `vocals.opus` 与 `instrumental.opus`；
    - 推理结束可通过 `unload()` 立即释放 GPU 显存。
    """

    def __init__(
        self,
        config: DemucsConfig,
        ffmpeg_path: str = "",
        *,
        force_cpu: bool = False,
        use_cn_mirror: bool = True,
        data_dir: str | Path | None = None,
    ) -> None:
        self._config = config
        self._ffmpeg_path = ffmpeg_path
        self._force_cpu = force_cpu
        self._use_cn_mirror = use_cn_mirror
        self._data_dir = Path(data_dir) if data_dir is not None else None
        self._model: Any = None
        self._device: str = "cpu"
        self.uses_gpu_vram: bool = (not force_cpu) and config.device.startswith("cuda")

    def _ensure_loaded(
        self,
        on_progress: Callable[[float, str], None] | None = None,
    ) -> None:
        if self._model is not None:
            return
        import torch

        from core.bs_roformer import BS_ROFORMER_RESURRECTION_CONFIG, BSRoformer

        want_cuda = (
            (not self._force_cpu)
            and self._config.device.startswith("cuda")
            and torch.cuda.is_available()
        )
        self._device = self._config.device if want_cuda else "cpu"
        self.uses_gpu_vram = self._device.startswith("cuda")
        if (not self._force_cpu) and self._config.device.startswith("cuda") and not want_cuda:
            logger.warning("未检测到可用 CUDA，BS-RoFormer 将回退到 CPU 模式。")

        dl_progress: Callable[[float, str], None] | None = None
        if on_progress is not None:
            on_progress(0.01, "正在准备 BS-RoFormer 歌姬人声增强模型...")

            def _map_dl_progress(ratio: float, msg: str) -> None:
                clamped = max(0.0, min(1.0, ratio))
                on_progress(0.01 + 0.04 * clamped, msg)

            dl_progress = _map_dl_progress

        ckpt_path = ensure_roformer_model_cached(
            "bs_roformer",
            data_dir=self._data_dir,
            use_cn_mirror=self._use_cn_mirror,
            on_progress=dl_progress,
        )

        if on_progress is not None:
            on_progress(0.05, "正在载入 BS-RoFormer 模型权重到内存...")

        logger.info("正在加载 BS-RoFormer 模型 %s (%s)...", ckpt_path.name, self._device)
        model = BSRoformer(**BS_ROFORMER_RESURRECTION_CONFIG)
        raw_state = torch.load(ckpt_path, map_location="cpu", weights_only=False)
        if (
            isinstance(raw_state, dict)
            and "state_dict" in raw_state
            and isinstance(raw_state["state_dict"], dict)
        ):
            state_dict = raw_state["state_dict"]
        else:
            state_dict = raw_state
        model.load_state_dict(state_dict, strict=True)
        model.to(self._device)
        model.eval()
        self._model = model

    def separate(
        self,
        input_audio: str | Path,
        output_dir: str | Path,
        *,
        bitrate: str = "128k",
        on_progress: Callable[[float, str], None] | None = None,
    ) -> SeparationResult:
        """使用 BS-RoFormer 分离人声，并通过 original - vocals 生成严格相位对齐伴奏轨。"""
        import torch

        from core.bs_roformer import (
            BS_ROFORMER_RESURRECTION_CONFIG,
            separate_waveform_bs_roformer,
        )

        self._ensure_loaded(on_progress=on_progress)
        assert self._model is not None

        out_dir = Path(output_dir)
        out_dir.mkdir(parents=True, exist_ok=True)

        if on_progress:
            on_progress(0.06, "正在解码源音频...")

        sr = int(BS_ROFORMER_RESURRECTION_CONFIG["sample_rate"])
        chunk_size = int(getattr(self._model, "chunk_size", BS_ROFORMER_RESURRECTION_CONFIG["chunk_size"]))
        num_overlap = int(getattr(self._model, "num_overlap", BS_ROFORMER_RESURRECTION_CONFIG["num_overlap"]))

        audio_np, _ = decode_audio_to_float32(
            input_audio, sample_rate=sr, channels=2, ffmpeg_path=self._ffmpeg_path
        )

        if on_progress:
            on_progress(0.12, f"正在使用 {self._device.upper()} (BS-RoFormer) 分离歌姬人声与伴奏...")

        def _on_chunk_progress(fraction: float) -> None:
            if on_progress is not None:
                clamped = max(0.0, min(1.0, fraction))
                on_progress(
                    0.12 + 0.63 * clamped,
                    f"BS-RoFormer 人声分离进度 {int(round(clamped * 100))}%...",
                )

        vocals_np = separate_waveform_bs_roformer(
            self._model,
            audio_np,
            device=self._device,
            chunk_size=chunk_size,
            num_overlap=num_overlap,
            use_amp=self._device.startswith("cuda"),
            on_progress=_on_chunk_progress,
        )

        # 严格相位对齐：伴奏轨由原曲减去人声得到，确保 vocals + instrumental == original
        inst_np = (audio_np - vocals_np).astype(np.float32, copy=False)

        if self._device.startswith("cuda") and torch.cuda.is_available():
            torch.cuda.empty_cache()

        if on_progress:
            on_progress(0.78, "正在执行双轨同增益响度归一化并编码 Opus...")

        vocals_norm, inst_norm, gain_db = normalize_dual_tracks(vocals_np, inst_np, sample_rate=sr)

        vocals_opus = encode_float32_to_opus(
            vocals_norm,
            out_dir / "vocals.opus",
            sample_rate=sr,
            bitrate=bitrate,
            ffmpeg_path=self._ffmpeg_path,
        )
        instrumental_opus = encode_float32_to_opus(
            inst_norm,
            out_dir / "instrumental.opus",
            sample_rate=sr,
            bitrate=bitrate,
            ffmpeg_path=self._ffmpeg_path,
        )

        info = probe_audio_info(vocals_opus, ffmpeg_path=self._ffmpeg_path)
        if on_progress:
            on_progress(1.0, f"BS-RoFormer 人声与伴奏分离完成（统一增益 {gain_db:+.1f} dB）")

        return SeparationResult(
            vocals_opus=vocals_opus,
            instrumental_opus=instrumental_opus,
            vocals_wav_for_whisper=None,
            duration_ms=info["duration_ms"],
            audio_mode="dual",
            original_opus=None,
            applied_gain_db=gain_db,
        )

    def unload(self) -> None:
        """卸载 BS-RoFormer 模型并彻底释放 GPU 显存。"""
        if self._model is not None:
            del self._model
            self._model = None
        gc.collect()
        try:
            import torch

            if torch.cuda.is_available():
                torch.cuda.empty_cache()
                torch.cuda.ipc_collect()
        except Exception:
            pass


class LocalONNXDirectMLSeparator:
    """Windows 通用 GPU (DirectML / ONNX Runtime) 本地人声分离后端。

    模型缓存路径严格外置至 `{data_dir}/models/onnx/`，严禁写入 C 盘默认目录。
    支持：
    - 4 轨输出模型 [1, 4, 2, N]（标准 Demucs 顺序: drums, bass, other, vocals）
    - 2 轨输出模型 [1, 2, 2, N]（[vocals, instrumental]）
    - 单人声输出模型 [1, 2, N]（自动由 mix - vocals 还原相位对齐伴奏轨）
    """

    def __init__(
        self,
        config: DemucsConfig,
        *,
        data_dir: str | Path,
        ffmpeg_path: str = "",
        sample_rate: int = 44100,
        chunk_samples: int = 44100 * 6,
        overlap_ratio: float = 0.25,
        session_factory: Callable[[Path, list[str]], Any] | None = None,
    ) -> None:
        self._config = config
        self._data_dir = Path(data_dir)
        self._ffmpeg_path = ffmpeg_path
        self._sample_rate = sample_rate
        self._chunk_samples = max(4096, chunk_samples)
        self._overlap_ratio = min(0.5, max(0.0, overlap_ratio))
        self._session_factory = session_factory
        self._session: Any = None
        self._active_provider: str = "CPUExecutionProvider"
        self.uses_gpu_vram: bool = True

    def resolve_model_path(self) -> Path:
        """解析外置 ONNX 分离模型路径（优先 config.onnx_model_path，其次 {data_dir}/models/onnx/）。"""
        if self._config.onnx_model_path.strip():
            configured = Path(self._config.onnx_model_path.strip())
            if configured.is_file():
                return configured
            raise FileNotFoundError(
                f"配置的 ONNX 分离模型文件不存在: {configured}。"
                f"请将模型放入 {get_model_cache_paths(self._data_dir).onnx_dir} 或更新 config.json。"
            )

        onnx_dir = get_model_cache_paths(self._data_dir).onnx_dir
        onnx_dir.mkdir(parents=True, exist_ok=True)
        candidates = sorted(onnx_dir.glob("*.onnx"))
        if not candidates:
            raise FileNotFoundError(
                f"未在 {onnx_dir} 找到 DirectML 人声分离 ONNX 模型（*.onnx）。"
                "请将 Demucs / UVR ONNX 模型文件放置于该目录，或改用 local_cpu / cloud_full / lite_single 档位。"
            )
        # 优先匹配名称包含 demucs 或 vocal 的模型
        for p in candidates:
            low = p.name.lower()
            if "demucs" in low or "vocal" in low:
                return p
        return candidates[0]

    def _ensure_loaded(self) -> None:
        if self._session is not None:
            return
        model_path = self.resolve_model_path()

        if self._session_factory is not None:
            providers = ["DmlExecutionProvider", "CPUExecutionProvider"]
            self._session = self._session_factory(model_path, providers)
            self._active_provider = "DmlExecutionProvider"
            self._validate_session_contract(model_path)
            return

        import onnxruntime as ort

        avail = ort.get_available_providers()
        if "DmlExecutionProvider" not in avail:
            # 严禁静默回退 CPU 并虚报 GPU：明确报错并引导用户改用 local_cpu
            raise RuntimeError(
                "当前环境的 onnxruntime 未提供 DmlExecutionProvider（可用: "
                f"{avail}），local_directml 档位无法使用 GPU 加速。"
                "请运行 setup_env.bat directml 重新安装 onnxruntime-directml，"
                "或改用 local_cpu（100% 稳定兜底）/ cloud_full / lite_single 档位。"
            )

        sess_options = ort.SessionOptions()
        # DirectML 官方要求：关闭内存模式并使用顺序执行
        sess_options.enable_mem_pattern = False
        sess_options.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL

        logger.info("正在加载 DirectML ONNX 分离模型: %s", model_path)
        self._session = ort.InferenceSession(
            str(model_path),
            sess_options=sess_options,
            providers=["DmlExecutionProvider", "CPUExecutionProvider"],
        )
        active = self._session.get_providers()
        self._active_provider = active[0] if active else "CPUExecutionProvider"
        if self._active_provider != "DmlExecutionProvider":
            self._session = None
            raise RuntimeError(
                f"DirectML 初始化失败，ONNX Runtime 实际使用 {self._active_provider}（已拒绝静默回退 CPU）。"
                "请更新显卡驱动或改用 local_cpu 档位。"
            )
        self.uses_gpu_vram = True
        self._validate_session_contract(model_path)

    def _validate_session_contract(self, model_path: Path) -> None:
        """校验模型输入契约：必须是单个 (batch, 2, samples) 波形输入；固定长度模型自动对齐分块长度。"""
        inputs = list(self._session.get_inputs())
        if len(inputs) != 1:
            names = [getattr(i, "name", "?") for i in inputs]
            self._session = None
            raise RuntimeError(
                f"ONNX 模型 {model_path.name} 需要 {len(inputs)} 个输入 {names}，"
                "当前 local_directml 仅支持「单波形输入 [1, 2, samples] → 波形输出」的 Demucs ONNX 模型"
                "（含频谱输入的 htdemucs 导出版或 MDX/UVR 需 STFT 预处理的模型不被支持）。"
                "请更换模型或改用 local_cpu 档位。"
            )
        shape = list(getattr(inputs[0], "shape", None) or [])
        if not shape:
            return  # 模型未暴露静态形状信息，按动态长度处理
        if len(shape) != 3:
            self._session = None
            raise RuntimeError(
                f"ONNX 模型 {model_path.name} 输入形状 {shape} 不符合 [batch, 2, samples] 契约，"
                "请更换模型或改用 local_cpu 档位。"
            )
        channels = shape[1]
        if isinstance(channels, int) and channels != 2:
            self._session = None
            raise RuntimeError(
                f"ONNX 模型 {model_path.name} 要求 {channels} 声道输入，本引擎固定喂入双声道。"
            )
        fixed_len = shape[2]
        if isinstance(fixed_len, int) and fixed_len > 0:
            # 固定长度模型：分块长度必须与模型一致
            self._chunk_samples = fixed_len

    def _run_chunk(self, chunk: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        """对单个 (2, L) 片段执行 ONNX 推理并返回 (vocals, instrumental)。

        伴奏统一采用 chunk - vocals，保证相位对齐且不丢失吉他/钢琴等额外轨道。
        """
        assert self._session is not None
        input_name = self._session.get_inputs()[0].name
        inp = chunk[np.newaxis, :, :].astype(np.float32, copy=False)
        outputs = self._session.run(None, {input_name: inp})
        out = np.asarray(outputs[0], dtype=np.float32)

        if out.ndim == 4:
            # shape: (1, num_sources, channels, samples)
            sources = out[0]
            if sources.shape[0] >= 4:
                # 标准 Demucs 顺序: drums, bass, other, vocals, (guitar, piano)
                vocals = sources[3]
            else:
                vocals = sources[0]
        elif out.ndim == 3:
            # shape: (1, channels, samples) -> 纯人声
            vocals = out[0]
        else:
            raise RuntimeError(f"不支持的 ONNX 分离模型输出维度: shape={out.shape}")

        length = chunk.shape[1]
        vocals = vocals[:, :length]
        instrumental = chunk[:, : vocals.shape[1]] - vocals
        return vocals, instrumental


    def separate(
        self,
        input_audio: str | Path,
        output_dir: str | Path,
        *,
        bitrate: str = "128k",
        on_progress: Callable[[float, str], None] | None = None,
    ) -> SeparationResult:
        """使用 DirectML ONNX 分块重叠推理分离双轨，并执行同增益响度归一化。"""
        self._ensure_loaded()
        out_dir = Path(output_dir)
        out_dir.mkdir(parents=True, exist_ok=True)

        if on_progress:
            on_progress(0.05, "正在解码源音频...")

        sr = self._sample_rate
        wav_np, _ = decode_audio_to_float32(
            input_audio, sample_rate=sr, channels=2, ffmpeg_path=self._ffmpeg_path
        )
        total_samples = wav_np.shape[1]
        chunk_len = self._chunk_samples
        overlap = int(round(chunk_len * self._overlap_ratio))
        step = max(1, chunk_len - overlap)

        vocals_acc = np.zeros_like(wav_np, dtype=np.float32)
        inst_acc = np.zeros_like(wav_np, dtype=np.float32)
        weight_acc = np.zeros((1, total_samples), dtype=np.float32)

        # 三角淡入淡出窗，保证重叠拼接平滑无爆音
        if overlap > 0:
            win = np.ones(chunk_len, dtype=np.float32)
            fade = np.linspace(0.0, 1.0, overlap, dtype=np.float32)
            win[:overlap] = fade
            win[-overlap:] = fade[::-1]
        else:
            win = np.ones(chunk_len, dtype=np.float32)

        starts = list(range(0, max(1, total_samples), step))
        total_chunks = len(starts)

        if on_progress:
            on_progress(0.15, f"正在使用 {self._active_provider} 分离人声与伴奏...")

        for idx, start in enumerate(starts):
            end = min(total_samples, start + chunk_len)
            seg = wav_np[:, start:end]
            actual_len = seg.shape[1]
            if actual_len < chunk_len:
                padded = np.zeros((2, chunk_len), dtype=np.float32)
                padded[:, :actual_len] = seg
            else:
                padded = seg

            v_chunk, i_chunk = self._run_chunk(padded)
            w = win[:actual_len]
            if idx == 0:
                w = w.copy()
                w[: min(overlap, actual_len)] = 1.0
            if end == total_samples:
                w = w.copy()
                w[max(0, actual_len - overlap) :] = 1.0

            vocals_acc[:, start:end] += v_chunk[:, :actual_len] * w
            inst_acc[:, start:end] += i_chunk[:, :actual_len] * w
            weight_acc[:, start:end] += w

            if on_progress:
                ratio = 0.15 + 0.60 * ((idx + 1) / total_chunks)
                on_progress(ratio, f"DirectML 分离进度 ({idx + 1}/{total_chunks})...")

        weight_acc = np.maximum(weight_acc, 1e-6)
        vocals_np = vocals_acc / weight_acc
        inst_np = inst_acc / weight_acc

        if on_progress:
            on_progress(0.80, "正在执行双轨同增益响度归一化并编码 Opus...")

        vocals_norm, inst_norm, gain_db = normalize_dual_tracks(vocals_np, inst_np, sample_rate=sr)
        vocals_opus = encode_float32_to_opus(
            vocals_norm,
            out_dir / "vocals.opus",
            sample_rate=sr,
            bitrate=bitrate,
            ffmpeg_path=self._ffmpeg_path,
        )
        instrumental_opus = encode_float32_to_opus(
            inst_norm,
            out_dir / "instrumental.opus",
            sample_rate=sr,
            bitrate=bitrate,
            ffmpeg_path=self._ffmpeg_path,
        )

        info = probe_audio_info(vocals_opus, ffmpeg_path=self._ffmpeg_path)
        if on_progress:
            on_progress(1.0, f"DirectML 人声分离完成（统一增益 {gain_db:+.1f} dB）")

        return SeparationResult(
            vocals_opus=vocals_opus,
            instrumental_opus=instrumental_opus,
            vocals_wav_for_whisper=None,
            duration_ms=info["duration_ms"],
            audio_mode="dual",
            original_opus=None,
            applied_gain_db=gain_db,
        )

    def unload(self) -> None:
        if self._session is not None:
            del self._session
            self._session = None
        gc.collect()


class CloudSeparationBackend:
    """全云端人声分离后端（Replicate REST API 适配器），零本地模型与显存占用。"""

    uses_gpu_vram: bool = False

    def __init__(
        self,
        config: CloudAudioConfig,
        *,
        ffmpeg_path: str = "",
        http_client: httpx.Client | None = None,
        poll_interval: float = 1.5,
    ) -> None:
        self._config = config
        self._ffmpeg_path = ffmpeg_path
        self._http_client = http_client
        self._poll_interval = poll_interval

    def separate(
        self,
        input_audio: str | Path,
        output_dir: str | Path,
        *,
        bitrate: str = "128k",
        on_progress: Callable[[float, str], None] | None = None,
    ) -> SeparationResult:
        if not self._config.replicate_api_token.strip():
            raise ValueError(
                "未配置云端人声分离 Token（cloud_audio.replicate_api_token 或环境变量 REPLICATE_API_TOKEN）。"
            )

        out_dir = Path(output_dir)
        out_dir.mkdir(parents=True, exist_ok=True)
        src = Path(input_audio)

        if on_progress:
            on_progress(0.08, "正在上传音频至云端分离服务 (Replicate)...")

        headers = {
            "Authorization": f"Bearer {self._config.replicate_api_token}",
            "Content-Type": "application/json",
        }
        api_base = self._config.replicate_api_base.rstrip("/")
        owns_client = self._http_client is None
        client = self._http_client or httpx.Client(timeout=self._config.timeout_seconds)

        try:
            # 使用 Replicate Files API 上传（multipart），避免大文件 base64 data URI 超限失败
            with open(src, "rb") as audio_fh:
                upload_resp = client.post(
                    f"{api_base}/files",
                    headers={"Authorization": headers["Authorization"]},
                    files={"content": (src.name, audio_fh, "application/octet-stream")},
                )
            upload_resp.raise_for_status()
            upload_json = upload_resp.json()
            audio_url = (upload_json.get("urls") or {}).get("get") or upload_json.get("url")
            if not audio_url:
                raise RuntimeError(f"Replicate Files API 响应缺少文件地址: {sorted(upload_json)}")

            create_resp = client.post(
                f"{api_base}/predictions",
                headers=headers,
                json={
                    "version": self._config.replicate_model_version,
                    "input": {
                        "audio": audio_url,
                        "stem": "vocals",
                    },
                },
            )
            create_resp.raise_for_status()
            pred = create_resp.json()

            status = pred.get("status", "")
            poll_url = pred.get("urls", {}).get("get") or f"{api_base}/predictions/{pred.get('id', '')}"
            deadline = time.monotonic() + self._config.timeout_seconds

            while status not in {"succeeded", "failed", "canceled"}:
                if time.monotonic() > deadline:
                    raise TimeoutError("云端人声分离超时，请稍后重试或检查网络。")
                if on_progress:
                    on_progress(0.35, f"云端人声分离处理中（状态：{status or 'starting'}）...")
                time.sleep(self._poll_interval)
                poll_resp = client.get(poll_url, headers=headers)
                poll_resp.raise_for_status()
                pred = poll_resp.json()
                status = pred.get("status", "")

            if status != "succeeded":
                raise RuntimeError(f"云端人声分离失败 (status={status}): {pred.get('error')}")

            output = pred.get("output") or {}
            vocals_url = output.get("vocals")
            inst_url = output.get("no_vocals") or output.get("instrumental") or output.get("other")
            if not vocals_url or not inst_url:
                raise RuntimeError(f"云端分离响应缺少 vocals/no_vocals 地址: {output}")

            if on_progress:
                on_progress(0.65, "正在下载云端分离音轨...")

            tmp_vocals = out_dir / "_cloud_vocals.bin"
            tmp_inst = out_dir / "_cloud_inst.bin"
            v_resp = client.get(vocals_url)
            v_resp.raise_for_status()
            tmp_vocals.write_bytes(v_resp.content)

            i_resp = client.get(inst_url)
            i_resp.raise_for_status()
            tmp_inst.write_bytes(i_resp.content)

            if on_progress:
                on_progress(0.82, "正在执行双轨同增益响度归一化并编码 Opus...")

            sr = 44100
            vocals_np, _ = decode_audio_to_float32(
                tmp_vocals, sample_rate=sr, channels=2, ffmpeg_path=self._ffmpeg_path
            )
            inst_np, _ = decode_audio_to_float32(
                tmp_inst, sample_rate=sr, channels=2, ffmpeg_path=self._ffmpeg_path
            )
            min_len = min(vocals_np.shape[1], inst_np.shape[1])
            vocals_np = vocals_np[:, :min_len]
            inst_np = inst_np[:, :min_len]

            vocals_norm, inst_norm, gain_db = normalize_dual_tracks(vocals_np, inst_np, sample_rate=sr)
            vocals_opus = encode_float32_to_opus(
                vocals_norm,
                out_dir / "vocals.opus",
                sample_rate=sr,
                bitrate=bitrate,
                ffmpeg_path=self._ffmpeg_path,
            )
            instrumental_opus = encode_float32_to_opus(
                inst_norm,
                out_dir / "instrumental.opus",
                sample_rate=sr,
                bitrate=bitrate,
                ffmpeg_path=self._ffmpeg_path,
            )

            for tmp_file in (tmp_vocals, tmp_inst):
                try:
                    tmp_file.unlink()
                except OSError:
                    pass

            info = probe_audio_info(vocals_opus, ffmpeg_path=self._ffmpeg_path)
            if on_progress:
                on_progress(1.0, f"云端人声分离完成（统一增益 {gain_db:+.1f} dB）")

            return SeparationResult(
                vocals_opus=vocals_opus,
                instrumental_opus=instrumental_opus,
                vocals_wav_for_whisper=None,
                duration_ms=info["duration_ms"],
                audio_mode="dual",
                original_opus=None,
                applied_gain_db=gain_db,
            )
        finally:
            if owns_client:
                client.close()

    def unload(self) -> None:
        return None


class SkipSeparationBackend:
    """极简零模型单轨体验后端 (lite_single)：跳过人声分离，直接响度归一化导出 original.opus。"""

    uses_gpu_vram: bool = False

    def __init__(self, ffmpeg_path: str = "") -> None:
        self._ffmpeg_path = ffmpeg_path

    def separate(
        self,
        input_audio: str | Path,
        output_dir: str | Path,
        *,
        bitrate: str = "128k",
        on_progress: Callable[[float, str], None] | None = None,
    ) -> SeparationResult:
        out_dir = Path(output_dir)
        out_dir.mkdir(parents=True, exist_ok=True)

        if on_progress:
            on_progress(0.20, "极简单轨模式：正在解码并执行响度归一化...")

        sr = 48000
        audio_np, _ = decode_audio_to_float32(
            input_audio, sample_rate=sr, channels=2, ffmpeg_path=self._ffmpeg_path
        )
        norm_audio, gain_db = normalize_single_track(audio_np, sample_rate=sr)

        if on_progress:
            on_progress(0.75, "正在编码单轨 original.opus...")

        original_opus = encode_float32_to_opus(
            norm_audio,
            out_dir / "original.opus",
            sample_rate=sr,
            bitrate=bitrate,
            ffmpeg_path=self._ffmpeg_path,
        )
        info = probe_audio_info(original_opus, ffmpeg_path=self._ffmpeg_path)

        if on_progress:
            on_progress(1.0, f"单轨音频处理完成（增益 {gain_db:+.1f} dB）")

        return SeparationResult(
            vocals_opus=None,
            instrumental_opus=None,
            vocals_wav_for_whisper=None,
            duration_ms=info["duration_ms"],
            audio_mode="single",
            original_opus=original_opus,
            applied_gain_db=gain_db,
        )

    def unload(self) -> None:
        return None


def create_separation_backend(
    config: EngineConfig,
    *,
    data_dir: str | Path,
    audio_profile: str | None = None,
    use_cn_mirror: bool = True,
) -> SeparationBackend:
    """根据 audio_profile 与 demucs.model_name 创建对应的人声分离后端实例。"""
    profile = audio_profile or config.audio_profile
    if profile == "local_cuda":
        if config.demucs.model_name == "bs_roformer":
            return BSRoformerSeparator(
                config.demucs,
                ffmpeg_path=config.ffmpeg_path,
                force_cpu=False,
                use_cn_mirror=use_cn_mirror,
                data_dir=data_dir,
            )
        return DemucsSeparator(
            config.demucs,
            ffmpeg_path=config.ffmpeg_path,
            force_cpu=False,
            use_cn_mirror=use_cn_mirror,
        )
    if profile == "local_cpu":
        if config.demucs.model_name == "bs_roformer":
            return BSRoformerSeparator(
                config.demucs,
                ffmpeg_path=config.ffmpeg_path,
                force_cpu=True,
                use_cn_mirror=use_cn_mirror,
                data_dir=data_dir,
            )
        return DemucsSeparator(
            config.demucs,
            ffmpeg_path=config.ffmpeg_path,
            force_cpu=True,
            use_cn_mirror=use_cn_mirror,
        )
    if profile == "local_directml":
        return LocalONNXDirectMLSeparator(
            config.demucs, data_dir=data_dir, ffmpeg_path=config.ffmpeg_path
        )
    if profile == "cloud_full":
        return CloudSeparationBackend(config.cloud_audio, ffmpeg_path=config.ffmpeg_path)
    if profile == "lite_single":
        return SkipSeparationBackend(ffmpeg_path=config.ffmpeg_path)
    raise ValueError(f"不支持的 audio_profile: {profile}")
