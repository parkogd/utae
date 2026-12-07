"""模型与词典缓存外置管理（{data_dir}/models/）及国内镜像加速开关。

严守 GEMINI.md 架构红线：
- 所有模型与词典缓存（TORCH_HOME / HF_HOME / ONNX / GGUF / TTS / DICT）必须外置至 {data_dir}/models/，
  严禁写入 C 盘默认用户缓存目录。
- 开启 use_cn_mirror 时自动配置 HF_ENDPOINT，且完全兼容宿主机已有的 HTTP_PROXY / HTTPS_PROXY 系统代理。
"""

from __future__ import annotations

import hashlib
import logging
import os
import shutil
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

import httpx

logger = logging.getLogger(__name__)

DEFAULT_HF_CN_MIRROR = "https://hf-mirror.com"

MODELSCOPE_DEMUCS_BASE_URL = (
    "https://modelscope.cn/models/pengzhendong/uvr-demucs/resolve/master/v3_v4_repo"
)
DEMUCS_MODEL_CHECKPOINTS: dict[str, list[tuple[str, str]]] = {
    "htdemucs": [("955717e8-8726e21a.th", "8726e21a")],
    "htdemucs_ft": [
        ("04573f0d-f3cf25b2.th", "f3cf25b2"),
        ("92cfc3b6-ef3bcb9c.th", "ef3bcb9c"),
        ("d12395a8-e57c48e6.th", "e57c48e6"),
        ("f7e0c4bc-ba3fe64a.th", "ba3fe64a"),
    ],
}
MODELSCOPE_ROFORMER_BASE_URL = (
    "https://modelscope.cn/models/GuChenSu/MSST-GUI-backup/resolve/master/%E5%88%86%E7%A6%BB/pretrain"
)
ROFORMER_MODEL_CHECKPOINTS: dict[str, tuple[str, str]] = {
    "bs_roformer": ("BS-Roformer-Resurrection.ckpt", "9dbfe5cb"),
}
MODELSCOPE_WHISPER_REPOS: dict[str, str] = {
    "large-v3-turbo": "pengzhendong/faster-whisper-large-v3-turbo",
    "deepdml/faster-whisper-large-v3-turbo-ct2": "pengzhendong/faster-whisper-large-v3-turbo",
    "medium": "Systran/faster-whisper-medium",
    "small": "Systran/faster-whisper-small",
    "base": "Systran/faster-whisper-base",
}
_MODELSCOPE_WHISPER_SKIP_FILES = {".gitattributes", "README.md", "configuration.json"}
_MIN_MODEL_FILE_BYTES = 1024 * 1024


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
    roformer_dir: Path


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
        roformer_dir=root / "roformer",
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
            paths.roformer_dir,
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


def _is_proxy_error(exc: Exception) -> bool:
    """判断异常是否由失效的本地/系统代理引起。"""
    if isinstance(exc, httpx.ProxyError):
        return True
    msg = str(exc).lower()
    return "proxy" in msg or "10061" in msg


def _build_modelscope_timeout() -> httpx.Timeout:
    return httpx.Timeout(connect=15.0, read=60.0, write=15.0, pool=15.0)


def _fetch_modelscope_json(url: str) -> dict:
    """请求 ModelScope JSON API，遇失效系统代理时自动直连重试一次。"""

    def _attempt(bypass_proxy: bool) -> dict:
        kwargs: dict[str, object] = {
            "follow_redirects": True,
            "timeout": _build_modelscope_timeout(),
        }
        if bypass_proxy:
            kwargs["trust_env"] = False
        with httpx.Client(**kwargs) as client:  # type: ignore[arg-type]
            resp = client.get(url)
            resp.raise_for_status()
            data = resp.json()
            return data if isinstance(data, dict) else {}

    try:
        return _attempt(bypass_proxy=False)
    except Exception as exc:
        if _is_proxy_error(exc):
            logger.warning("请求 %s 遇到系统代理异常，尝试绕过代理直连重试: %s", url, exc)
            return _attempt(bypass_proxy=True)
        raise


