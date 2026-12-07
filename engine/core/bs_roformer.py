"""BS-RoFormer 歌姬 / 二次元人声增强分离引擎纯 PyTorch 推理实现。

严格兼容 BS-Roformer-Resurrection.ckpt（195MB，699 个张量，strict=True 0 missing / 0 unexpected），
仅依赖项目已有的 torch / einops / numpy，不引入任何额外第三方依赖。
"""

from __future__ import annotations

from collections.abc import Callable
from typing import Any

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from einops import rearrange, repeat

# BS-Roformer-Resurrection 默认架构与推理参数配置：
# - 62 段频带总和 = 2*24 + 4*12 + 12*8 + 24*8 + 48*8 + 128 + 129 = 1025 (= stft_n_fft // 2 + 1)
# - chunk_size=352800 (8s @ 44.1kHz) + num_overlap=2，确保 8GB 显存峰值 < 2GB 且无缝拼接
BS_ROFORMER_RESURRECTION_CONFIG: dict[str, Any] = {
    "sample_rate": 44100,
    "chunk_size": 352800,
    "num_overlap": 2,
    "dim": 256,
    "depth": 12,
    "stereo": True,
    "num_stems": 1,
    "time_transformer_depth": 1,
    "freq_transformer_depth": 1,
    "dim_head": 64,
    "heads": 8,
    "freqs_per_bands": (
        (2,) * 24
        + (4,) * 12
        + (12,) * 8
        + (24,) * 8
        + (48,) * 8
        + (128, 129)
    ),
    "stft_n_fft": 2048,
    "stft_hop_length": 512,
    "stft_win_length": 2048,
    "stft_normalized": False,
    "mask_estimator_depth": 2,
    "mlp_expansion_factor": 4,
}


class RMSNorm(nn.Module):
    """带可学习缩放参数 gamma 的 L2 归一化层（匹配 checkpoint 中 *.gamma）。"""

    def __init__(self, dim: int) -> None:
        super().__init__()
        self.scale = dim**0.5
        self.gamma = nn.Parameter(torch.ones(dim))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return F.normalize(x, dim=-1) * self.scale * self.gamma


def _rotate_half(x: torch.Tensor) -> torch.Tensor:
    x = rearrange(x, "... (d r) -> ... d r", r=2)
    x1, x2 = x.unbind(dim=-1)
    x = torch.stack((-x2, x1), dim=-1)
    return rearrange(x, "... d r -> ... (d r)")


