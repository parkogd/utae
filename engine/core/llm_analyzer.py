"""Step 4: 多厂商 OpenAI 兼容云端 LLM 解析（DeepSeek/GLM/Qwen/Kimi 等）及共享解析协议。

支持：
- 多厂商预设与任意 OpenAI 兼容接口切换；
- 跨厂商 response_format={"type":"json_object"} 不兼容时自动降级纯提示词 JSON 模式重试；
- 自动剥离 <think>...</think> 思考块与 Markdown 代码块围栏；
- 保留 analyze_lyrics_with_llm 函数以 100% 向下兼容既有调用与测试。
"""

from __future__ import annotations

import asyncio
import json
import logging
import re
from typing import Any, Callable, Protocol, runtime_checkable

from openai import AsyncOpenAI
from pydantic import BaseModel, Field

from core.aligner import AlignedLineDraft
from core.models import DeepSeekConfig, LineItem, RhythmTag, TokenItem, VocabItem

logger = logging.getLogger(__name__)

# 长音判断正则：显式长音符「ー」或日语假名长音组合（あ段+あ、い段+い、う段+う、え段+い/え、お段+う/お）
_CHOUON_RE = re.compile(
    r"(ー"
    r"|[あかがさざただなはばぱまやらわぁ]あ"
    r"|[いきぎしじちぢにひびぴみりぃ]い"
    r"|[うくぐすずつづぬふぶぷむゆるぅゅ]う"
    r"|[えけげせぜてでねへべぺめれぇ][えい]"
    r"|[おこごそぞとどのほぼぽもよろをぉょ][おう]"
    r"|[アカガサザタダナハバパマヤラワァ]ア"
    r"|[イキギシジチヂニヒビピミリィ]イ"
    r"|[ウクグスズツヅヌフブプムユルゥュ]ウ"
    r"|[エケゲセゼテデネヘベペメレェ][エイ]"
    r"|[オコゴソゾトドノホボポモヨロヲォョ][オウ])"
)

_THINK_BLOCK_RE = re.compile(r"<think>.*?</think>", flags=re.IGNORECASE | re.DOTALL)


def detect_rhythm_tags(reading: str, existing: list[str] | None = None) -> list[RhythmTag]:
    """根据假名读音确定性标注促音(sokuon)、长音(chouon)、拨音(hatsuon)。"""
    tags: set[RhythmTag] = set()
    valid_tags = {"sokuon", "chouon", "hatsuon"}
    if existing:
        for t in existing:
            if t in valid_tags:
                tags.add(t)  # type: ignore[arg-type]

    if "っ" in reading or "ッ" in reading:
        tags.add("sokuon")
    if _CHOUON_RE.search(reading):
        tags.add("chouon")
    if "ん" in reading or "ン" in reading:
        tags.add("hatsuon")

    order: list[RhythmTag] = ["sokuon", "chouon", "hatsuon"]
    return [t for t in order if t in tags]


# ---------------------------------------------------------------------------
# 统一分析后端协议 & 共享分片响应模型
# ---------------------------------------------------------------------------


@runtime_checkable
class AnalysisBackend(Protocol):
    """可插拔歌词解析后端协议（cloud_llm / local_llm / local_nlp）。"""

    uses_gpu_vram: bool

    async def analyze(
        self,
        line_drafts: list[AlignedLineDraft],
        *,
        song_title: str,
        song_artist: str,
        on_progress: Callable[[float, str], None] | None = None,
    ) -> tuple[list[LineItem], dict[str, VocabItem]]: ...

    def unload(self) -> None: ...


class _LLMToken(BaseModel):
    surface: str
    reading: str = ""
    romaji: str = ""
    vocab_key: str | None = None
    is_ateji: bool = False
    rhythm_tags: list[str] = Field(default_factory=list)


class _LLMLine(BaseModel):
    id: str
    translation_natural: str = ""
    translation_literal: str = ""
    grammar_notes: list[str] = Field(default_factory=list)
    tokens: list[_LLMToken] = Field(default_factory=list)