def _is_transient_download_error(exc: Exception) -> bool:
    """判断下载异常是否属于可重试的瞬时网络超时/中断错误。"""
    if isinstance(exc, (httpx.TransportError, httpx.StreamError, TimeoutError, OSError)):
        return True
    if isinstance(exc, httpx.HTTPStatusError) and exc.response.status_code >= 500:
        return True
    return False


def _is_whisper_dir_complete(target_dir: Path) -> bool:
    """校验本地 faster-whisper 模型目录是否完整（含权重、配置、分词器与词表）。"""
    model_bin = target_dir / "model.bin"
    return (
        model_bin.is_file()
        and model_bin.stat().st_size > _MIN_MODEL_FILE_BYTES
        and (target_dir / "config.json").is_file()
        and (target_dir / "tokenizer.json").is_file()
        and (
            (target_dir / "vocabulary.txt").is_file()
            or (target_dir / "vocabulary.json").is_file()
        )
    )


def _download_file_stream(
    url: str,
    target_path: Path,
    *,
    expected_sha256_prefix: str | None = None,
    on_bytes: Callable[[int, int], None] | None = None,
) -> int:
    """流式下载单文件到 .part 临时文件，可选校验 SHA256 前缀并原子落盘。"""
    target_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = target_path.with_name(f"{target_path.name}.part")

    def _attempt(bypass_proxy: bool) -> int:
        kwargs: dict[str, object] = {
            "follow_redirects": True,
            "timeout": _build_modelscope_timeout(),
        }
        if bypass_proxy:
            kwargs["trust_env"] = False

        downloaded = 0
        total_bytes = 0
        hasher = hashlib.sha256() if expected_sha256_prefix else None
        last_report = time.monotonic()

        try:
            with httpx.Client(**kwargs) as client:  # type: ignore[arg-type]
                with client.stream("GET", url) as resp:
                    resp.raise_for_status()
                    try:
                        total_bytes = int(resp.headers.get("content-length") or 0)
                    except ValueError:
                        total_bytes = 0

                    with tmp_path.open("wb") as fh:
                        for chunk in resp.iter_bytes():
                            if not chunk:
                                continue
                            fh.write(chunk)
                            if hasher is not None:
                                hasher.update(chunk)
                            downloaded += len(chunk)
                            if on_bytes is not None:
                                now = time.monotonic()
                                if now - last_report >= 0.4:
                                    last_report = now
                                    on_bytes(downloaded, total_bytes)

            if hasher is not None and expected_sha256_prefix:
                digest = hasher.hexdigest().lower()
                if not digest.startswith(expected_sha256_prefix.lower()):
                    raise ValueError(
                        f"文件 {target_path.name} SHA256 校验失败: "
                        f"期望前缀 {expected_sha256_prefix}，实际 {digest[:16]}"
                    )

            os.replace(tmp_path, target_path)
            if on_bytes is not None:
                on_bytes(downloaded, total_bytes or downloaded)
            return downloaded
        except Exception:
            try:
                tmp_path.unlink(missing_ok=True)
            except OSError:
                pass
            raise

    def _run_once() -> int:
        try:
            return _attempt(bypass_proxy=False)
        except Exception as exc:
            if _is_proxy_error(exc):
                logger.warning("下载 %s 遇到系统代理异常，尝试绕过代理直连重试: %s", url, exc)
                return _attempt(bypass_proxy=True)
            raise

    for attempt_idx in range(2):
        try:
            return _run_once()
        except Exception as exc:
            if attempt_idx == 0 and _is_transient_download_error(exc):
                logger.warning("下载 %s 遇到瞬时网络超时/中断，自动重试一次: %s", url, exc)
                continue
            raise
    raise RuntimeError(f"下载失败: {url}")


