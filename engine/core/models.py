"""Utae 制歌引擎 Pydantic v2 数据模型，严格对齐 SPEC.md 3.2、3.3 与 4.1 协议。"""

from __future__ import annotations

from datetime import datetime, timezone
from typing import Literal

from pydantic import BaseModel, Field, model_validator

RhythmTag = Literal["sokuon", "chouon", "hatsuon"]
LyricsSource = Literal[
    "manual",
    "netease",
    "lrclib",
    "utaten",
    "utanet",
    "bilibili_meta",
    "whisper_fallback",
]
AudioProfile = Literal[
    "local_cuda",
    "local_directml",
    "local_cpu",
    "cloud_full",
    "lite_single",
]
AnalysisProfile = Literal[
    "cloud_llm",
    "local_llm",
    "local_nlp",
]
TTSProvider = Literal["edge_tts", "local_onnx", "auto"]
AudioMode = Literal["dual", "single"]
AlignmentQuality = Literal["aligned", "synced_lyrics", "unaligned_estimate"]
LLMProvider = Literal[
    "deepseek",
    "glm",
    "qwen",
    "kimi",
    "siliconflow",
    "openai",
    "custom",
]

# 内置常见 OpenAI 兼容云端 LLM 厂商预设表（用户可任意改写 base_url / model 覆盖）
LLM_PROVIDER_PRESETS: dict[str, dict[str, str]] = {
    "deepseek": {
        "display_name": "DeepSeek",
        "base_url": "https://api.deepseek.com",
        "model": "deepseek-chat",
    },
    "glm": {
        "display_name": "智谱 GLM",
        "base_url": "https://open.bigmodel.cn/api/paas/v4",
        "model": "glm-4-flash",
    },
    "qwen": {
        "display_name": "通义千问 (DashScope)",
        "base_url": "https://dashscope.aliyuncs.com/compatible-mode/v1",
        "model": "qwen-plus",
    },
    "kimi": {
        "display_name": "月之暗面 Kimi",
        "base_url": "https://api.moonshot.cn/v1",
        "model": "moonshot-v1-8k",
    },
    "siliconflow": {
        "display_name": "硅基流动 (SiliconFlow)",
        "base_url": "https://api.siliconflow.cn/v1",
        "model": "Qwen/Qwen2.5-7B-Instruct",
    },
    "openai": {
        "display_name": "OpenAI",
        "base_url": "https://api.openai.com/v1",
        "model": "gpt-4o-mini",
    },
    "custom": {
        "display_name": "自定义 OpenAI 兼容接口",
        "base_url": "",
        "model": "",
    },
}

# 各厂商默认单次输出 max_tokens（兼容 GLM-4-Flash ≤4095、Kimi moonshot-v1-8k 上下文仅 8K 等较低上限）。
# 可通过 config.json 的 deepseek.max_tokens 或环境变量 UTAE_LLM_MAX_TOKENS 覆盖。
LLM_PROVIDER_MAX_TOKENS: dict[str, int] = {
    "deepseek": 8192,
    "glm": 4095,
    "qwen": 8192,
    "kimi": 3072,
    "siliconflow": 4096,
    "openai": 8192,
    "custom": 4096,
}


def _utc_now_iso() -> str:
    return (
        datetime.now(timezone.utc)
        .replace(microsecond=0)
        .isoformat()
        .replace("+00:00", "Z")
    )


# ---------------------------------------------------------------------------
# song_data.json Schema (SPEC 3.2)
# ---------------------------------------------------------------------------


class SongMeta(BaseModel):
    """歌曲元信息。"""

    title: str
    artist: str = "Unknown Artist"
    duration_ms: int = Field(ge=0)
    source_url: str = ""
    lyrics_source: LyricsSource = "manual"
    audio_mode: AudioMode = "dual"
    audio_profile: AudioProfile = "local_cuda"
    analysis_profile: AnalysisProfile = "cloud_llm"
    alignment_quality: AlignmentQuality = "aligned"
    lyrics_duration_mismatch: bool = False
    lyrics_span_ms: int = Field(default=0, ge=0)
    created_at: str = Field(default_factory=_utc_now_iso)


