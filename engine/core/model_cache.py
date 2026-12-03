"""模型与词典缓存外置管理（{data_dir}/models/）及国内镜像加速开关。

严守 GEMINI.md 架构红线：
- 所有模型与词典缓存（TORCH_HOME / HF_HOME / ONNX / GGUF / TTS / DICT）必须外置至 {data_dir}/models/，
  严禁写入 C 盘默认用户缓存目录。
- 开启 use_cn_mirror 时自动配置 HF_ENDPOINT，且完全兼容宿主机已有的 HTTP_PROXY / HTTPS_PROXY 系统代理。
"""

from __future__ import annotations

import logging
import os
import shutil
from dataclasses import dataclass
from pathlib import Path

logger = logging.getLogger(__name__)

DEFAULT_HF_CN_MIRROR = "https://hf-mirror.com"


@dataclass(frozen=True)
class ModelCachePaths:
    """外置模型与词典缓存目录集合。"""

    root: Path
    torch_dir: Path
    hf_dir: Path
    hf_hub_dir: Path
    xdg_cache_dir: Path
    onnx_dir: Path
    gguf_dir: Path
    tts_dir: Path
    dict_dir: Path


def get_model_cache_paths(data_dir: str | Path) -> ModelCachePaths:
    """计算 {data_dir}/models/ 下各子目录路径（不修改环境变量）。"""
    root = Path(data_dir).resolve() / "models"
    return ModelCachePaths(
        root=root,
        torch_dir=root / "torch",
        hf_dir=root / "huggingface",
        hf_hub_dir=root / "huggingface" / "hub",
        xdg_cache_dir=root / "cache",
        onnx_dir=root / "onnx",
        gguf_dir=root / "gguf",
        tts_dir=root / "tts",
        dict_dir=root / "dict",
    )


def configure_model_cache(
    data_dir: str | Path,
    *,
    use_cn_mirror: bool = False,
    create_dirs: bool = True,
) -> ModelCachePaths:
    """在加载任何 AI 框架前强制将模型缓存重定向到 {data_dir}/models/，并按需开启国内镜像。"""
    paths = get_model_cache_paths(data_dir)
    if create_dirs:
        for p in (
            paths.root,
            paths.torch_dir,
            paths.hf_dir,
            paths.hf_hub_dir,
            paths.xdg_cache_dir,
            paths.onnx_dir,
            paths.gguf_dir,
            paths.tts_dir,
            paths.dict_dir,
        ):
            p.mkdir(parents=True, exist_ok=True)

    # 强制重定向 PyTorch / HuggingFace / 通用缓存至外部数据盘，严禁污染 C 盘
    os.environ["TORCH_HOME"] = str(paths.torch_dir)
    os.environ["HF_HOME"] = str(paths.hf_dir)
    os.environ["HUGGINGFACE_HUB_CACHE"] = str(paths.hf_hub_dir)
    # HF_HUB_CACHE 优先级高于 HUGGINGFACE_HUB_CACHE 与 HF_HOME：必须同时设置，避免用户系统已有同名变量导致写回 C 盘
    os.environ["HF_HUB_CACHE"] = str(paths.hf_hub_dir)
    os.environ["XDG_CACHE_HOME"] = str(paths.xdg_cache_dir)
    os.environ["UTAE_MODELS_DIR"] = str(paths.root)

    # 国内镜像开关：仅在启用且用户未手动指定自定义 HF_ENDPOINT 时写入，保留系统代理变量不变
    if use_cn_mirror and not os.environ.get("HF_ENDPOINT", "").strip():
        os.environ["HF_ENDPOINT"] = DEFAULT_HF_CN_MIRROR
        logger.info("已启用国内 HuggingFace 镜像加速: %s", DEFAULT_HF_CN_MIRROR)

    return paths


def _dir_size_bytes(path: Path) -> int:
    if not path.exists():
        return 0
    total = 0
    for item in path.rglob("*"):
        if item.is_file():
            try:
                total += item.stat().st_size
            except OSError:
                pass
    return total


def clean_model_cache(data_dir: str | Path) -> dict:
    """清理 {data_dir}/models/ 下所有模型与缓存文件，返回释放空间统计。"""
    paths = get_model_cache_paths(data_dir)
    if not paths.root.exists():
        return {
            "models_dir": str(paths.root),
            "existed": False,
            "freed_bytes": 0,
            "freed_mb": 0.0,
            "removed_entries": [],
        }

    before_bytes = _dir_size_bytes(paths.root)
    removed_entries: list[str] = []
    for child in sorted(paths.root.iterdir()):
        removed_entries.append(child.name)
        if child.is_dir():
            shutil.rmtree(child, ignore_errors=True)
        else:
            try:
                child.unlink()
            except OSError:
                pass

    after_bytes = _dir_size_bytes(paths.root)
    freed = max(0, before_bytes - after_bytes)
    return {
        "models_dir": str(paths.root),
        "existed": True,
        "freed_bytes": freed,
        "freed_mb": round(freed / (1024 * 1024), 2),
        "removed_entries": removed_entries,
    }
