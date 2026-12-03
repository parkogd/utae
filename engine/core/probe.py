"""硬件体检与 5 套开箱预设透明推荐 (--probe) 及秒级配置自检 (--check-config)。"""

from __future__ import annotations

import ctypes
import importlib.util
import logging
import os
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

import httpx

from core.audio_utils import resolve_ffmpeg_binaries
from core.model_cache import get_model_cache_paths
from core.models import EngineConfig

logger = logging.getLogger(__name__)

DIRECTML_MODEL_CONTRACT = (
    "DirectML 档位前提：需自备「单个波形输入 [1, 2, samples] → 波形输出」的 Demucs ONNX 模型，"
    "放入 {data_dir}/models/onnx/；含频谱双输入的 htdemucs 导出版或需 STFT 预处理的 MDX/UVR 模型不被支持。"
    "无模型或不满足契约时请改用 local_cpu（100% 稳定兜底，无需任何自备模型）。"
)


def _has_module(name: str) -> bool:
    try:
        return importlib.util.find_spec(name) is not None
    except Exception:
        return False


def _detect_system_memory_mb() -> tuple[int, int]:
    """返回 (总物理内存 MB, 可用物理内存 MB)。Windows 下通过 ctypes 零依赖获取。"""
    if sys.platform == "win32":
        try:
            class _MEMORYSTATUSEX(ctypes.Structure):
                _fields_ = [
                    ("dwLength", ctypes.c_ulong),
                    ("dwMemoryLoad", ctypes.c_ulong),
                    ("ullTotalPhys", ctypes.c_ulonglong),
                    ("ullAvailPhys", ctypes.c_ulonglong),
                    ("ullTotalPageFile", ctypes.c_ulonglong),
                    ("ullAvailPageFile", ctypes.c_ulonglong),
                    ("ullTotalVirtual", ctypes.c_ulonglong),
                    ("ullAvailVirtual", ctypes.c_ulonglong),
                    ("ullAvailExtendedVirtual", ctypes.c_ulonglong),
                ]

            stat = _MEMORYSTATUSEX()
            stat.dwLength = ctypes.sizeof(_MEMORYSTATUSEX)
            if ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(stat)):
                return (
                    int(stat.ullTotalPhys // (1024 * 1024)),
                    int(stat.ullAvailPhys // (1024 * 1024)),
                )
        except Exception:
            pass
    return 0, 0


def _detect_nvidia_gpu() -> dict[str, Any]:
    """探测 NVIDIA GPU 型号、显存及 CUDA 可用性（不要求必须已安装 torch）。"""
    info: dict[str, Any] = {
        "detected": False,
        "name": "",
        "vram_mb": 0,
        "cuda_available": False,
    }
    smi = shutil.which("nvidia-smi")
    if smi:
        try:
            proc = subprocess.run(
                [smi, "--query-gpu=name,memory.total", "--format=csv,noheader,nounits"],
                capture_output=True,
                text=True,
                timeout=2.5,
                check=False,
            )
            if proc.returncode == 0 and proc.stdout.strip():
                first_line = proc.stdout.strip().splitlines()[0]
                parts = [p.strip() for p in first_line.split(",")]
                if parts:
                    info["detected"] = True
                    info["name"] = parts[0]
                if len(parts) >= 2 and parts[1].isdigit():
                    info["vram_mb"] = int(parts[1])
        except Exception:
            pass

    if _has_module("torch"):
        try:
            import torch

            if torch.cuda.is_available():
                info["detected"] = True
                info["cuda_available"] = True
                if not info["name"]:
                    info["name"] = torch.cuda.get_device_name(0)
                if info["vram_mb"] <= 0:
                    props = torch.cuda.get_device_properties(0)
                    info["vram_mb"] = int(props.total_memory // (1024 * 1024))
        except Exception:
            pass

    return info


def _detect_directml(data_dir: str | Path | None = None) -> dict[str, Any]:
    """探测 DirectML 运行时与 Windows 通用显卡可用性（含用户自备 ONNX 分离模型是否就位）。"""
    ort_dml = False
    providers: list[str] = []
    if _has_module("onnxruntime"):
        try:
            import onnxruntime as ort

            providers = list(ort.get_available_providers())
            ort_dml = "DmlExecutionProvider" in providers
        except Exception:
            pass
    info: dict[str, Any] = {
        "supported_os": sys.platform == "win32",
        "ort_directml_installed": ort_dml,
        "onnx_providers": providers,
        "model_contract": DIRECTML_MODEL_CONTRACT,
    }
    if data_dir is not None:
        onnx_dir = get_model_cache_paths(data_dir).onnx_dir
        info["separator_model_present"] = bool(onnx_dir.is_dir() and any(onnx_dir.glob("*.onnx")))
    return info


def _detect_local_llm_service(
    base_url: str = "http://127.0.0.1:11434/v1",
    *,
    http_client: httpx.Client | None = None,
) -> dict[str, Any]:
    """快速探测本机 Ollama / OpenAI 兼容本地大模型服务（总超时 <= 1.2s）。"""
    result: dict[str, Any] = {
        "running": False,
        "service_type": "",
        "base_url": base_url,
        "models": [],
    }
    owns_client = http_client is None
    client = http_client or httpx.Client(timeout=0.8)
    try:
        # 1. 优先尝试 Ollama 原生 /api/tags
        try:
            resp = client.get("http://127.0.0.1:11434/api/tags")
            if resp.status_code == 200:
                data = resp.json()
                models = [m.get("name", "") for m in data.get("models", []) if m.get("name")]
                result.update(
                    {
                        "running": True,
                        "service_type": "ollama",
                        "base_url": "http://127.0.0.1:11434/v1",
                        "models": models,
                    }
                )
                return result
        except Exception:
            pass

        # 2. 尝试用户配置的 OpenAI 兼容本地服务 /models
        if base_url.strip():
            url = f"{base_url.rstrip('/')}/models"
            try:
                resp = client.get(url)
                if resp.status_code == 200:
                    data = resp.json()
                    models = [m.get("id", "") for m in data.get("data", []) if m.get("id")]
                    result.update(
                        {
                            "running": True,
                            "service_type": "openai_compatible",
                            "base_url": base_url,
                            "models": models,
                        }
                    )
                    return result
            except Exception:
                pass
    finally:
        if owns_client:
            client.close()
    return result


def _detect_installed_extras() -> dict[str, bool]:
    has_torch = _has_module("torch")
    has_demucs = _has_module("demucs")
    has_whisper = _has_module("faster_whisper")
    has_cuda_libs = _has_module("nvidia.cublas") or _has_module("nvidia.cudnn")
    dml = _detect_directml()["ort_directml_installed"]
    has_nlp = (_has_module("sudachipy") or _has_module("fugashi")) and _has_module("pykakasi")
    has_local_llm = _has_module("llama_cpp")
    has_local_tts = _has_module("sherpa_onnx")

    return {
        "cuda": bool(has_torch and has_demucs and has_whisper and has_cuda_libs),
        "directml": bool(dml and has_whisper),
        "cpu": bool(has_torch and has_demucs and has_whisper),
        "local-nlp": bool(has_nlp),
        "local-llm": bool(has_local_llm),
        "local-tts": bool(has_local_tts),
    }


def probe_hardware(
    data_dir: str | Path,
    config: EngineConfig | None = None,
    *,
    http_client: httpx.Client | None = None,
) -> dict[str, Any]:
    """执行本机硬件、磁盘、依赖组与本地大模型服务综合体检。"""
    target = Path(data_dir)
    target.mkdir(parents=True, exist_ok=True)
    usage = shutil.disk_usage(target)
    total_ram_mb, avail_ram_mb = _detect_system_memory_mb()
    nvidia = _detect_nvidia_gpu()
    directml = _detect_directml(target)
    local_llm_url = config.local_llm.base_url if config else "http://127.0.0.1:11434/v1"
    local_llm_svc = _detect_local_llm_service(local_llm_url, http_client=http_client)
    extras = _detect_installed_extras()

    ffmpeg_ok = False
    ffmpeg_bin = ""
    try:
        ffmpeg_bin, _ = resolve_ffmpeg_binaries(config.ffmpeg_path if config else "")
        ffmpeg_ok = True
    except FileNotFoundError:
        ffmpeg_ok = False

    return {
        "platform": sys.platform,
        "python_version": sys.version.split()[0],
        "cpu_cores": os.cpu_count() or 1,
        "ram_total_mb": total_ram_mb,
        "ram_available_mb": avail_ram_mb,
        "data_dir": str(target.resolve()),
        "models_dir": str(get_model_cache_paths(target).root),
        "disk_free_mb": int(usage.free // (1024 * 1024)),
        "disk_free_gb": round(usage.free / (1024**3), 2),
        "nvidia_gpu": nvidia,
        "directml": directml,
        "local_llm_service": local_llm_svc,
        "installed_extras": extras,
        "ffmpeg": {"available": ffmpeg_ok, "path": ffmpeg_bin},
    }


def build_preset_recommendations(hw: dict[str, Any]) -> dict[str, Any]:
    """基于硬件体检结果生成 5 套透明开箱预设方案与自动推荐结论。"""
    nvidia = hw["nvidia_gpu"]
    has_nvidia = bool(nvidia.get("detected"))
    vram_mb = int(nvidia.get("vram_mb") or 0)
    disk_free_mb = int(hw.get("disk_free_mb") or 0)
    ram_mb = int(hw.get("ram_total_mb") or 0)
    local_svc_running = bool(hw["local_llm_service"].get("running"))
    is_win = hw.get("platform") == "win32"
    # DirectML 真正可用 = 运行时带 DML Provider 且用户已自备 ONNX 分离模型（缺省视为就位以兼容旧调用）
    dml_ready = bool(
        hw["directml"].get("ort_directml_installed")
        and hw["directml"].get("separator_model_present", True)
    )

    # 纯本地版自动择优音频档位
    if has_nvidia and vram_mb >= 4000:
        best_local_audio = "local_cuda"
    elif is_win and dml_ready:
        best_local_audio = "local_directml"
    else:
        best_local_audio = "local_cpu"

    # 1. 本地满血 + 云端翻译
    cuda_avail = has_nvidia and vram_mb >= 4000 and disk_free_mb >= 6000
    cuda_reason = ""
    if not has_nvidia:
        cuda_reason = "未检测到 NVIDIA 独立显卡，无法启用 CUDA 满血加速。"
    elif vram_mb < 4000:
        cuda_reason = f"当前显存 ({vram_mb} MB) 低于 4GB 最低要求，建议改用 DirectML 或全云端方案。"
    elif disk_free_mb < 6000:
        cuda_reason = f"目标数据盘剩余空间不足（当前 {hw['disk_free_gb']} GB，建议 >= 6 GB）。"

    # 2. 纯本地零 API 版（内含两档：轻量 NLP 档 & 本地大模型档）
    nlp_tier_avail = disk_free_mb >= 3500
    nlp_tier_reason = (
        "" if nlp_tier_avail else f"目标数据盘剩余空间不足（当前 {hw['disk_free_gb']} GB，建议 >= 3.5 GB）。"
    )
    llm_tier_avail = (
        local_svc_running
        or ((has_nvidia and vram_mb >= 6000) or ram_mb >= 16000)
    ) and disk_free_mb >= 9000
    llm_tier_reason = ""
    if not llm_tier_avail:
        if disk_free_mb < 9000:
            llm_tier_reason = f"目标数据盘剩余空间不足（当前 {hw['disk_free_gb']} GB，本地大模型+音频模型建议 >= 9 GB）。"
        else:
            llm_tier_reason = "未检测到运行中的本机 Ollama 服务，且显存 < 6GB、内存 < 16GB，不推荐运行本地 7B 模型。"

    pure_local_default_analysis = "local_llm" if (local_svc_running and llm_tier_avail) else "local_nlp"

    # 3. 本地通用加速 + 云端翻译
    dml_audio = "local_directml" if (is_win and dml_ready) else "local_cpu"
    dml_avail = disk_free_mb >= 4000
    dml_reason = "" if dml_avail else f"目标数据盘剩余空间不足（当前 {hw['disk_free_gb']} GB，建议 >= 4 GB）。"

    # 4. 真·全云端无负担版
    cloud_avail = disk_free_mb >= 500
    cloud_reason = "" if cloud_avail else "目标数据盘剩余空间不足 500 MB。"

    # 5. 极简零模型体验版
    lite_avail = disk_free_mb >= 200
    lite_reason = "" if lite_avail else "目标数据盘剩余空间不足 200 MB。"

    presets: list[dict[str, Any]] = [
        {
            "id": "cuda_cloud",
            "name": "本地满血 + 云端翻译",
            "audio_profile": "local_cuda",
            "analysis_profile": "cloud_llm",
            "tts_provider": "edge_tts",
            "available": cuda_avail,
            "unavailable_reason": cuda_reason,
            "estimated_download_mb": 4200,
            "estimated_time_desc": "RTX 4060 Ti 约 30~45 秒/首",
            "capabilities": [
                "Demucs CUDA 高精度人声/伴奏双轨分离与同增益响度归一化",
                "faster-whisper 纯人声毫秒级强制对齐与 MV 片头偏移消除",
                "多厂商云端 LLM（DeepSeek / 智谱 GLM / Qwen 等）双层译文、语法拆解、当て字纠错与语境词典",
                "edge-tts 真人单词与 0.85x 慢速单句预渲染",
            ],
            "limitations": [
                "需要 NVIDIA 显卡与约 4.2GB 模型及 CUDA 运行时空间",
                "歌词深度解析与 edge-tts 阶段需联网并配置云端 LLM API Key",
            ],
            "required_api_keys": ["deepseek.api_key"],
        },
        {
            "id": "pure_local",
            "name": "纯本地零 API 版",
            "audio_profile": best_local_audio,
            "analysis_profile": pure_local_default_analysis,
            "tts_provider": "auto",
            "available": nlp_tier_avail or llm_tier_avail,
            "unavailable_reason": "" if (nlp_tier_avail or llm_tier_avail) else nlp_tier_reason,
            "estimated_download_mb": 4500 if pure_local_default_analysis == "local_llm" else 1800,
            "estimated_time_desc": (
                "约 60~120 秒/首（显存串行加载释放）"
                if pure_local_default_analysis == "local_llm"
                else "约 25~50 秒/首（零 LLM 等待）"
            ),
            "capabilities": [
                "彻底免云端 API Key、零调用费用，支持完全离线制歌",
                "内置轻量 NLP 档（精准分词/振假名/罗马音/促长拨音/离线词典）与本地大模型档（Ollama/GGUF）两档可选",
                "双轨人声/伴奏分离 + Whisper 强制对轴，支持 auto 自动切换 sherpa-onnx 离线发音",
            ],
            "limitations": [
                "轻量 NLP 档不生成 AI 语境深度意译与语法拆解（优先保留网易云/B站参考译文）",
                "本地大模型档需约 4.5GB 量化模型空间，且 8GB 显存下需与分离/对齐串行执行",
            ],
            "required_api_keys": [],
            "tiers": [
                {
                    "tier_id": "light_nlp",
                    "name": "轻量 NLP 档（SudachiPy + 离线词典）",
                    "analysis_profile": "local_nlp",
                    "available": nlp_tier_avail,
                    "unavailable_reason": nlp_tier_reason,
                    "estimated_download_mb": 1800,
                    "estimated_time_desc": "本地分词 < 1 秒，整曲约 25~50 秒",
                    "capabilities": [
                        "精准日语分词、平假名振假名、标准赫本罗马音与促/长/拨音标记",
                        "优先融合 UtaTen 官方振假名提示（识别当て字）及网易云/B站参考译文",
                        "内置精选离线日语词典自动生成可点击词条，100% 离线零网络请求",
                    ],
                    "limitations": [
                        "无 AI 语境深度意译、逐词直译与详细语法注释",
                        "未收录词条释义留空，后续可随时用 --upgrade-analysis 一键无损升级为 AI 解析",
                    ],
                    "required_api_keys": [],
                },
                {
                    "tier_id": "local_llm",
                    "name": "本地大模型档（Ollama / 本地 GGUF）",
                    "analysis_profile": "local_llm",
                    "available": llm_tier_avail,
                    "unavailable_reason": llm_tier_reason,
                    "estimated_download_mb": 6200,
                    "estimated_time_desc": "8GB 显存串行执行约 60~120 秒/首",
                    "capabilities": [
                        "零 API 费用实现完整 AI 双层译文、语法拆解、当て字纠错与语境词典",
                        "支持直连本机已运行的 Ollama / llama.cpp 服务或按需加载外置 GGUF 模型",
                        "严格串行显存调度，单步推理结束后立即释放显存不 OOM",
                    ],
                    "limitations": [
                        "【首选零编译方案】安装并启动 Ollama（ollama pull qwen2.5:7b），local_llm.mode 保持 openai_server 即可，无需编译、无需 llama-cpp-python",
                        "内置 GGUF 模式需 llama-cpp-python 预编译 CUDA 轮子（--with-llm），并下载约 4.5GB 量化模型至 {data_dir}/models/gguf/",
                        "7B 量化模型翻译文采略逊于云端旗舰模型，单曲耗时较长",
                    ],
                    "required_api_keys": [],
                },
            ],
        },
        {
            "id": "directml_cloud",
            "name": "本地通用加速 + 云端翻译",
            "audio_profile": dml_audio,
            "analysis_profile": "cloud_llm",
            "tts_provider": "edge_tts",
            "available": dml_avail,
            "unavailable_reason": dml_reason,
            "estimated_download_mb": 1600,
            "estimated_time_desc": "DirectML / CPU 约 1.5~4 分钟/首",
            "capabilities": [
                "面向 AMD / Intel 显卡或无独显笔记本，免装 CUDA 驱动",
                "本地完成人声/伴奏双轨分离与对齐，云端 LLM 输出高质量翻译与语境词典",
            ],
            "limitations": [
                "分离与听写速度慢于 NVIDIA CUDA 独显",
                "DirectML 档需将 ONNX 分离模型放入 {data_dir}/models/onnx/；需配置云端 LLM API Key",
                "非 NVIDIA 用户注意：" + DIRECTML_MODEL_CONTRACT,
                "未满足 DirectML 前提（缺 DmlExecutionProvider 或缺模型）时本预设自动使用 local_cpu 档位（Demucs CPU，无需自备模型）",
            ],
            "required_api_keys": ["deepseek.api_key"],
        },
        {
            "id": "cloud_full",
            "name": "真·全云端无负担版",
            "audio_profile": "cloud_full",
            "analysis_profile": "cloud_llm",
            "tts_provider": "edge_tts",
            "available": cloud_avail,
            "unavailable_reason": cloud_reason,
            "estimated_download_mb": 50,
            "estimated_time_desc": "取决于云端队列，约 45~90 秒/首",
            "capabilities": [
                "几乎零本地模型下载、零显存占用，轻薄本/老旧电脑也能生成完整双轨精校歌曲包",
                "云端 Replicate 分离 + 云端 Whisper 对齐 + 云端 LLM 解析全套满配输出",
            ],
            "limitations": [
                "全程需联网，且需同时配置 Replicate Token、云端 Whisper Key 与 LLM API Key",
                "按单曲消耗少量云端算力费用",
            ],
            "required_api_keys": [
                "cloud_audio.replicate_api_token",
                "cloud_audio.whisper_api_key",
                "deepseek.api_key",
            ],
        },
        {
            "id": "lite_single",
            "name": "极简零模型体验版",
            "audio_profile": "lite_single",
            "analysis_profile": "local_nlp",
            "tts_provider": "auto",
            "available": lite_avail,
            "unavailable_reason": lite_reason,
            "estimated_download_mb": 0,
            "estimated_time_desc": "秒级出包（约 3~8 秒/首）",
            "capabilities": [
                "零 AI 模型下载、零 API Key、零显存占用，任何电脑开箱秒跑",
                "单轨响度归一化输出 original.opus + 精准日语假名/罗马音/离线词典",
                "无轴歌词自动生成占位时间轴，支持客户端三层手动打轴（含拍空格 Tap-to-Sync）及后续一键无损升级",
            ],
            "limitations": [
                "仅单轨播放（不支持人声/伴奏分离调比例），无 AI 深度翻译与语法解析",
                "无原生 LRC 时间轴时需在练唱页微调或后续执行 --upgrade-audio 升级",
            ],
            "required_api_keys": [],
        },
    ]

    # 自动推荐优先级：NVIDIA >= 4GB -> cuda_cloud；否则有 DirectML/多核 -> pure_local；否则 lite_single
    if cuda_avail:
        recommended_id = "cuda_cloud"
    elif dml_ready and dml_avail:
        recommended_id = "directml_cloud"
    elif nlp_tier_avail:
        recommended_id = "pure_local"
    else:
        recommended_id = "lite_single"

    for p in presets:
        p["recommended"] = p["id"] == recommended_id

    return {
        "hardware": hw,
        "recommended_preset_id": recommended_id,
        "presets": presets,
    }


def probe_hardware_and_presets(
    data_dir: str | Path,
    config: EngineConfig | None = None,
    *,
    http_client: httpx.Client | None = None,
) -> dict[str, Any]:
    """一键运行硬件体检并返回含 5 套预设推荐的完整 JSON 报告。"""
    hw = probe_hardware(data_dir, config, http_client=http_client)
    return build_preset_recommendations(hw)


def _ffmpeg_has_libopus(ffmpeg_exe: str) -> tuple[bool, str]:
    """检查 ffmpeg 是否带有 libopus 编码器。"""
    try:
        proc = subprocess.run(
            [ffmpeg_exe, "-hide_banner", "-encoders"],
            capture_output=True,
            text=True,
            timeout=8,
            check=False,
        )
    except Exception as exc:  # noqa: BLE001
        return False, f"无法执行 ffmpeg -encoders: {exc}"
    return ("libopus" in (proc.stdout or "")), f"ffmpeg 返回码 {proc.returncode}"


def _torch_cuda_status() -> tuple[bool, str]:
    """返回 (CUDA 是否真实可用, 说明)。"""
    try:
        import torch

        if torch.cuda.is_available():
            return True, f"{torch.__version__} / {torch.cuda.get_device_name(0)}"
        return False, f"torch {torch.__version__} 未检测到可用 CUDA（可能装了 CPU 版 torch 或缺少 NVIDIA 驱动）"
    except Exception as exc:  # noqa: BLE001
        return False, f"无法导入 torch: {exc}"


def _llama_cpp_gpu_support() -> tuple[bool, str]:
    """检查已安装的 llama-cpp-python 是否带 GPU offload 支持。"""
    try:
        import llama_cpp

        fn = getattr(llama_cpp, "llama_supports_gpu_offload", None)
        if callable(fn):
            return bool(fn()), f"llama-cpp-python {getattr(llama_cpp, '__version__', '?')}"
        return False, "当前 llama-cpp-python 未暴露 GPU offload 探测接口"
    except Exception as exc:  # noqa: BLE001
        return False, f"无法导入 llama_cpp: {exc}"


def _deep_probe_chat(client: httpx.Client, config: EngineConfig, provider_name: str, add: Any) -> None:
    """用 max_tokens=1 的 chat/completions 轻量探针真实校验密钥与模型名。"""
    url = f"{config.deepseek.base_url.rstrip('/')}/chat/completions"
    try:
        resp = client.post(
            url,
            headers={"Authorization": f"Bearer {config.deepseek.api_key}"},
            json={
                "model": config.deepseek.model,
                "messages": [{"role": "user", "content": "ping"}],
                "max_tokens": 1,
            },
            timeout=15.0,
        )
    except Exception as exc:  # noqa: BLE001
        add(
            "cloud_llm_connectivity",
            "error",
            f"{provider_name} chat 探针失败 ({type(exc).__name__}): {exc}",
            "请检查网络连接、系统代理或 base_url。",
        )
        return
    if resp.status_code < 400:
        add("cloud_llm_connectivity", "ok", f"{provider_name} chat 探针通过（密钥与模型 {config.deepseek.model} 有效）。")
    elif resp.status_code in {401, 403}:
        add(
            "cloud_llm_connectivity",
            "error",
            f"{provider_name} 鉴权失败 (HTTP {resp.status_code})，请检查 API Key 是否有效或余额是否充足。",
        )
    else:
        add(
            "cloud_llm_connectivity",
            "error",
            f"{provider_name} chat 探针返回 HTTP {resp.status_code}，请检查模型名 {config.deepseek.model} 与 base_url。",
        )


def check_config_and_env(
    data_dir: str | Path,
    config: EngineConfig,
    *,
    check_network: bool = True,
    http_client: httpx.Client | None = None,
    deep: bool = False,
) -> dict[str, Any]:
    """数秒内按当前所选档位完成配置与环境诊断，输出简体中文 JSON 报告。"""
    target = Path(data_dir)
    target.mkdir(parents=True, exist_ok=True)
    cache_paths = get_model_cache_paths(target)

    checks: list[dict[str, Any]] = []
    errors: list[str] = []
    warnings: list[str] = []

    def _add(name: str, status: str, message: str, hint: str = "") -> None:
        item = {"name": name, "status": status, "message": message}
        if hint:
            item["hint"] = hint
        checks.append(item)
        if status == "error":
            errors.append(message)
        elif status == "warning":
            warnings.append(message)

    # 1. FFmpeg 检查
    try:
        ff, _ = resolve_ffmpeg_binaries(config.ffmpeg_path)
        _add("ffmpeg", "ok", f"FFmpeg 可用: {ff}")
        has_opus, opus_msg = _ffmpeg_has_libopus(ff)
        if has_opus:
            _add("ffmpeg_libopus", "ok", "FFmpeg 已内置 libopus 编码器。")
        else:
            _add(
                "ffmpeg_libopus",
                "error",
                f"当前 FFmpeg 不支持 libopus 编码器，无法导出 .opus 音轨（{opus_msg}）。",
                "请改用带 libopus 的完整版 ffmpeg，或移除 PATH / config.ffmpeg_path 中的精简版以回退 static-ffmpeg。",
            )
    except FileNotFoundError as exc:
        _add("ffmpeg", "error", str(exc), "请安装 ffmpeg 加入 PATH 或重新同步基础依赖 static-ffmpeg。")

    # 2. 磁盘空间检查（按档位设最低阈值）
    min_mb_map = {
        "local_cuda": 4000,
        "local_directml": 2500,
        "local_cpu": 2500,
        "cloud_full": 300,
        "lite_single": 150,
    }
    need_mb = min_mb_map.get(config.audio_profile, 500)
    free_mb = int(shutil.disk_usage(target).free // (1024 * 1024))
    if free_mb >= need_mb:
        _add("disk_space", "ok", f"数据盘剩余空间 {round(free_mb / 1024, 2)} GB，满足 {config.audio_profile} 需求。")
    else:
        _add(
            "disk_space",
            "error",
            f"目标数据盘剩余空间仅 {free_mb} MB，低于 {config.audio_profile} 推荐阈值 {need_mb} MB。",
            "请清理磁盘或将 --data-dir 切换至剩余空间更大的外部磁盘。",
        )

    # 3. 音频后端依赖与密钥检查
    if config.audio_profile == "local_cuda":
        has_deps = _has_module("torch") and _has_module("demucs") and _has_module("faster_whisper")
        if has_deps:
            cuda_ok, cuda_msg = _torch_cuda_status()
            if cuda_ok:
                _add("audio_backend", "ok", f"CUDA 可用，本地分离与对齐依赖已就绪 ({cuda_msg})。")
            else:
                _add(
                    "audio_backend",
                    "error",
                    f"local_cuda 档位要求真实可用的 CUDA：{cuda_msg}。",
                    "请安装 NVIDIA 驱动并执行 setup_env.bat cuda；无 N 卡请改用 local_cpu 档位（否则会静默回退 CPU 且极慢）。",
                )
        else:
            _add(
                "audio_backend",
                "error",
                "当前档位 local_cuda 缺少必要依赖（torch / demucs / faster-whisper）。",
                "请运行 setup_env.bat cuda 初始化隔离环境。",
            )
    elif config.audio_profile == "local_directml":
        dml_ok = _detect_directml()["ort_directml_installed"]
        onnx_files = list(cache_paths.onnx_dir.glob("*.onnx")) if cache_paths.onnx_dir.is_dir() else []
        configured_onnx = Path(config.demucs.onnx_model_path) if config.demucs.onnx_model_path else None
        has_model = bool(onnx_files) or (configured_onnx is not None and configured_onnx.is_file())
        if not dml_ok:
            _add(
                "audio_backend",
                "error",
                "未检测到 DmlExecutionProvider：local_directml 档位拒绝静默回退 CPU。",
                "请运行 setup_env.bat directml 重新安装 onnxruntime-directml；或改用 local_cpu（100% 稳定兜底）。",
            )
        else:
            _add("audio_backend", "ok", "已检测到 DmlExecutionProvider。")
        if not has_model:
            _add(
                "onnx_model",
                "error",
                f"未在 {cache_paths.onnx_dir} 检测到 ONNX 分离模型 (*.onnx)。",
                f"{DIRECTML_MODEL_CONTRACT}（放置位置：{cache_paths.onnx_dir}，或在 config.json 设置 demucs.onnx_model_path）",
            )
        else:
            _add("onnx_model", "ok", "已检测到外置 ONNX 人声分离模型（输入输出契约将在首次加载时校验）。", DIRECTML_MODEL_CONTRACT)
    elif config.audio_profile == "local_cpu":
        if _has_module("torch") and _has_module("demucs") and _has_module("faster_whisper"):
            _add("audio_backend", "ok", "已安装 CPU 本地分离与对齐依赖。")
        else:
            _add(
                "audio_backend",
                "error",
                "当前档位 local_cpu 缺少必要依赖（torch / demucs / faster-whisper）。",
                "请运行 setup_env.bat cpu 初始化隔离环境。",
            )
    elif config.audio_profile == "cloud_full":
        if config.cloud_audio.replicate_api_token.strip():
            _add("cloud_separation_key", "ok", "已配置 Replicate 云端分离 Token。")
            if check_network:
                owns_r = http_client is None
                r_client = http_client or httpx.Client(timeout=5.0)
                try:
                    acct_url = f"{config.cloud_audio.replicate_api_base.rstrip('/')}/account"
                    r_resp = r_client.get(
                        acct_url,
                        headers={"Authorization": f"Bearer {config.cloud_audio.replicate_api_token}"},
                    )
                    if r_resp.status_code < 400:
                        _add("cloud_separation_auth", "ok", "Replicate Token 鉴权通过 (/account)。")
                    elif r_resp.status_code in {401, 403}:
                        _add(
                            "cloud_separation_auth",
                            "error",
                            f"Replicate Token 鉴权失败 (HTTP {r_resp.status_code})。",
                            "请到 replicate.com/account/api-tokens 重新生成并更新 REPLICATE_API_TOKEN。",
                        )
                    else:
                        _add(
                            "cloud_separation_auth",
                            "warning",
                            f"Replicate /account 返回异常状态码 HTTP {r_resp.status_code}。",
                        )
                except Exception as exc:  # noqa: BLE001
                    _add(
                        "cloud_separation_auth",
                        "error",
                        f"无法连接 Replicate ({type(exc).__name__}): {exc}",
                        "请检查网络连接或系统代理设置。",
                    )
                finally:
                    if owns_r:
                        r_client.close()
        else:
            _add(
                "cloud_separation_key",
                "error",
                "全云端模式 (cloud_full) 缺少 Replicate API Token。",
                "请在 config.json 配置 cloud_audio.replicate_api_token 或环境变量 REPLICATE_API_TOKEN。",
            )
        if config.cloud_audio.whisper_api_key.strip():
            _add("cloud_whisper_key", "ok", "已配置云端 Whisper API Key。")
        else:
            _add(
                "cloud_whisper_key",
                "error",
                "全云端模式 (cloud_full) 缺少云端 Whisper API Key。",
                "请在 config.json 配置 cloud_audio.whisper_api_key 或环境变量 UTAE_WHISPER_API_KEY。",
            )
    elif config.audio_profile == "lite_single":
        _add("audio_backend", "ok", "极简单轨模式 (lite_single)：零 AI 模型依赖，开箱即用。")

    # 4. 文本解析后端检查（纯本地免 API 模式明确跳过云端 Key 检查）
    if config.analysis_profile == "local_nlp":
        _add("cloud_llm_key", "skipped", "纯本地免 API 模式 (local_nlp)，已跳过云端 LLM API Key 检查。")
        has_tok = _has_module("sudachipy") or _has_module("fugashi")
        has_kakasi = _has_module("pykakasi")
        if has_tok and has_kakasi:
            _add("local_nlp_deps", "ok", "纯本地日语分词与假名/罗马音依赖 (SudachiPy/fugashi + pykakasi) 已就绪。")
        else:
            _add(
                "local_nlp_deps",
                "warning",
                "未完整安装 local-nlp 扩展组（将退回内置正则切分与基础词典兜底）。",
                "建议运行 setup_env.bat（默认含 --with-nlp）获得高精度分词与读音。",
            )
    elif config.analysis_profile == "local_llm":
        _add("cloud_llm_key", "skipped", "纯本地大模型模式 (local_llm)，已跳过云端 LLM API Key 检查。")
        if config.local_llm.mode == "gguf":
            gguf_ok = (
                bool(config.local_llm.gguf_path.strip()) and Path(config.local_llm.gguf_path).is_file()
            ) or (cache_paths.gguf_dir.is_dir() and bool(list(cache_paths.gguf_dir.glob("*.gguf"))))
            if not _has_module("llama_cpp"):
                _add(
                    "local_llm_deps",
                    "error",
                    "local_llm (gguf) 模式未安装 llama-cpp-python。",
                    "首选零编译方案：改用 Ollama（local_llm.mode='openai_server'）；"
                    "或运行 `setup_env.bat cuda --with-llm` 安装预编译 CUDA 轮子。",
                )
            elif not gguf_ok:
                _add(
                    "local_llm_model",
                    "error",
                    f"未在 {cache_paths.gguf_dir} 找到本地 GGUF 模型文件。",
                    "请下载量化 GGUF 模型放入该目录或配置 local_llm.gguf_path。",
                )
            else:
                _add("local_llm_model", "ok", "本地 GGUF 模型与 llama-cpp-python 已就绪。")
                gpu_ok, gpu_msg = _llama_cpp_gpu_support()
                if gpu_ok:
                    _add("local_llm_gpu", "ok", f"llama-cpp-python 支持 GPU offload ({gpu_msg})。")
                else:
                    _add(
                        "local_llm_gpu",
                        "warning",
                        f"llama-cpp-python 不支持 GPU offload，GGUF 将仅用 CPU 推理且很慢 ({gpu_msg})。",
                        "请从预编译 CUDA 轮子源重装（setup_env.bat cuda --with-llm），或改用 Ollama（零编译首选）。",
                    )
        else:
            svc = _detect_local_llm_service(config.local_llm.base_url, http_client=http_client)
            if svc["running"]:
                _add(
                    "local_llm_service",
                    "ok",
                    f"本机大模型服务 ({svc['service_type']}) 运行正常，地址: {svc['base_url']}。",
                )
            else:
                _add(
                    "local_llm_service",
                    "error",
                    f"无法连接到本机大模型服务: {config.local_llm.base_url}",
                    "请先启动 Ollama / llama.cpp server，或将 local_llm.mode 改为 'gguf' / 切换为 local_nlp。",
                )
    elif config.analysis_profile == "cloud_llm":
        provider_name = config.deepseek.provider_display_name
        if not config.deepseek.api_key.strip():
            _add(
                "cloud_llm_key",
                "error",
                f"未配置 {provider_name} API Key。",
                f"请在 config.json 的 deepseek.api_key 或环境变量 UTAE_LLM_API_KEY 中填入 {provider_name} 密钥；若无需云端翻译请切换 analysis_profile='local_nlp'。",
            )
        elif not config.deepseek.base_url.strip() or not config.deepseek.model.strip():
            _add(
                "cloud_llm_config",
                "error",
                f"{provider_name} 缺少 base_url 或 model 配置。",
                "请在 config.json 中补全 deepseek.base_url 与 deepseek.model。",
            )
        else:
            _add(
                "cloud_llm_key",
                "ok",
                f"已配置云端厂商 {provider_name}（model={config.deepseek.model}, base_url={config.deepseek.base_url}）。",
            )
            if check_network:
                owns = http_client is None
                client = http_client or httpx.Client(timeout=3.0)
                try:
                    models_url = f"{config.deepseek.base_url.rstrip('/')}/models"
                    resp = client.get(
                        models_url,
                        headers={"Authorization": f"Bearer {config.deepseek.api_key}"},
                    )
                    if resp.status_code < 400:
                        _add("cloud_llm_connectivity", "ok", f"{provider_name} 接口连通性校验通过。")
                    elif resp.status_code in {401, 403}:
                        _add(
                            "cloud_llm_connectivity",
                            "error",
                            f"{provider_name} 鉴权失败 (HTTP {resp.status_code})，请检查 API Key 是否有效或余额是否充足。",
                            f"排查方向：核对 {provider_name} 控制台密钥权限，或改用纯本地 local_nlp 模式。",
                        )
                    elif resp.status_code == 404:
                        # 部分厂商（如智谱）不开放 /models：默认仅告警，--deep 时用 max_tokens=1 chat 探针真实校验密钥
                        if deep:
                            _deep_probe_chat(client, config, provider_name, _add)
                        else:
                            _add(
                                "cloud_llm_connectivity",
                                "warning",
                                f"{provider_name} 端点未开放 /models 列表 (HTTP 404)，密钥尚未被校验。",
                                "可追加 --deep 用 max_tokens=1 的轻量 chat 探针真实校验密钥（消耗极少 token）。",
                            )
                    else:
                        _add(
                            "cloud_llm_connectivity",
                            "warning",
                            f"{provider_name} 返回异常状态码 HTTP {resp.status_code}，请留意网络或服务状态。",
                        )
                except Exception as exc:
                    _add(
                        "cloud_llm_connectivity",
                        "error",
                        f"无法连接 {provider_name} ({config.deepseek.base_url}): {exc}",
                        f"排查方向：检查网络连接、系统代理设置或 {provider_name} base_url 是否填写正确。",
                    )
                finally:
                    if owns:
                        client.close()

    # 5. TTS 检查
    if not config.tts.enabled:
        _add("tts", "skipped", "已禁用 TTS 预渲染。")
    elif config.tts.provider == "local_onnx":
        if _has_module("sherpa_onnx"):
            _add("tts", "ok", "已安装 sherpa-onnx 本地离线发音依赖。")
        else:
            _add(
                "tts",
                "warning",
                "当前 TTS 设为 local_onnx 但未安装 sherpa-onnx，制歌时将跳过发音渲染。",
                f"请运行 setup_env.bat 追加 --with-tts 并将模型放入 {cache_paths.tts_dir / 'sherpa-onnx'}。",
            )
    else:
        _add("tts", "ok", f"TTS 发音模式已就绪 (provider={config.tts.provider}, voice={config.tts.voice})。")

    return {
        "ok": len(errors) == 0,
        "profile": {
            "audio_profile": config.audio_profile,
            "analysis_profile": config.analysis_profile,
            "llm_provider": config.deepseek.provider if config.analysis_profile == "cloud_llm" else None,
            "llm_provider_name": (
                config.deepseek.provider_display_name if config.analysis_profile == "cloud_llm" else None
            ),
            "tts_provider": config.tts.provider,
            "use_cn_mirror": config.use_cn_mirror,
        },
        "models_dir": str(cache_paths.root),
        "checks": checks,
        "errors": errors,
        "warnings": warnings,
    }