class _LLMVocab(BaseModel):
    lemma: str
    reading: str
    pos: str = ""
    meaning_in_context: str = ""


class _LLMChunkResponse(BaseModel):
    lines: list[_LLMLine]
    vocab: dict[str, _LLMVocab] = Field(default_factory=dict)


SYSTEM_PROMPT = """你是一名精通日语语言学、J-Pop 歌词翻译与歌唱发音教学的专家。
你的任务是将输入的日语歌词逐句解析为严格合法的 JSON，供日语练唱软件 Utae 使用。

你必须遵守以下规则：
1. 只输出严格合法的 JSON 对象，不要包含任何 Markdown 代码块、思考过程或额外解释文字。
2. 对每一句歌词，结合输入提供的「官方原文 (original)」、「纯人声听写 (whisper_heard)」、「官方振假名提示 (ruby_hints，如有)」和「参考中文译文 (reference_translation)」进行综合判断：
   - 若官方汉字与实际唱音或 `ruby_hints` 振假名不一致（当て字 / 特殊唱音，例如写作「宇宙」唱作「そら」、写作「本気」唱作「マジ」），必须在对应 token 中将 reading 和 romaji 写成**实际唱音**，并将 `is_ateji` 设为 `true`！
   - 将句子切分为自然易唱的日语词片 (`tokens`)，保证所有 token 的 `surface` 拼接起来能完整还原该句原文。
   - `reading` 使用纯平假名（外来语可用片假名），`romaji` 使用标准赫本式罗马音（小写）。
   - `rhythm_tags` 数组可包含 `"sokuon"`（含促音っ）、`"chouon"`（含长音ー或长音元音）、`"hatsuon"`（含拨音ん）。
   - 为每句提供优美流畅的中文意译 (`translation_natural`)、逐词贴近原文结构的直译 (`translation_literal`)，以及 1~3 条简洁实用的简体中文语法/唱词注释 (`grammar_notes`)。
   - 为实词（动词、名词、形容词、副词及重要表达）分配本批次唯一的 `vocab_key`（如 `"k_1"`, `"k_2"`），并在顶层 `vocab` 对象中给出其原型 (`lemma`)、读音 (`reading`)、中文词性 (`pos`)、以及**结合本首歌语境的中文释义** (`meaning_in_context`)。助词、标点等无需建词典条目，`vocab_key` 设为 `null`。

输出 JSON 结构必须严格符合如下格式：
{
  "lines": [
    {
      "id": "l_001",
      "translation_natural": "自然意译",
      "translation_literal": "结构直译",
      "grammar_notes": ["〜ように：表示比喻，意为“如同……一般”"],
      "tokens": [
        {
          "surface": "沈む",
          "reading": "しずむ",
          "romaji": "shizumu",
          "vocab_key": "k_1",
          "is_ateji": false,
          "rhythm_tags": []
        }
      ]
    }
  ],
  "vocab": {
    "k_1": {
      "lemma": "沈む",
      "reading": "しずむ",
      "pos": "动词（五段）",
      "meaning_in_context": "沉没、沉沦（此处形容夕阳或情绪下沉）"
    }
  }
}"""

_SYSTEM_PROMPT = SYSTEM_PROMPT


def strip_think_and_fences(raw: str) -> str:
    """清理推理模型可能输出的 <think>...</think> 块、Markdown 代码围栏以及首尾说明文字。"""
    text = _THINK_BLOCK_RE.sub("", raw or "").strip()
    # 兼容未闭合的 <think> 前缀
    if "<think>" in text.lower() and "</think>" not in text.lower():
        idx = text.find("{")
        if idx >= 0:
            text = text[idx:]

    if text.startswith("```"):
        text = re.sub(r"^```[a-zA-Z0-9_-]*\s*", "", text)
        text = re.sub(r"\s*```$", "", text).strip()

    # 若文本首尾仍包含非 JSON 解释文字：用 raw_decode 精确提取首个合法 JSON 对象，
    # 可容忍尾随解释文字（"Extra data"）与前置说明文字
    decoder = json.JSONDecoder()
    pos = text.find("{")
    while pos != -1:
        try:
            _, end = decoder.raw_decode(text, pos)
            return text[pos:end].strip()
        except json.JSONDecodeError:
            pos = text.find("{", pos + 1)

    if not text.startswith("{"):
        first = text.find("{")
        last = text.rfind("}")
        if first != -1 and last != -1 and last > first:
            text = text[first : last + 1]
    return text.strip()


