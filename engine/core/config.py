"""引擎配置加载：从 {data_dir}/config.json 读取，并支持本地未跟踪 .env / 环境变量覆盖。"""

from __future__ import annotations

import json
import logging
import os
from pathlib import Path

from dotenv import load_dotenv

from core.models import EngineConfig, LLM_PROVIDER_PRESETS

logger = logging.getLogger(__name__)

_PLACEHOLDER_KEYS = {
    "YOUR_DEEPSEEK_API_KEY_HERE",
    "YOUR_LLM_API_KEY_HERE",
    "YOUR_REPLICATE_API_TOKEN_HERE",
    "YOUR_WHISPER_API_KEY_HERE",
    "sk-your-key",
}


def _parse_bool_env(val: str) -> bool:
    return val.strip().lower() in {"1", "true", "yes", "on"}


def load_engine_config(
    data_dir: str | Path | None = None,
    config_path: str | Path | None = None,
    env_file: str | Path | None = None,
) -> EngineConfig:
    """加载引擎配置。

    优先级（由低到高）：
    1. EngineConfig 默认值
    2. config.json（显式 config_path 或 {data_dir}/config.json）
    3. 本地 .env 文件与进程环境变量：
       - 通用云端 LLM：UTAE_LLM_PROVIDER / UTAE_LLM_API_KEY / UTAE_LLM_BASE_URL / UTAE_LLM_MODEL
       - 向下兼容 DeepSeek：DEEPSEEK_API_KEY / DEEPSEEK_BASE_URL / DEEPSEEK_MODEL
       - 本地大模型 / 云端音频 / 镜像 / 杂项：
         UTAE_LOCAL_LLM_BASE_URL / UTAE_LOCAL_LLM_MODEL / UTAE_LOCAL_LLM_GGUF
         REPLICATE_API_TOKEN / UTAE_WHISPER_API_KEY / UTAE_WHISPER_BASE_URL
         UTAE_USE_CN_MIRROR / UTAE_COOKIES_FILE / UTAE_FFMPEG_PATH
    """
    candidate_envs: list[Path] = []
    if env_file:
        candidate_envs.append(Path(env_file))
    else:
        repo_root = Path(__file__).resolve().parents[2]
        engine_dir = Path(__file__).resolve().parents[1]
        candidate_envs.extend([repo_root / ".env", engine_dir / ".env"])
        if data_dir:
            candidate_envs.append(Path(data_dir) / ".env")

    for env_path in candidate_envs:
        if env_path.is_file():
            load_dotenv(env_path, override=False)
            logger.debug("已加载本地环境变量文件: %s", env_path)

    resolved_config: Path | None = None
    if config_path:
        resolved_config = Path(config_path)
    elif data_dir:
        resolved_config = Path(data_dir) / "config.json"

    raw_data: dict = {}
    if resolved_config and resolved_config.is_file():
        try:
            raw_data = json.loads(resolved_config.read_text(encoding="utf-8"))
            logger.info("已加载配置文件: %s", resolved_config)
        except (OSError, json.JSONDecodeError) as exc:
            raise ValueError(f"配置文件解析失败 ({resolved_config}): {exc}") from exc
    else:
        logger.debug("未找到 config.json，使用默认配置与环境变量。")

    cfg = EngineConfig.model_validate(raw_data)

    # 1. 云端 LLM 厂商与密钥覆盖
    #    - 通用 UTAE_LLM_* 对任何厂商生效；
    #    - 遗留 DEEPSEEK_* 仅在最终 provider == "deepseek" 时生效，
    #      严禁把 DeepSeek 的 Key / base_url / model 发往 GLM 等其他厂商。
    env_provider = os.environ.get("UTAE_LLM_PROVIDER", "").strip().lower()
    if env_provider:
        if env_provider not in LLM_PROVIDER_PRESETS:
            raise ValueError(
                f"未知的 UTAE_LLM_PROVIDER='{env_provider}'，合法取值: "
                f"{', '.join(sorted(LLM_PROVIDER_PRESETS))}。"
                "如需接入其他 OpenAI 兼容中转站，请设为 custom 并配置 UTAE_LLM_BASE_URL 与 UTAE_LLM_MODEL。"
            )
        old_preset = LLM_PROVIDER_PRESETS.get(cfg.deepseek.provider, {})
        new_preset = LLM_PROVIDER_PRESETS[env_provider]
        cfg.deepseek.provider = env_provider  # type: ignore[assignment]
        if cfg.deepseek.base_url == old_preset.get("base_url", "") or not cfg.deepseek.base_url:
            cfg.deepseek.base_url = new_preset["base_url"]
        if cfg.deepseek.model == old_preset.get("model", "") or not cfg.deepseek.model:
            cfg.deepseek.model = new_preset["model"]

    legacy_ok = cfg.deepseek.provider == "deepseek"

    def _llm_env(primary: str, legacy: str) -> str:
        value = os.environ.get(primary, "").strip()
        if not value and legacy_ok:
            value = os.environ.get(legacy, "").strip()
        return value

    if env_key := _llm_env("UTAE_LLM_API_KEY", "DEEPSEEK_API_KEY"):
        cfg.deepseek.api_key = env_key

    if env_url := _llm_env("UTAE_LLM_BASE_URL", "DEEPSEEK_BASE_URL"):
        cfg.deepseek.base_url = env_url

    if env_model := _llm_env("UTAE_LLM_MODEL", "DEEPSEEK_MODEL"):
        cfg.deepseek.model = env_model

    if env_max_tokens := os.environ.get("UTAE_LLM_MAX_TOKENS", "").strip():
        try:
            cfg.deepseek.max_tokens = max(1, int(env_max_tokens))
        except ValueError:
            raise ValueError(f"UTAE_LLM_MAX_TOKENS 必须是正整数，当前值: {env_max_tokens!r}") from None

    # 2. 本地大模型与云端音频环境变量覆盖
    if env_local_url := os.environ.get("UTAE_LOCAL_LLM_BASE_URL", "").strip():
        cfg.local_llm.base_url = env_local_url
    if env_local_model := os.environ.get("UTAE_LOCAL_LLM_MODEL", "").strip():
        cfg.local_llm.model = env_local_model
    if env_gguf := os.environ.get("UTAE_LOCAL_LLM_GGUF", "").strip():
        cfg.local_llm.gguf_path = env_gguf

    if env_rep := os.environ.get("REPLICATE_API_TOKEN", "").strip():
        cfg.cloud_audio.replicate_api_token = env_rep
    if env_w_key := os.environ.get("UTAE_WHISPER_API_KEY", "").strip():
        cfg.cloud_audio.whisper_api_key = env_w_key
    if env_w_url := os.environ.get("UTAE_WHISPER_BASE_URL", "").strip():
        cfg.cloud_audio.whisper_base_url = env_w_url

    # 3. 镜像、B 站与 FFmpeg 覆盖
    if env_mirror := os.environ.get("UTAE_USE_CN_MIRROR", "").strip():
        cfg.use_cn_mirror = _parse_bool_env(env_mirror)
    if env_cookies := os.environ.get("UTAE_COOKIES_FILE", "").strip():
        cfg.bilibili.cookies_file = env_cookies
    if env_ffmpeg := os.environ.get("UTAE_FFMPEG_PATH", "").strip():
        cfg.ffmpeg_path = env_ffmpeg

    # 4. 清理模板占位符，避免误以为已配置有效密钥
    if cfg.deepseek.api_key.strip() in _PLACEHOLDER_KEYS:
        cfg.deepseek.api_key = ""
    if cfg.cloud_audio.replicate_api_token.strip() in _PLACEHOLDER_KEYS:
        cfg.cloud_audio.replicate_api_token = ""
    if cfg.cloud_audio.whisper_api_key.strip() in _PLACEHOLDER_KEYS:
        cfg.cloud_audio.whisper_api_key = ""

    return cfg