class TokenItem(BaseModel):
    """单句内的分词与唱音标注。"""

    surface: str
    reading: str = ""
    romaji: str = ""
    start_ms: int = Field(ge=0)
    end_ms: int = Field(ge=0)
    vocab_id: str | None = None
    tts_file: str = ""
    is_ateji: bool = False
    rhythm_tags: list[RhythmTag] = Field(default_factory=list)

    @model_validator(mode="after")
    def _ensure_valid_range(self) -> "TokenItem":
        if self.end_ms < self.start_ms:
            self.end_ms = self.start_ms
        return self


class LineItem(BaseModel):
    """单句歌词、双层翻译、语法解析与逐词列表。"""

    id: str
    start_ms: int = Field(ge=0)
    end_ms: int = Field(ge=0)
    original: str
    translation_natural: str = ""
    translation_literal: str = ""
    grammar_notes: list[str] = Field(default_factory=list)
    tts_file: str = ""
    tokens: list[TokenItem] = Field(default_factory=list)

    @model_validator(mode="after")
    def _ensure_valid_range(self) -> "LineItem":
        if self.end_ms < self.start_ms:
            self.end_ms = self.start_ms
        return self


class VocabItem(BaseModel):
    """全曲去重后的语境词典条目。"""

    lemma: str
    reading: str
    pos: str = ""
    meaning_in_context: str = ""
    tts_file: str = ""


class SongData(BaseModel):
    """完整的 song_data.json 根对象。"""

    schema_version: int = 1
    song_id: str
    meta: SongMeta
    lines: list[LineItem] = Field(default_factory=list)
    vocab: dict[str, VocabItem] = Field(default_factory=dict)


# ---------------------------------------------------------------------------
# user_data/notes/{song_id}.json Schema (SPEC 3.3 - 三层手动对齐协议)
# ---------------------------------------------------------------------------


class BreathMark(BaseModel):
    """单句内换气点标记。"""

    line_id: str
    after_token_index: int = Field(ge=0)


class ReadingOverride(BaseModel):
    """用户手动修正的单词唱音读音。"""

    line_id: str
    token_index: int = Field(ge=0)
    custom_reading: str
    custom_romaji: str = ""


class LineTimeOverride(BaseModel):
    """三层手动对齐协议：单句时间覆写、从本句起后续全部顺延 Δt 及客户端 Tap-to-Sync 落盘。"""

    line_id: str
    start_ms: int | None = Field(default=None, ge=0)
    end_ms: int | None = Field(default=None, ge=0)
    cascade_delta_ms: int = 0
    source: Literal["manual", "cascade", "tap_sync"] = "manual"

    @model_validator(mode="after")
    def _ensure_valid_override_range(self) -> "LineTimeOverride":
        if self.start_ms is not None and self.end_ms is not None and self.end_ms < self.start_ms:
            self.end_ms = self.start_ms
        return self


class UserNotes(BaseModel):
    """单曲动态学习记录与三层手动对轴配置，严格存于 user_data/notes/{song_id}.json。"""

    song_id: str
    updated_at: str = Field(default_factory=_utc_now_iso)
    preferred_pitch_semitones: int = Field(default=0, ge=-12, le=12)
    preferred_speed: float = Field(default=1.0, ge=0.5, le=2.0)
    lyrics_offset_ms: int = 0
    line_time_overrides: list[LineTimeOverride] = Field(default_factory=list)
    starred_lines: list[str] = Field(default_factory=list)
    breath_marks: list[BreathMark] = Field(default_factory=list)
    reading_overrides: list[ReadingOverride] = Field(default_factory=list)
    line_memos: dict[str, str] = Field(default_factory=dict)


# ---------------------------------------------------------------------------
# library_index.json Schema (SPEC 3.1)
# ---------------------------------------------------------------------------