class RotaryEmbedding(nn.Module):
    """旋转位置编码（RoPE），与 rotary_embedding_torch 权重 key 与数值 100% 等价。"""

    def __init__(self, dim: int, theta: float = 10000.0) -> None:
        super().__init__()
        freqs = 1.0 / (theta ** (torch.arange(0, dim, 2)[: (dim // 2)].float() / dim))
        self.freqs = nn.Parameter(freqs, requires_grad=False)

    def rotate_queries_or_keys(self, x: torch.Tensor) -> torch.Tensor:
        # x shape: (..., seq_len, dim_head)
        seq_len = x.shape[-2]
        t = torch.arange(seq_len, device=x.device, dtype=torch.float32)
        freqs = torch.einsum("..., f -> ... f", t, self.freqs.float())
        freqs = repeat(freqs, "... n -> ... (n r)", r=2)
        cos = freqs.cos().to(dtype=x.dtype)
        sin = freqs.sin().to(dtype=x.dtype)

        rot_dim = freqs.shape[-1]
        if rot_dim == x.shape[-1]:
            return (x * cos) + (_rotate_half(x) * sin)
        x_rot, x_pass = x[..., :rot_dim], x[..., rot_dim:]
        x_rot = (x_rot * cos) + (_rotate_half(x_rot) * sin)
        return torch.cat((x_rot, x_pass), dim=-1)


class Attention(nn.Module):
    """带 RoPE 与每头 Sigmoid 门控的多头自注意力层。"""

    def __init__(
        self,
        dim: int,
        heads: int = 8,
        dim_head: int = 64,
        dropout: float = 0.0,
        rotary_embed: RotaryEmbedding | None = None,
    ) -> None:
        super().__init__()
        self.heads = heads
        self.dim_head = dim_head
        dim_inner = heads * dim_head

        self.rotary_embed = rotary_embed
        self.norm = RMSNorm(dim)
        self.to_qkv = nn.Linear(dim, dim_inner * 3, bias=False)
        self.to_gates = nn.Linear(dim, heads)
        self.to_out = nn.Sequential(
            nn.Linear(dim_inner, dim, bias=False),
            nn.Dropout(dropout),
        )

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        x = self.norm(x)
        q, k, v = rearrange(
            self.to_qkv(x),
            "b n (qkv h d) -> qkv b h n d",
            qkv=3,
            h=self.heads,
        )
        if self.rotary_embed is not None:
            q = self.rotary_embed.rotate_queries_or_keys(q)
            k = self.rotary_embed.rotate_queries_or_keys(k)

        out = F.scaled_dot_product_attention(q, k, v)
        gates = self.to_gates(x)
        out = out * rearrange(gates, "b n h -> b h n 1").sigmoid()
        out = rearrange(out, "b h n d -> b n (h d)")
        return self.to_out(out)


class FeedForward(nn.Module):
    """RMSNorm + GELU 前馈网络。"""

    def __init__(self, dim: int, mult: int = 4, dropout: float = 0.0) -> None:
        super().__init__()
        dim_inner = int(dim * mult)
        self.net = nn.Sequential(
            RMSNorm(dim),
            nn.Linear(dim, dim_inner),
            nn.GELU(),
            nn.Dropout(dropout),
            nn.Linear(dim_inner, dim),
            nn.Dropout(dropout),
        )

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return self.net(x)


class Transformer(nn.Module):
    """轴向 Transformer 块（用于时间轴或频带轴交替建模）。"""

    def __init__(
        self,
        dim: int,
        depth: int = 1,
        heads: int = 8,
        dim_head: int = 64,
        dropout: float = 0.0,
    ) -> None:
        super().__init__()
        self.layers = nn.ModuleList([])
        for _ in range(depth):
            self.layers.append(
                nn.ModuleList(
                    [
                        Attention(
                            dim=dim,
                            heads=heads,
                            dim_head=dim_head,
                            dropout=dropout,
                            rotary_embed=RotaryEmbedding(dim=dim_head),
                        ),
                        FeedForward(dim=dim, mult=4, dropout=dropout),
                    ]
                )
            )

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        for attn, ff in self.layers:
            x = attn(x) + x
            x = ff(x) + x
        return x


class BandSplit(nn.Module):
    """按非均匀子带切分复数 STFT 特征并投影至统一隐空间。"""

    def __init__(self, dim: int, dim_inputs: tuple[int, ...]) -> None:
        super().__init__()
        self.dim_inputs = dim_inputs
        self.to_features = nn.ModuleList(
            [
                nn.Sequential(
                    RMSNorm(dim_in),
                    nn.Linear(dim_in, dim),
                )
                for dim_in in dim_inputs
            ]
        )

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        splits = x.split(self.dim_inputs, dim=-1)
        outs = [to_f(split_x) for split_x, to_f in zip(splits, self.to_features)]
        return torch.stack(outs, dim=-2)


def _build_mlp(
    dim_in: int,
    dim_out: int,
    dim_hidden: int,
    depth: int = 2,
) -> nn.Sequential:
    dims = (dim_in, *((dim_hidden,) * (depth - 1)), dim_out)
    layers: list[nn.Module] = []
    for idx, (in_d, out_d) in enumerate(zip(dims[:-1], dims[1:])):
        layers.append(nn.Linear(in_d, out_d))
        if idx < len(dims) - 2:
            layers.append(nn.Tanh())
    return nn.Sequential(*layers)


class MaskEstimator(nn.Module):
    """子带复数掩码估计器（MLP + GLU）。"""

    def __init__(
        self,
        dim: int,
        dim_inputs: tuple[int, ...],
        depth: int = 2,
        mlp_expansion_factor: int = 4,
    ) -> None:
        super().__init__()
        dim_hidden = dim * mlp_expansion_factor
        self.to_freqs = nn.ModuleList(
            [
                nn.Sequential(
                    _build_mlp(
                        dim_in=dim,
                        dim_out=dim_in * 2,
                        dim_hidden=dim_hidden,
                        depth=depth,
                    ),
                    nn.GLU(dim=-1),
                )
                for dim_in in dim_inputs
            ]
        )

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        bands = x.unbind(dim=-2)
        outs = [fn(band_x) for band_x, fn in zip(bands, self.to_freqs)]
        return torch.cat(outs, dim=-1)


class BSRoformer(nn.Module):
    """Band-Split RoFormer 音频源分离网络。"""

    def __init__(
        self,
        *,
        dim: int = 256,
        depth: int = 12,
        stereo: bool = True,
        num_stems: int = 1,
        time_transformer_depth: int = 1,
        freq_transformer_depth: int = 1,
        dim_head: int = 64,
        heads: int = 8,
        freqs_per_bands: tuple[int, ...] = BS_ROFORMER_RESURRECTION_CONFIG["freqs_per_bands"],
        stft_n_fft: int = 2048,
        stft_hop_length: int = 512,
        stft_win_length: int = 2048,
        stft_normalized: bool = False,
        mask_estimator_depth: int = 2,
        mlp_expansion_factor: int = 4,
        dropout: float = 0.0,
        sample_rate: int = 44100,
        chunk_size: int = 352800,
        num_overlap: int = 2,
    ) -> None:
        super().__init__()
        self.stereo = stereo
        self.audio_channels = 2 if stereo else 1
        self.num_stems = num_stems
        self.stft_n_fft = stft_n_fft
        self.stft_hop_length = stft_hop_length
        self.stft_win_length = stft_win_length
        self.stft_normalized = stft_normalized
        self.sample_rate = sample_rate
        self.chunk_size = chunk_size
        self.num_overlap = num_overlap

        expected_freqs = stft_n_fft // 2 + 1
        if sum(freqs_per_bands) != expected_freqs:
            raise ValueError(
                f"freqs_per_bands 总和 ({sum(freqs_per_bands)}) 必须等于 "
                f"stft_n_fft // 2 + 1 ({expected_freqs})"
            )

        freqs_per_bands_with_complex = tuple(
            2 * f * self.audio_channels for f in freqs_per_bands
        )

        self.layers = nn.ModuleList([])
        for _ in range(depth):
            self.layers.append(
                nn.ModuleList(
                    [
                        Transformer(
                            dim=dim,
                            depth=time_transformer_depth,
                            heads=heads,
                            dim_head=dim_head,
                            dropout=dropout,
                        ),
                        Transformer(
                            dim=dim,
                            depth=freq_transformer_depth,
                            heads=heads,
                            dim_head=dim_head,
                            dropout=dropout,
                        ),
                    ]
                )
            )

        self.final_norm = RMSNorm(dim)
        self.band_split = BandSplit(dim=dim, dim_inputs=freqs_per_bands_with_complex)
        self.mask_estimators = nn.ModuleList(
            [
                MaskEstimator(
                    dim=dim,
                    dim_inputs=freqs_per_bands_with_complex,
                    depth=mask_estimator_depth,
                    mlp_expansion_factor=mlp_expansion_factor,
                )
                for _ in range(num_stems)
            ]
        )

    def forward(self, raw_audio: torch.Tensor) -> torch.Tensor:
        squeeze_batch = False
        if raw_audio.ndim == 2:
            raw_audio = raw_audio.unsqueeze(0)
            squeeze_batch = True
        if raw_audio.ndim != 3:
            raise ValueError(
                f"BSRoformer 输入必须是 (channels, samples) 或 (batch, channels, samples)，"
                f"实际 shape={tuple(raw_audio.shape)}"
            )

        batch, channels, orig_samples = raw_audio.shape
        if channels != self.audio_channels:
            raise ValueError(
                f"BSRoformer 期望 {self.audio_channels} 声道输入，实际收到 {channels} 声道"
            )

        device = raw_audio.device
        stft_window = torch.hann_window(
            self.stft_win_length, device=device, dtype=torch.float32
        )
        raw_packed = rearrange(raw_audio, "b s t -> (b s) t")

        # STFT 固定在 float32 下执行，避免 AMP fp16 下 ComplexHalf 异常
        with torch.amp.autocast(device_type=device.type, enabled=False):
            stft_complex_raw = torch.stft(
                raw_packed.float(),
                n_fft=self.stft_n_fft,
                hop_length=self.stft_hop_length,
                win_length=self.stft_win_length,
                window=stft_window,
                normalized=self.stft_normalized,
                return_complex=True,
            )
            stft_repr = torch.view_as_real(stft_complex_raw)

        stft_repr = rearrange(
            stft_repr, "(b s) f t c -> b (f s) t c", b=batch, s=channels
        )
        x = rearrange(stft_repr, "b f t c -> b t (f c)")
        x = self.band_split(x)

        for time_transformer, freq_transformer in self.layers:
            x = rearrange(x, "b t f d -> b f t d")
            b_sz, f_sz, t_sz, _ = x.shape
            x = rearrange(x, "b f t d -> (b f) t d")
            x = time_transformer(x)
            x = rearrange(x, "(b f) t d -> b f t d", b=b_sz, f=f_sz)

            x = rearrange(x, "b f t d -> b t f d")
            x = rearrange(x, "b t f d -> (b t) f d")
            x = freq_transformer(x)
            x = rearrange(x, "(b t) f d -> b t f d", b=b_sz, t=t_sz)

        x = self.final_norm(x)
        masks = torch.stack([fn(x) for fn in self.mask_estimators], dim=1)
        masks = rearrange(masks, "b n t (f c) -> b n f t c", c=2)

        with torch.amp.autocast(device_type=device.type, enabled=False):
            stft_complex = torch.view_as_complex(
                rearrange(stft_repr, "b f t c -> b 1 f t c").float().contiguous()
            )
            masks_complex = torch.view_as_complex(masks.float().contiguous())
            out_stft = rearrange(
                stft_complex * masks_complex,
                "b n (f s) t -> (b n s) f t",
                s=channels,
            )
            recon = torch.istft(
                out_stft,
                n_fft=self.stft_n_fft,
                hop_length=self.stft_hop_length,
                win_length=self.stft_win_length,
                window=stft_window,
                normalized=self.stft_normalized,
                return_complex=False,
                length=orig_samples,
            )

        recon = rearrange(
            recon, "(b n s) t -> b n s t", b=batch, n=self.num_stems, s=channels
        )
        if self.num_stems == 1:
            recon = recon.squeeze(1)
        if squeeze_batch:
            recon = recon.squeeze(0)
        return recon


def separate_waveform_bs_roformer(
    model: BSRoformer,
    audio_np: np.ndarray,
    *,
    device: str | torch.device = "cpu",
    chunk_size: int = 352800,
    num_overlap: int = 2,
    use_amp: bool = True,
    on_progress: Callable[[float], None] | None = None,
) -> np.ndarray:
    """对立体声 float32 波形 (2, total_samples) 执行滑窗重叠拼接推理，返回纯人声波形。"""
    audio = np.asarray(audio_np, dtype=np.float32)
    if audio.ndim == 1:
        audio = np.stack([audio, audio], axis=0)
    if audio.ndim != 2 or audio.shape[0] != 2:
        raise ValueError(f"期望输入立体声波形 (2, samples)，实际 shape={audio.shape}")

    total_samples = audio.shape[1]
    if total_samples == 0:
        if on_progress is not None:
            on_progress(1.0)
        return np.zeros((2, 0), dtype=np.float32)

    chunk_len = max(1, int(chunk_size))
    overlap_factor = max(1, int(num_overlap))
    step = max(1, chunk_len // overlap_factor)
    fade_size = chunk_len // 10
    border = chunk_len - step

    # 对足够长的音频进行首尾镜像填充，消除边界 STFT 效应
    if border > 0 and total_samples > 2 * border:
        padded_audio = np.pad(audio, ((0, 0), (border, border)), mode="reflect")
    else:
        border = 0
        padded_audio = audio

    padded_len = padded_audio.shape[1]
    result_acc = np.zeros((2, padded_len), dtype=np.float32)
    weight_acc = np.zeros((1, padded_len), dtype=np.float32)

    # 线性淡入淡出窗，确保重叠段平滑无缝拼接
    window = np.ones(chunk_len, dtype=np.float32)
    if fade_size > 0 and 2 * fade_size <= chunk_len:
        window[:fade_size] = np.linspace(0.0, 1.0, fade_size, dtype=np.float32)
        window[-fade_size:] = np.linspace(1.0, 0.0, fade_size, dtype=np.float32)

    starts = list(range(0, padded_len, step))
    total_chunks = len(starts)

    torch_device = torch.device(device)
    amp_enabled = bool(use_amp and torch_device.type == "cuda")

    with torch.inference_mode():
        for idx, start in enumerate(starts):
            end = min(padded_len, start + chunk_len)
            seg = padded_audio[:, start:end]
            actual_len = seg.shape[1]

            if actual_len < chunk_len:
                chunk_in = np.zeros((2, chunk_len), dtype=np.float32)
                chunk_in[:, :actual_len] = seg
            else:
                chunk_in = seg

            chunk_tensor = torch.from_numpy(chunk_in).unsqueeze(0).to(torch_device)
            with torch.amp.autocast(
                device_type="cuda",
                dtype=torch.float16,
                enabled=amp_enabled,
            ):
                out_tensor = model(chunk_tensor)

            if out_tensor.ndim == 4:
                out_tensor = out_tensor[:, 0]
            out_chunk = (
                out_tensor[0, :, :actual_len]
                .detach()
                .float()
                .cpu()
                .numpy()
            )

            w = window[:actual_len].copy()
            if start == 0 and fade_size > 0:
                w[: min(fade_size, actual_len)] = 1.0
            if end >= padded_len and fade_size > 0:
                w[max(0, actual_len - fade_size) :] = 1.0

            result_acc[:, start:end] += out_chunk * w
            weight_acc[:, start:end] += w

            if on_progress is not None:
                on_progress(min(1.0, (idx + 1) / total_chunks))

    vocals_padded = result_acc / np.maximum(weight_acc, 1e-8)
    vocals = vocals_padded[:, border : border + total_samples]
    return np.ascontiguousarray(vocals, dtype=np.float32)
