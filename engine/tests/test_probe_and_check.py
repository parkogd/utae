"""测试 --probe 5 套预设推荐、--check-config 多档位/多厂商诊断、模型外置缓存与三层对轴协议。"""

from __future__ import annotations

import json
import os
from pathlib import Path

import httpx

from core.config import load_engine_config
from core.model_cache import clean_model_cache, configure_model_cache, get_model_cache_paths
from core.models import (
    DeepSeekConfig,
    EngineConfig,
    LLM_PROVIDER_PRESETS,
    LineTimeOverride,
    UserNotes,
)
from core.probe import (
    build_preset_recommendations,
    check_config_and_env,
    probe_hardware_and_presets,
)


def test_probe_returns_five_presets_with_transparent_fields(tmp_path: Path) -> None:
    """验证 --probe 严格返回 5 套预设，且纯本地零 API 版含两档 tiers 且 required_api_keys 为空。"""
    data_dir = tmp_path / "Utae_Data"
    mock_transport = httpx.MockTransport(lambda req: httpx.Response(404))
    with httpx.Client(transport=mock_transport) as client:
        report = probe_hardware_and_presets(data_dir, http_client=client)

    assert "hardware" in report
    assert "recommended_preset_id" in report
    presets = report["presets"]
    assert len(presets) == 5

    ids = [p["id"] for p in presets]
    assert ids == ["cuda_cloud", "pure_local", "directml_cloud", "cloud_full", "lite_single"]

    for p in presets:
        for field in (
            "name",
            "audio_profile",
            "analysis_profile",
            "tts_provider",
            "available",
            "unavailable_reason",
            "estimated_download_mb",
            "estimated_time_desc",
            "capabilities",
            "limitations",
            "required_api_keys",
            "recommended",
        ):
            assert field in p, f"预设 {p['id']} 缺少字段 {field}"
        assert isinstance(p["capabilities"], list) and len(p["capabilities"]) >= 1
        assert isinstance(p["limitations"], list) and len(p["limitations"]) >= 1

    pure_local = next(p for p in presets if p["id"] == "pure_local")
    assert pure_local["required_api_keys"] == []
    assert "tiers" in pure_local and len(pure_local["tiers"]) == 2
    tier_profiles = [t["analysis_profile"] for t in pure_local["tiers"]]
    assert tier_profiles == ["local_nlp", "local_llm"]
    for t in pure_local["tiers"]:
        assert t["required_api_keys"] == []

    lite = next(p for p in presets if p["id"] == "lite_single")
    assert lite["required_api_keys"] == []
    assert lite["estimated_download_mb"] == 0


def test_probe_recommendation_adapts_to_hardware_scenarios() -> None:
    """验证不同硬件条件下自动推荐结果合理：有 8GB N 卡推荐 cuda_cloud，无独显且有本地 Ollama 时纯本地默认选 local_llm。"""
    hw_gpu = {
        "platform": "win32",
        "cpu_cores": 12,
        "ram_total_mb": 32768,
        "disk_free_mb": 50_000,
        "disk_free_gb": 48.8,
        "nvidia_gpu": {"detected": True, "name": "RTX 4060 Ti", "vram_mb": 8192, "cuda_available": True},
        "directml": {"supported_os": True, "ort_directml_installed": False},
        "local_llm_service": {"running": False, "models": []},
    }
    rec_gpu = build_preset_recommendations(hw_gpu)
    assert rec_gpu["recommended_preset_id"] == "cuda_cloud"

    hw_cpu_ollama = {
        "platform": "win32",
        "cpu_cores": 8,
        "ram_total_mb": 16384,
        "disk_free_mb": 30_000,
        "disk_free_gb": 29.3,
        "nvidia_gpu": {"detected": False, "name": "", "vram_mb": 0, "cuda_available": False},
        "directml": {"supported_os": True, "ort_directml_installed": False},
        "local_llm_service": {"running": True, "service_type": "ollama", "models": ["qwen2.5:7b"]},
    }
    rec_cpu = build_preset_recommendations(hw_cpu_ollama)
    assert rec_cpu["recommended_preset_id"] == "pure_local"
    pure = next(p for p in rec_cpu["presets"] if p["id"] == "pure_local")
    assert pure["analysis_profile"] == "local_llm"
    assert pure["audio_profile"] == "local_cpu"


def test_check_config_skips_cloud_key_in_pure_local_mode(tmp_path: Path) -> None:
    """纯本地免 API 模式 (lite_single + local_nlp) 下 --check-config 必须跳过云端 Key 检查且返回 ok=True。"""
    data_dir = tmp_path / "Utae_Data"
    cfg = EngineConfig(
        audio_profile="lite_single",
        analysis_profile="local_nlp",
        deepseek=DeepSeekConfig(api_key=""),
    )
    diag = check_config_and_env(data_dir, cfg, check_network=False)
    assert diag["ok"] is True
    key_check = next(c for c in diag["checks"] if c["name"] == "cloud_llm_key")
    assert key_check["status"] == "skipped"