class LibraryIndexEntry(BaseModel):
    """曲库索引中的单曲摘要。"""

    song_id: str
    title: str
    artist: str = "Unknown Artist"
    duration_ms: int = Field(ge=0)
    source_url: str = ""
    cover_file: str = "cover.jpg"
    created_at: str
    line_count: int = Field(default=0, ge=0)
    vocab_count: int = Field(default=0, ge=0)
    audio_mode: AudioMode = "dual"
    analysis_profile: AnalysisProfile = "cloud_llm"
    alignment_quality: AlignmentQuality = "aligned"


class LibraryIndex(BaseModel):
    """曲库总索引 library_index.json。"""

    schema_version: int = 1
    updated_at: str = Field(default_factory=_utc_now_iso)
    songs: list[LibraryIndexEntry] = Field(default_factory=list)


# ---------------------------------------------------------------------------
# Engine Config & Job Queue Models
# ---------------------------------------------------------------------------


class DeepSeekConfig(BaseModel):
    """多厂商 OpenAI 兼容云端 LLM 配置（保留类名以向下兼容，默认指向 DeepSeek）。"""

    provider: LLMProvider = "deepseek"
    api_key: str = ""
    base_url: str = ""
    model: str = ""
    timeout_seconds: float = 90.0
    max_retries: int = 3
    lines_per_chunk: int = 10
    max_tokens: int | None = Field(default=None, ge=1)

    @property
    def effective_max_tokens(self) -> int:
        """显式配置优先，否则取当前厂商预设的安全默认输出上限。"""
        if self.max_tokens:
            return self.max_tokens
        return LLM_PROVIDER_MAX_TOKENS.get(self.provider, 4096)

    @model_validator(mode="after")
    def _apply_provider_defaults(self) -> "DeepSeekConfig":
        preset = LLM_PROVIDER_PRESETS.get(self.provider, LLM_PROVIDER_PRESETS["deepseek"])
        if not self.base_url.strip():
            self.base_url = preset["base_url"]
        if not self.model.strip():
            self.model = preset["model"]
        return self

    @property
    def provider_display_name(self) -> str:
        preset = LLM_PROVIDER_PRESETS.get(self.provider)
        return preset["display_name"] if preset else self.provider


class LocalLLMConfig(BaseModel):
    """纯本地大模型解析配置（支持 Ollama/llama.cpp OpenAI 服务或内置 llama-cpp-python 加载 GGUF）。"""

    mode: Literal["openai_server", "gguf"] = "openai_server"
    base_url: str = "http://127.0.0.1:11434/v1"
    api_key: str = "ollama"
    model: str = "qwen2.5:7b"
    gguf_path: str = ""
    n_ctx: int = 4096
    n_gpu_layers: int = -1
    timeout_seconds: float = 120.0
    max_retries: int = 3
    lines_per_chunk: int = 6


class LocalNLPConfig(BaseModel):
    """纯本地零 API 传统日语分词 + 离线词典配置。"""

    dict_path: str = ""
    sudachi_mode: Literal["A", "B", "C"] = "C"


class CloudAudioConfig(BaseModel):
    """全云端音频分离（Replicate 等）与云端 Whisper 对齐配置。"""

    separation_provider: Literal["replicate", "custom"] = "replicate"
    replicate_api_token: str = ""
    replicate_api_base: str = "https://api.replicate.com/v1"
    replicate_model_version: str = (
        "25a173108cff36ef9f80f854c162d01df9e6528be175794b81158fa03836d953"
    )
    whisper_api_key: str = ""
    whisper_base_url: str = "https://api.openai.com/v1"
    whisper_model: str = "whisper-1"
    timeout_seconds: float = 180.0


class BilibiliConfig(BaseModel):
    """B 站抓取配置。"""

    cookies_file: str = ""
    cookies_from_browser: str = ""


class WhisperConfig(BaseModel):
    """faster-whisper 配置。"""

    model_size: str = "large-v3-turbo"
    compute_type: str = "int8_float16"
    device: str = "cuda"