def _strip_json_fences(raw: str) -> str:
    return strip_think_and_fences(raw)


def _is_response_format_unsupported_error(exc: Exception) -> bool:
    """仅当 HTTP 400 且错误明确涉及 response_format / json_object / JSON mode 时才判定为不支持。

    其他 400（如 max_tokens 超限、模型名错误）与非 400 错误（401/429/5xx）一律不触发降级。
    """
    status_code = getattr(exc, "status_code", None)
    if status_code != 400:
        return False
    msg = str(exc).lower()
    return any(k in msg for k in ("response_format", "json_object", "json mode", "json_mode"))


def build_chunk_user_prompt(
    song_title: str,
    song_artist: str,
    chunk: list[AlignedLineDraft],
    *,
    strict_json_reminder: bool = False,
) -> str:
    line_payloads: list[dict[str, Any]] = []
    for ln in chunk:
        item: dict[str, Any] = {
            "id": ln.id,
            "original": ln.original,
            "whisper_heard": ln.whisper_heard,
            "reference_translation": ln.reference_translation,
        }
        if ln.ruby_hints:
            item["ruby_hints"] = [
                {"surface": rb, "reading": rt} for rb, rt in ln.ruby_hints
            ]
        line_payloads.append(item)

    payload = {
        "song": {"title": song_title, "artist": song_artist},
        "lines": line_payloads,
    }
    text = json.dumps(payload, ensure_ascii=False)
    if strict_json_reminder:
        text += "\n\n请仅输出严格合法的单个 JSON 对象，不要输出任何额外文字、思考过程或 Markdown 围栏。"
    return text