def test_check_config_multi_vendor_glm_reports_vendor_name(tmp_path: Path) -> None:
    """切换到智谱 GLM 时，--check-config 按 GLM 校验并在鉴权失败时清晰提示对应厂商名。"""
    data_dir = tmp_path / "Utae_Data"
    cfg = EngineConfig(
        audio_profile="lite_single",
        analysis_profile="cloud_llm",
        deepseek=DeepSeekConfig(provider="glm", api_key="glm-bad-key"),
    )
    assert cfg.deepseek.base_url == LLM_PROVIDER_PRESETS["glm"]["base_url"]
    assert cfg.deepseek.model == LLM_PROVIDER_PRESETS["glm"]["model"]

    # 模拟 GLM 返回 401 鉴权失败
    transport_401 = httpx.MockTransport(lambda req: httpx.Response(401, json={"error": "invalid key"}))
    with httpx.Client(transport=transport_401) as client:
        diag_fail = check_config_and_env(data_dir, cfg, check_network=True, http_client=client)
    assert diag_fail["ok"] is False
    assert diag_fail["profile"]["llm_provider"] == "glm"
    assert "智谱 GLM" in diag_fail["errors"][0]

    # 模拟 GLM 返回 200 连通成功
    transport_200 = httpx.MockTransport(lambda req: httpx.Response(200, json={"data": []}))
    with httpx.Client(transport=transport_200) as client:
        diag_ok = check_config_and_env(data_dir, cfg, check_network=True, http_client=client)
    assert diag_ok["ok"] is True


def test_multi_vendor_env_override_and_backward_compat(tmp_path: Path, monkeypatch) -> None:
    """验证 UTAE_LLM_* 通用环境变量覆盖多厂商配置，并向下兼容原 DEEPSEEK_API_KEY。"""
    data_dir = tmp_path / "Utae_Data"
    data_dir.mkdir()
    monkeypatch.delenv("DEEPSEEK_API_KEY", raising=False)
    monkeypatch.delenv("DEEPSEEK_BASE_URL", raising=False)
    monkeypatch.delenv("DEEPSEEK_MODEL", raising=False)

    monkeypatch.setenv("UTAE_LLM_PROVIDER", "glm")
    monkeypatch.setenv("UTAE_LLM_API_KEY", "sk-glm-123")
    monkeypatch.setenv("UTAE_USE_CN_MIRROR", "true")

    cfg = load_engine_config(data_dir=data_dir, env_file=tmp_path / "none.env")
    assert cfg.deepseek.provider == "glm"
    assert cfg.deepseek.api_key == "sk-glm-123"
    assert cfg.deepseek.base_url == LLM_PROVIDER_PRESETS["glm"]["base_url"]
    assert cfg.deepseek.model == LLM_PROVIDER_PRESETS["glm"]["model"]
    assert cfg.use_cn_mirror is True


def test_model_cache_externalization_mirror_and_clean(tmp_path: Path, monkeypatch) -> None:
    """验证模型缓存严格重定向至 {data_dir}/models/，开启镜像时注入 HF_ENDPOINT 且保留系统代理，并可清理。"""
    data_dir = tmp_path / "External_Utae_Data"
    for var in ("TORCH_HOME", "HF_HOME", "HUGGINGFACE_HUB_CACHE", "XDG_CACHE_HOME", "UTAE_MODELS_DIR"):
        monkeypatch.delenv(var, raising=False)
    monkeypatch.delenv("HF_ENDPOINT", raising=False)
    monkeypatch.setenv("HTTPS_PROXY", "http://127.0.0.1:7890")

    paths = configure_model_cache(data_dir, use_cn_mirror=True)
    assert os.environ["TORCH_HOME"] == str(paths.torch_dir)
    assert os.environ["HF_HOME"] == str(paths.hf_dir)
    assert os.environ["HUGGINGFACE_HUB_CACHE"] == str(paths.hf_hub_dir)
    assert os.environ["HF_ENDPOINT"] == "https://hf-mirror.com"
    assert os.environ["HTTPS_PROXY"] == "http://127.0.0.1:7890"

    # 写入模拟模型缓存后执行清理
    dummy_model = get_model_cache_paths(data_dir).onnx_dir / "dummy.onnx"
    dummy_model.write_bytes(b"0" * 4096)
    res = clean_model_cache(data_dir)
    assert res["existed"] is True
    assert res["freed_bytes"] >= 4096
    assert not dummy_model.exists()


def test_user_notes_three_layer_manual_alignment_schema() -> None:
    """验证 user_data/notes/{song_id}.json 三层手动对齐协议模型序列化与反序列化。"""
    notes = UserNotes(
        song_id="song_20261202_001",
        lyrics_offset_ms=-150,
        line_time_overrides=[
            LineTimeOverride(line_id="l_003", start_ms=12000, end_ms=15500, source="tap_sync"),
            LineTimeOverride(line_id="l_010", cascade_delta_ms=400, source="cascade"),
        ],
        starred_lines=["l_003"],
    )
    dumped = json.loads(notes.model_dump_json())
    assert dumped["lyrics_offset_ms"] == -150
    assert dumped["line_time_overrides"][0]["source"] == "tap_sync"
    assert dumped["line_time_overrides"][1]["cascade_delta_ms"] == 400
    assert UserNotes.model_validate(dumped) == notes