def ensure_demucs_model_cached(
    model_name: str,
    *,
    use_cn_mirror: bool = True,
    on_progress: Callable[[float, str], None] | None = None,
) -> bool:
    """优先从阿里魔搭国内镜像预下载 Demucs 权重到 TORCH_HOME/hub/checkpoints/。"""
    checkpoints = DEMUCS_MODEL_CHECKPOINTS.get(model_name)
    if not checkpoints:
        return False

    torch_home = Path(os.environ.get("TORCH_HOME") or (Path.home() / ".cache" / "torch"))
    checkpoints_dir = torch_home / "hub" / "checkpoints"
    checkpoints_dir.mkdir(parents=True, exist_ok=True)

    missing: list[tuple[str, str]] = []
    for filename, sha_prefix in checkpoints:
        file_path = checkpoints_dir / filename
        if not (file_path.is_file() and file_path.stat().st_size > _MIN_MODEL_FILE_BYTES):
            missing.append((filename, sha_prefix))

    if not missing:
        return True

    if not use_cn_mirror:
        return False

    total_files = len(missing)
    try:
        for idx, (filename, sha_prefix) in enumerate(missing):
            url = f"{MODELSCOPE_DEMUCS_BASE_URL}/{filename}"
            target_path = checkpoints_dir / filename

            def _on_bytes(done: int, total: int, _idx: int = idx) -> None:
                if on_progress is None:
                    return
                file_ratio = min(1.0, done / total) if total > 0 else 0.0
                ratio = min(1.0, (_idx + file_ratio) / max(1, total_files))
                pct = int(round(ratio * 100))
                done_mb = done / (1024 * 1024)
                total_mb = (total if total > 0 else done) / (1024 * 1024)
                on_progress(
                    ratio,
                    f"正在从国内镜像下载人声分离模型... {pct}% ({done_mb:.1f}/{total_mb:.1f} MB)",
                )

            _download_file_stream(
                url,
                target_path,
                expected_sha256_prefix=sha_prefix,
                on_bytes=_on_bytes,
            )
        return True
    except Exception as exc:
        logger.warning("从国内镜像下载 Demucs 模型 %s 失败，将回退默认源: %s", model_name, exc)
        return False


def ensure_roformer_model_cached(
    model_name: str = "bs_roformer",
    *,
    data_dir: str | Path | None = None,
    use_cn_mirror: bool = True,
    on_progress: Callable[[float, str], None] | None = None,
) -> Path:
    """确保 BS-RoFormer 歌姬人声增强模型权重已缓存至 {models_dir}/roformer/ 并返回本地路径。"""
    checkpoint = ROFORMER_MODEL_CHECKPOINTS.get(model_name)
    if checkpoint is None:
        raise ValueError(
            f"不支持的 RoFormer 模型名称: {model_name}（可用: {sorted(ROFORMER_MODEL_CHECKPOINTS)}）"
        )

    filename, sha_prefix = checkpoint
    if data_dir is not None and str(data_dir).strip():
        roformer_dir = get_model_cache_paths(data_dir).roformer_dir
    elif os.environ.get("UTAE_MODELS_DIR", "").strip():
        roformer_dir = Path(os.environ["UTAE_MODELS_DIR"].strip()) / "roformer"
    else:
        torch_home = Path(os.environ.get("TORCH_HOME") or (Path.home() / ".cache" / "torch"))
        roformer_dir = torch_home.parent / "roformer"

    target_path = roformer_dir / filename
    if target_path.is_file() and target_path.stat().st_size > _MIN_MODEL_FILE_BYTES:
        return target_path

    roformer_dir.mkdir(parents=True, exist_ok=True)
    url = f"{MODELSCOPE_ROFORMER_BASE_URL}/{filename}"

    def _on_bytes(done: int, total: int) -> None:
        if on_progress is None:
            return
        ratio = min(1.0, done / total) if total > 0 else 0.0
        pct = int(round(ratio * 100))
        done_mb = done / (1024 * 1024)
        total_mb = (total if total > 0 else done) / (1024 * 1024)
        source_label = "国内镜像" if use_cn_mirror else "魔搭源"
        on_progress(
            ratio,
            f"正在从{source_label}下载 BS-RoFormer 歌姬人声模型... {pct}% ({done_mb:.1f}/{total_mb:.1f} MB)",
        )

    try:
        _download_file_stream(
            url,
            target_path,
            expected_sha256_prefix=sha_prefix,
            on_bytes=_on_bytes,
        )
    except Exception as exc:
        raise RuntimeError(
            f"下载 BS-RoFormer 人声分离模型 ({filename}) 失败: {exc}。"
            f"请检查网络连接，或手动将 {filename} 放置到 {roformer_dir} 目录。"
        ) from exc

    return target_path