def merge_llm_chunk_results(
    line_drafts: list[AlignedLineDraft],
    chunk_results: list[_LLMChunkResponse],
) -> tuple[list[LineItem], dict[str, VocabItem]]:
    """合并所有分片结果，按 (lemma, reading) 全局去重词典并输出标准 LineItem 与 VocabItem。"""
    global_vocab: dict[str, VocabItem] = {}
    vocab_dedup_key_to_id: dict[tuple[str, str], str] = {}
    llm_line_by_id: dict[str, tuple[_LLMLine, dict[str, str]]] = {}

    for chunk_res in chunk_results:
        local_key_to_global: dict[str, str] = {}
        for local_key, v in chunk_res.vocab.items():
            dedup_key = (v.lemma.strip(), v.reading.strip())
            if dedup_key not in vocab_dedup_key_to_id:
                new_id = f"v_{len(global_vocab) + 1:03d}"
                vocab_dedup_key_to_id[dedup_key] = new_id
                global_vocab[new_id] = VocabItem(
                    lemma=v.lemma.strip(),
                    reading=v.reading.strip(),
                    pos=v.pos.strip(),
                    meaning_in_context=v.meaning_in_context.strip(),
                    tts_file=f"tts/{new_id}.opus",
                )
            local_key_to_global[local_key] = vocab_dedup_key_to_id[dedup_key]

        for ll in chunk_res.lines:
            llm_line_by_id[ll.id] = (ll, local_key_to_global)

    final_lines: list[LineItem] = []
    for draft in line_drafts:
        matched = llm_line_by_id.get(draft.id)
        if matched is None:
            final_lines.append(
                LineItem(
                    id=draft.id,
                    start_ms=draft.start_ms,
                    end_ms=draft.end_ms,
                    original=draft.original,
                    translation_natural=draft.reference_translation,
                    translation_literal=draft.reference_translation,
                    grammar_notes=[],
                    tts_file=f"tts/{draft.id}.opus",
                    tokens=[
                        TokenItem(
                            surface=draft.original,
                            reading=draft.original,
                            romaji="",
                            start_ms=draft.start_ms,
                            end_ms=draft.end_ms,
                            vocab_id=None,
                            is_ateji=False,
                            rhythm_tags=detect_rhythm_tags(draft.original),
                        )
                    ],
                )
            )
            continue

        ll, key_map = matched
        tokens: list[TokenItem] = []
        for t in ll.tokens:
            mapped_vid = key_map.get(t.vocab_key) if t.vocab_key else None
            tokens.append(
                TokenItem(
                    surface=t.surface,
                    reading=t.reading,
                    romaji=t.romaji,
                    start_ms=draft.start_ms,
                    end_ms=draft.end_ms,
                    vocab_id=mapped_vid,
                    is_ateji=bool(t.is_ateji),
                    rhythm_tags=detect_rhythm_tags(t.reading or t.surface, t.rhythm_tags),
                )
            )
        if not tokens:
            tokens.append(
                TokenItem(
                    surface=draft.original,
                    reading=draft.original,
                    romaji="",
                    start_ms=draft.start_ms,
                    end_ms=draft.end_ms,
                    rhythm_tags=detect_rhythm_tags(draft.original),
                )
            )

        final_lines.append(
            LineItem(
                id=draft.id,
                start_ms=draft.start_ms,
                end_ms=draft.end_ms,
                original=draft.original,
                translation_natural=ll.translation_natural or draft.reference_translation,
                translation_literal=ll.translation_literal or ll.translation_natural,
                grammar_notes=ll.grammar_notes,
                tts_file=f"tts/{draft.id}.opus",
                tokens=tokens,
            )
        )

    return final_lines, global_vocab


async def _analyze_chunk(
    client: AsyncOpenAI,
    *,
    model: str,
    max_retries: int,
    provider_label: str,
    song_title: str,
    song_artist: str,
    chunk: list[AlignedLineDraft],
    semaphore: asyncio.Semaphore,
    state: dict[str, bool],
    max_tokens: int = 4096,
) -> _LLMChunkResponse:
    """带重试、跨厂商 response_format 自动降级与严格 Pydantic 校验的单分片调用。"""
    last_exc: Exception | None = None
    attempt = 0
    async with semaphore:
        while attempt < max_retries:
            use_json_mode = state.get("use_json_mode", True)
            user_prompt = build_chunk_user_prompt(
                song_title,
                song_artist,
                chunk,
                strict_json_reminder=not use_json_mode,
            )
            kwargs: dict[str, Any] = {
                "model": model,
                "messages": [
                    {"role": "system", "content": SYSTEM_PROMPT},
                    {"role": "user", "content": user_prompt},
                ],
                "temperature": 0.2,
                "max_tokens": max_tokens,
            }
            if use_json_mode:
                kwargs["response_format"] = {"type": "json_object"}

            try:
                resp = await client.chat.completions.create(**kwargs)
                content = resp.choices[0].message.content or ""
                cleaned = strip_think_and_fences(content)
                data = json.loads(cleaned)
                return _LLMChunkResponse.model_validate(data)
            except Exception as exc:
                last_exc = exc
                if use_json_mode and _is_response_format_unsupported_error(exc):
                    logger.warning(
                        "%s 不支持 response_format=json_object，自动降级为纯提示词 JSON 模式重试: %s",
                        provider_label,
                        exc,
                    )
                    state["use_json_mode"] = False
                    # 降级重试不消耗正常重试次数，立即重来
                    continue

                attempt += 1
                logger.warning(
                    "%s 分片解析失败 (第 %d/%d 次，首句 %s): %s",
                    provider_label,
                    attempt,
                    max_retries,
                    chunk[0].id,
                    exc,
                )
                if attempt < max_retries:
                    await asyncio.sleep(min(2**attempt, 6))

    raise RuntimeError(
        f"{provider_label} 分片解析重试 {max_retries} 次后仍失败: {last_exc}"
    ) from last_exc


