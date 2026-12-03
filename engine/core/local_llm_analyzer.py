"""纯本地大模型解析后端 (local_llm)：支持直连本机 Ollama/llama.cpp 服务或按需加载本地 GGUF 模型。

严守显存串行调度规范：
- 当 mode="gguf" 时，uses_gpu_vram=True，需在 Demucs 与 Whisper 卸载释放显存后再加载，
  推理结束后立即调用 unload() 释放 8GB 显存避免 OOM。
"""

from __future__ import annotations

import asyncio
import gc
import json
import logging
from pathlib import Path
from typing import Any, Callable

from openai import AsyncOpenAI

from core.aligner import AlignedLineDraft
from core.llm_analyzer import (
    SYSTEM_PROMPT,
    _LLMChunkResponse,
    _analyze_chunk,
    build_chunk_user_prompt,
    merge_llm_chunk_results,
    strip_think_and_fences,
)
from core.model_cache import get_model_cache_paths
from core.models import LineItem, LocalLLMConfig, VocabItem

logger = logging.getLogger(__name__)


class LocalLLMAnalyzer:
    """纯本地免云端 API 的大模型分析后端。"""

    def __init__(
        self,
        config: LocalLLMConfig,
        *,
        data_dir: str | Path | None = None,
        client: AsyncOpenAI | None = None,
        gguf_loader: Callable[[Path, LocalLLMConfig], Any] | None = None,
    ) -> None:
        self._config = config
        self._data_dir = Path(data_dir) if data_dir else None
        self._client = client
        self._gguf_loader = gguf_loader
        self._llama: Any = None
        self.uses_gpu_vram: bool = config.mode == "gguf"

    def resolve_gguf_path(self) -> Path:
        """解析本地 GGUF 模型路径（优先 config.gguf_path，其次 {data_dir}/models/gguf/*.gguf）。"""
        if self._config.gguf_path.strip():
            p = Path(self._config.gguf_path.strip())
            if p.is_file():
                return p
            raise FileNotFoundError(f"配置的 GGUF 模型文件不存在: {p}")

        if self._data_dir is not None:
            gguf_dir = get_model_cache_paths(self._data_dir).gguf_dir
            gguf_dir.mkdir(parents=True, exist_ok=True)
            candidates = sorted(gguf_dir.glob("*.gguf"))
            if candidates:
                return candidates[0]
            raise FileNotFoundError(
                f"未在 {gguf_dir} 找到本地 GGUF 模型文件 (*.gguf)。"
                "请将量化模型（如 qwen2.5-7b-instruct-q4_k_m.gguf）放入该目录，或在 config.json 中指定 local_llm.gguf_path。"
            )
        raise FileNotFoundError("未配置 local_llm.gguf_path，且未提供 data_dir 扫描外置模型目录。")

    def _ensure_gguf_loaded(self) -> Any:
        if self._llama is not None:
            return self._llama
        model_path = self.resolve_gguf_path()
        if self._gguf_loader is not None:
            self._llama = self._gguf_loader(model_path, self._config)
            return self._llama

        try:
            from llama_cpp import Llama
        except ImportError as exc:
            raise ImportError(
                "未安装 llama-cpp-python。首选零编译方案：将 local_llm.mode 设为 'openai_server' 直连本机 Ollama 服务；"
                "或运行 setup_env.bat cuda --with-llm 安装预编译 CUDA 轮子。"
            ) from exc

        logger.info(
            "正在按需加载本地 GGUF 模型: %s (n_ctx=%d, n_gpu_layers=%d)...",
            model_path.name,
            self._config.n_ctx,
            self._config.n_gpu_layers,
        )
        self._llama = Llama(
            model_path=str(model_path),
            n_ctx=self._config.n_ctx,
            n_gpu_layers=self._config.n_gpu_layers,
            verbose=False,
        )
        return self._llama

    def _run_gguf_chunk(
        self,
        song_title: str,
        song_artist: str,
        chunk: list[AlignedLineDraft],
    ) -> _LLMChunkResponse:
        llama = self._ensure_gguf_loaded()
        user_prompt = build_chunk_user_prompt(
            song_title, song_artist, chunk, strict_json_reminder=True
        )
        last_exc: Exception | None = None
        for attempt in range(1, self._config.max_retries + 1):
            try:
                resp = llama.create_chat_completion(
                    messages=[
                        {"role": "system", "content": SYSTEM_PROMPT},
                        {"role": "user", "content": user_prompt},
                    ],
                    temperature=0.2,
                    max_tokens=4096,
                )
                content = resp["choices"][0]["message"]["content"] or ""
                cleaned = strip_think_and_fences(content)
                data = json.loads(cleaned)
                return _LLMChunkResponse.model_validate(data)
            except Exception as exc:
                last_exc = exc
                logger.warning(
                    "本地 GGUF 分片解析失败 (第 %d/%d 次，首句 %s): %s",
                    attempt,
                    self._config.max_retries,
                    chunk[0].id,
                    exc,
                )
        raise RuntimeError(
            f"本地 GGUF 分片解析重试 {self._config.max_retries} 次后仍失败: {last_exc}"
        ) from last_exc

    async def analyze(
        self,
        line_drafts: list[AlignedLineDraft],
        *,
        song_title: str,
        song_artist: str,
        on_progress: Callable[[float, str], None] | None = None,
    ) -> tuple[list[LineItem], dict[str, VocabItem]]:
        if not line_drafts:
            return [], {}

        chunk_size = max(1, self._config.lines_per_chunk)
        chunks = [line_drafts[i : i + chunk_size] for i in range(0, len(line_drafts), chunk_size)]

        if self._config.mode == "gguf":
            if on_progress:
                on_progress(0.05, f"正在按需加载本地 GGUF 模型解析 {len(line_drafts)} 句歌词...")
            chunk_results: list[_LLMChunkResponse] = []
            for idx, ch in enumerate(chunks, start=1):
                res = await asyncio.to_thread(self._run_gguf_chunk, song_title, song_artist, ch)
                chunk_results.append(res)
                if on_progress:
                    on_progress(
                        0.05 + 0.9 * (idx / len(chunks)),
                        f"本地 GGUF 解析进度 ({idx}/{len(chunks)} 批)...",
                    )
            final_lines, global_vocab = merge_llm_chunk_results(line_drafts, chunk_results)
            if on_progress:
                on_progress(
                    1.0,
                    f"本地 GGUF 解析完成（{len(final_lines)} 句，{len(global_vocab)} 个去重词条）",
                )
            return final_lines, global_vocab

        # mode == "openai_server": 直连本机 Ollama / llama.cpp OpenAI 兼容服务（免云端 API Key）
        owns_client = self._client is None
        client = self._client or AsyncOpenAI(
            api_key=self._config.api_key or "ollama",
            base_url=self._config.base_url,
            timeout=self._config.timeout_seconds,
        )
        # 本地服务默认单并发，避免显存/KV Cache 峰值过高
        semaphore = asyncio.Semaphore(1)
        state: dict[str, bool] = {"use_json_mode": True}

        if on_progress:
            on_progress(
                0.05,
                f"正在连接本机大模型 ({self._config.model}) 解析 {len(line_drafts)} 句歌词...",
            )

        try:
            chunk_results = []
            for idx, ch in enumerate(chunks, start=1):
                res = await _analyze_chunk(
                    client,
                    model=self._config.model,
                    max_retries=self._config.max_retries,
                    provider_label=f"本地大模型({self._config.model})",
                    song_title=song_title,
                    song_artist=song_artist,
                    chunk=ch,
                    semaphore=semaphore,
                    state=state,
                )
                chunk_results.append(res)
                if on_progress:
                    on_progress(
                        0.05 + 0.9 * (idx / len(chunks)),
                        f"本地大模型解析进度 ({idx}/{len(chunks)} 批)...",
                    )
        finally:
            if owns_client:
                await client.close()

        final_lines, global_vocab = merge_llm_chunk_results(line_drafts, chunk_results)
        if on_progress:
            on_progress(
                1.0,
                f"本地大模型解析完成（{len(final_lines)} 句，{len(global_vocab)} 个去重词条）",
            )
        return final_lines, global_vocab

    def unload(self) -> None:
        """立即卸载本地 GGUF 模型并彻底释放 GPU 显存。"""
        if self._llama is not None:
            close_fn = getattr(self._llama, "close", None)
            if callable(close_fn):
                try:
                    close_fn()
                except Exception:
                    pass
            del self._llama
            self._llama = None
        gc.collect()
        try:
            import torch

            if torch.cuda.is_available():
                torch.cuda.empty_cache()
                torch.cuda.ipc_collect()
        except Exception:
            pass
