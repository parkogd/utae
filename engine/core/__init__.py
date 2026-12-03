"""Utae 电脑端制歌引擎核心包。"""

from __future__ import annotations

import os
import sys
from pathlib import Path

_DLL_HANDLES: list[object] = []


def ensure_cuda_dll_paths() -> None:
    """在 Windows 下将 pip 安装的 nvidia-cublas-cu12 / nvidia-cudnn-cu12 的 bin 目录加入 DLL 搜索路径。

    这样 faster-whisper (CTranslate2) 无需宿主机系统安装 CUDA Toolkit / cuDNN 即可直接使用 GPU。
    """
    if sys.platform != "win32":
        return

    site_dirs = [Path(p) for p in sys.path if "site-packages" in p]
    candidate_subpaths = [
        Path("nvidia") / "cublas" / "bin",
        Path("nvidia") / "cudnn" / "bin",
        Path("nvidia") / "cuda_runtime" / "bin",
        Path("torch") / "lib",
    ]
    path_entries = os.environ.get("PATH", "").split(os.pathsep)
    added = False

    for base in site_dirs:
        for sub in candidate_subpaths:
            dll_dir = base / sub
            if dll_dir.is_dir():
                dll_str = str(dll_dir)
                if hasattr(os, "add_dll_directory"):
                    try:
                        _DLL_HANDLES.append(os.add_dll_directory(dll_str))
                    except OSError:
                        pass
                if dll_str not in path_entries:
                    path_entries.insert(0, dll_str)
                    added = True

    if added:
        os.environ["PATH"] = os.pathsep.join(path_entries)