class DemucsConfig(BaseModel):
    """Demucs / BS-RoFormer / ONNX DirectML 人声分离配置。

    model_name 可选值：
    - "htdemucs"（默认）：标准人声 / 流行推荐
    - "htdemucs_ft"：精细四轨
    - "bs_roformer"：歌姬 / 二次元人声增强（如初音未来 / Vocaloid）
    """

    model_name: str = "htdemucs"
    device: str = "cuda"
    onnx_model_path: str = ""


class TTSConfig(BaseModel):
    """可插拔语音预渲染配置（edge-tts / sherpa-onnx / auto）。"""

    provider: TTSProvider = "auto"
    voice: str = "ja-JP-NanamiNeural"
    line_rate: str = "-18%"
    vocab_rate: str = "-5%"
    max_concurrency: int = 5
    enabled: bool = True
    onnx_model_dir: str = ""
    onnx_speaker_id: int = 0
    onnx_speed: float = 1.0


class LyricsConfig(BaseModel):
    """多源歌词瀑布流检索与兜底策略配置。"""

    allow_whisper_fallback: bool = False
    source_timeout_seconds: float = 10.0


class EngineConfig(BaseModel):
    """引擎完整配置，对应 Utae_Data/config.json。"""

    audio_profile: AudioProfile = "local_cuda"
    analysis_profile: AnalysisProfile = "cloud_llm"
    use_cn_mirror: bool = True
    deepseek: DeepSeekConfig = Field(default_factory=DeepSeekConfig)
    local_llm: LocalLLMConfig = Field(default_factory=LocalLLMConfig)
    local_nlp: LocalNLPConfig = Field(default_factory=LocalNLPConfig)
    cloud_audio: CloudAudioConfig = Field(default_factory=CloudAudioConfig)
    bilibili: BilibiliConfig = Field(default_factory=BilibiliConfig)
    whisper: WhisperConfig = Field(default_factory=WhisperConfig)
    demucs: DemucsConfig = Field(default_factory=DemucsConfig)
    tts: TTSConfig = Field(default_factory=TTSConfig)
    lyrics: LyricsConfig = Field(default_factory=LyricsConfig)
    ffmpeg_path: str = ""


class JobSpec(BaseModel):
    """单个制歌任务定义（供 --jobs jobs.json 或 CLI 单曲模式使用）。"""

    job_id: str = "1"
    source_url: str = ""
    audio_path: str = ""
    title: str = ""
    artist: str = ""
    netease_id: int | None = None
    lyrics_text: str = ""
    lyrics_file: str = ""
    cover_path: str = ""
    song_id: str = ""
    allow_whisper_fallback: bool | None = None
    audio_profile: AudioProfile | None = None
    analysis_profile: AnalysisProfile | None = None
    tts_provider: TTSProvider | None = None
    demucs_model: str | None = None


class LyricsCandidate(BaseModel):
    """--search-lyrics 返回的单条多源候选歌词。"""

    id: str
    source: Literal["netease", "lrclib", "utaten", "utanet"]
    title: str
    artist: str = ""
    album: str = ""
    duration_ms: int | None = None
    line_count: int = Field(default=0, ge=0)
    has_timestamps: bool = False
    preview_lines: list[str] = Field(default_factory=list)
    lrc_text: str = ""
    netease_id: int | None = None
    duration_delta_sec: float | None = None
    duration_mismatch_warning: bool | None = None


class ProgressEvent(BaseModel):
    """输出到 stdout 的 JSONL 进度事件（SPEC 4.1）。"""

    job_id: str
    stage: str
    progress: float = Field(ge=0.0, le=1.0)
    message: str
    song_id: str | None = None
    error: str | None = None
    # 升级完成事件附带：提示客户端 user_data/notes 中的绝对时间/token 下标覆写可能已过期
    notes_may_be_stale: bool | None = None
    # 歌词时长与音频时长显著不一致提示（如 Game size 歌词配全曲音频）
    lyrics_duration_mismatch: bool | None = None
    lyrics_span_ms: int | None = None
    audio_duration_ms: int | None = None
    # --search-lyrics 多源候选预览负载
    query: str | None = None
    candidates: list[LyricsCandidate] | None = None
    source_errors: dict[str, str] | None = None