async def analyze_lyrics_with_llm(
    line_drafts: list[AlignedLineDraft],
    *,
    song_title: str,
    song_artist: str,
    config: DeepSeekConfig,
    client: AsyncOpenAI | None = None,
    on_progress: Callable[[float, str], None] | None = None,
) -> tuple[list[LineItem], dict[str, VocabItem]]:
    """调用云端 OpenAI 兼容 LLM 并发解析全曲歌词，合并去重词典并输出标准 LineItem 与 VocabItem。"""
    if not line_drafts:
        return [], {}

    provider_label = config.provider_display_name
    owns_client = client is None
    if client is None:
        if not config.api_key:
            raise ValueError(
                f"未配置 {provider_label} API Key。请在本地未跟踪的 Utae_Data/config.json 或 .env "
                "(UTAE_LLM_API_KEY / DEEPSEEK_API_KEY) 中配置。"
            )
        client = AsyncOpenAI(
            api_key=config.api_key,
            base_url=config.base_url,
            timeout=config.timeout_seconds,
        )

    chunk_size = max(1, config.lines_per_chunk)
    chunks = [line_drafts[i : i + chunk_size] for i in range(0, len(line_drafts), chunk_size)]
    semaphore = asyncio.Semaphore(4)
    state: dict[str, bool] = {"use_json_mode": True}

    if on_progress:
        on_progress(
            0.05,
            f"正在调用 {provider_label} ({config.model}) 解析 {len(line_drafts)} 句歌词（分 {len(chunks)} 批并发）...",
        )

    try:
        completed = 0

        async def _run_one(ch: list[AlignedLineDraft]) -> _LLMChunkResponse:
            nonlocal completed
            res = await _analyze_chunk(
                client,
                model=config.model,
                max_retries=config.max_retries,
                provider_label=provider_label,
                song_title=song_title,
                song_artist=song_artist,
                chunk=ch,
                semaphore=semaphore,
                state=state,
                max_tokens=config.effective_max_tokens,
            )
            completed += 1
            if on_progress:
                on_progress(
                    0.05 + 0.9 * (completed / len(chunks)),
                    f"已完成 {provider_label} 解析 ({completed}/{len(chunks)} 批)...",
                )
            return res

        chunk_results = await asyncio.gather(*(_run_one(ch) for ch in chunks))
    finally:
        if owns_client:
            await client.close()

    final_lines, global_vocab = merge_llm_chunk_results(line_drafts, chunk_results)

    if on_progress:
        on_progress(
            1.0,
            f"{provider_label} 解析完成（{len(final_lines)} 句，{len(global_vocab)} 个去重词条）",
        )

    return final_lines, global_vocab


class CloudLLMAnalyzer:
    """多厂商云端 OpenAI 兼容 LLM 分析后端（DeepSeek / 智谱 GLM / Qwen / Kimi / OpenAI 等）。"""

    uses_gpu_vram: bool = False

    def __init__(
        self,
        config: DeepSeekConfig,
        *,
        client: AsyncOpenAI | None = None,
    ) -> None:
        self._config = config
        self._client = client

    async def analyze(
        self,
        line_drafts: list[AlignedLineDraft],
        *,
        song_title: str,
        song_artist: str,
        on_progress: Callable[[float, str], None] | None = None,
    ) -> tuple[list[LineItem], dict[str, VocabItem]]:
        return await analyze_lyrics_with_llm(
            line_drafts,
            song_title=song_title,
            song_artist=song_artist,
            config=self._config,
            client=self._client,
            on_progress=on_progress,
        )

    def unload(self) -> None:
        return None