def ensure_whisper_model_cached(
    model_size: str,
    *,
    data_dir: str | Path | None = None,
    use_cn_mirror: bool = True,
    on_progress: Callable[[float, str], None] | None = None,
) -> Path | None:
    """优先从阿里魔搭国内镜像预下载 faster-whisper 模型文件并返回本地目录。"""
    cleaned = model_size.strip()
    if cleaned and Path(cleaned).is_dir():
        return Path(cleaned)

    repo = MODELSCOPE_WHISPER_REPOS.get(cleaned)
    if not repo:
        return None

    safe_name = cleaned.replace("/", "__")
    if data_dir is not None and str(data_dir).strip():
        target_dir = Path(data_dir) / "models" / "whisper" / safe_name
    else:
        base = Path(os.environ.get("HF_HOME") or (Path.home() / ".cache" / "huggingface")).parent
        target_dir = base / "whisper" / safe_name

    if _is_whisper_dir_complete(target_dir):
        return target_dir

    if not use_cn_mirror:
        return None

    api_url = f"https://modelscope.cn/api/v1/models/{repo}/repo/files"
    try:
        payload = _fetch_modelscope_json(api_url)
        data_obj = payload.get("Data")
        if isinstance(data_obj, dict):
            raw_files = data_obj.get("Files") or []
        elif isinstance(data_obj, list):
            raw_files = data_obj
        elif isinstance(payload.get("Files"), list):
            raw_files = payload["Files"]
        else:
            raw_files = []

        pending_files: list[tuple[str, int]] = []
        for item in raw_files:
            if not isinstance(item, dict):
                continue
            if item.get("Type") == "tree":
                continue
            try:
                file_size = int(item.get("Size") or 0)
            except (TypeError, ValueError):
                file_size = 0
            if file_size <= 0:
                continue

            rel_path = str(item.get("Path") or item.get("Name") or "").lstrip("/")
            if not rel_path or ".." in Path(rel_path).parts:
                continue
            if Path(rel_path).name in _MODELSCOPE_WHISPER_SKIP_FILES:
                continue

            dest_path = target_dir / rel_path
            if dest_path.is_file() and dest_path.stat().st_size == file_size:
                continue
            pending_files.append((rel_path, file_size))

        target_dir.mkdir(parents=True, exist_ok=True)
        total_bytes = sum(size for _, size in pending_files)
        completed_bytes = 0

        for rel_path, file_size in pending_files:
            file_url = f"https://modelscope.cn/models/{repo}/resolve/master/{rel_path}"
            dest_path = target_dir / rel_path

            def _on_bytes(done: int, _file_total: int, _base: int = completed_bytes) -> None:
                if on_progress is None:
                    return
                cur_done = _base + done
                denom = max(1, total_bytes)
                ratio = min(1.0, cur_done / denom)
                pct = int(round(ratio * 100))
                done_mb = cur_done / (1024 * 1024)
                total_mb = denom / (1024 * 1024)
                on_progress(
                    ratio,
                    f"正在从国内镜像下载语音对齐模型... {pct}% ({done_mb:.0f}/{total_mb:.0f} MB)",
                )

            actual_bytes = _download_file_stream(file_url, dest_path, on_bytes=_on_bytes)
            completed_bytes += actual_bytes if actual_bytes > 0 else file_size

        if _is_whisper_dir_complete(target_dir):
            return target_dir
        logger.warning(
            "国内镜像下载 Whisper 模型 %s 完成后文件不完整（缺少 model.bin/config.json/tokenizer.json/vocabulary），将回退默认源",
            model_size,
        )
        return None
    except Exception as exc:
        logger.warning("从国内镜像下载 Whisper 模型 %s 失败，将回退默认源: %s", model_size, exc)
        return None
