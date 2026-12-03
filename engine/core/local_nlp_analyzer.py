"""纯本地零 API 日语分析后端 (local_nlp)：SudachiPy/fugashi + pykakasi + 离线词典。

特点：
- 严守零 API、零大模型、零网络请求；
- 输出精准分词、振假名、标准赫本式罗马音与促/长/拨音 rhythm_tags；
- 优先融合 UtaTen 官方 ruby_hints（识别当て字并标 is_ateji=True）及网易云/B站参考译文；
- 内置轻量离线日语核心词典 (core/data/jmdict_mini.json)，并支持外置 {data_dir}/models/dict/*.json；
- 无语法拆解或无参考译文时合规留空，绝不报错阻断。
"""

from __future__ import annotations

import json
import logging
import re
from pathlib import Path
from typing import Any, Callable

from core.aligner import AlignedLineDraft
from core.llm_analyzer import detect_rhythm_tags
from core.model_cache import get_model_cache_paths
from core.models import LineItem, LocalNLPConfig, TokenItem, VocabItem

logger = logging.getLogger(__name__)

_BUILTIN_DICT_PATH = Path(__file__).resolve().parent / "data" / "jmdict_mini.json"

# 常见 Sudachi / UniDic 词性 -> 简体中文词性映射
_POS_CN_MAP: dict[str, str] = {
    "名詞": "名词",
    "代名詞": "代词",
    "動詞": "动词",
    "形容詞": "形容词",
    "形状詞": "形容动词",
    "副詞": "副词",
    "連体詞": "连体词",
    "接続詞": "接续词",
    "感動詞": "感叹词",
    "助詞": "助词",
    "助動詞": "助动词",
    "接頭辞": "前缀",
    "接尾辞": "后缀",
    "補助記号": "标点",
    "記号": "符号",
}

_CONTENT_POS_SET = {"名詞", "代名詞", "動詞", "形容詞", "形状詞", "副詞"}

# 兜底纯 Python 平假名 -> 罗马音映射（当 pykakasi 不可用时保证输出可读）
_BASIC_KANA_ROMAJI: dict[str, str] = {
    "きゃ": "kya", "きゅ": "kyu", "きょ": "kyo",
    "しゃ": "sha", "しゅ": "shu", "しょ": "sho",
    "ちゃ": "cha", "ちゅ": "chu", "ちょ": "cho",
    "にゃ": "nya", "にゅ": "nyu", "にょ": "nyo",
    "ひゃ": "hya", "ひゅ": "hyu", "ひょ": "hyo",
    "みゃ": "mya", "みゅ": "myu", "みょ": "myo",
    "りゃ": "rya", "りゅ": "ryu", "りょ": "ryo",
    "ぎゃ": "gya", "ぎゅ": "gyu", "ぎょ": "gyo",
    "じゃ": "ja", "じゅ": "ju", "じょ": "jo",
    "びゃ": "bya", "びゅ": "byu", "びょ": "byo",
    "ぴゃ": "pya", "ぴゅ": "pyu", "ぴょ": "pyo",
    "あ": "a", "い": "i", "う": "u", "え": "e", "お": "o",
    "か": "ka", "き": "ki", "く": "ku", "け": "ke", "こ": "ko",
    "さ": "sa", "し": "shi", "す": "su", "せ": "se", "そ": "so",
    "た": "ta", "ち": "chi", "つ": "tsu", "て": "te", "と": "to",
    "な": "na", "に": "ni", "ぬ": "nu", "ね": "ne", "の": "no",
    "は": "ha", "ひ": "hi", "ふ": "fu", "へ": "he", "ほ": "ho",
    "ま": "ma", "み": "mi", "む": "mu", "め": "me", "も": "mo",
    "や": "ya", "ゆ": "yu", "よ": "yo",
    "ら": "ra", "り": "ri", "る": "ru", "れ": "re", "ろ": "ro",
    "わ": "wa", "を": "o", "ん": "n",
    "が": "ga", "ぎ": "gi", "ぐ": "gu", "げ": "ge", "ご": "go",
    "ざ": "za", "じ": "ji", "ず": "zu", "ぜ": "ze", "ぞ": "zo",
    "だ": "da", "ぢ": "ji", "づ": "zu", "で": "de", "ど": "do",
    "ば": "ba", "び": "bi", "ぶ": "bu", "べ": "be", "ぼ": "bo",
    "ぱ": "pa", "ぴ": "pi", "ぷ": "pu", "ぺ": "pe", "ぽ": "po",
    "ぁ": "a", "ぃ": "i", "ぅ": "u", "ぇ": "e", "ぉ": "o",
}

_FALLBACK_SPLIT_RE = re.compile(
    r"[\u4e00-\u9fff々〆ヵヶ]+|[\u3040-\u309f]+|[\u30a0-\u30ffー]+|[A-Za-z0-9]+|[^\s]"
)


def katakana_to_hiragana(text: str) -> str:
    """将全角片假名转换为平假名（保留长音符ー与其他字符）。"""
    out: list[str] = []
    for ch in text:
        code = ord(ch)
        if 0x30A1 <= code <= 0x30F6:
            out.append(chr(code - 0x60))
        else:
            out.append(ch)
    return "".join(out)


def _fallback_kana_to_romaji(reading: str) -> str:
    hira = katakana_to_hiragana(reading)
    res: list[str] = []
    i = 0
    n = len(hira)
    while i < n:
        ch = hira[i]
        if ch == "っ" and i + 1 < n:
            nxt = _BASIC_KANA_ROMAJI.get(hira[i + 1 : i + 3]) or _BASIC_KANA_ROMAJI.get(hira[i + 1], "")
            if nxt:
                res.append(nxt[0])
            i += 1
            continue
        if ch == "ー" and res:
            last = res[-1]
            if last and last[-1] in "aeiou":
                res.append(last[-1])
            i += 1
            continue
        pair = hira[i : i + 2]
        if pair in _BASIC_KANA_ROMAJI:
            res.append(_BASIC_KANA_ROMAJI[pair])
            i += 2
            continue
        if ch in _BASIC_KANA_ROMAJI:
            res.append(_BASIC_KANA_ROMAJI[ch])
        elif ch.isascii():
            res.append(ch.lower())
        i += 1
    return "".join(res)


class OfflineJapaneseDictionary:
    """轻量本地日语词典（内置 jmdict_mini.json + 可选外部词典扩展）。"""

    def __init__(
        self,
        *,
        custom_dict_path: str = "",
        data_dir: str | Path | None = None,
    ) -> None:
        self._entries: dict[str, dict[str, str]] = {}
        self._load_file(_BUILTIN_DICT_PATH)

        if data_dir is not None:
            dict_dir = get_model_cache_paths(data_dir).dict_dir
            if dict_dir.is_dir():
                for json_file in sorted(dict_dir.glob("*.json")):
                    self._load_file(json_file)

        if custom_dict_path.strip():
            self._load_file(Path(custom_dict_path.strip()))

    def _load_file(self, path: Path) -> None:
        if not path.is_file():
            return
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                for key, val in raw.items():
                    if isinstance(val, dict):
                        self._entries[str(key)] = {
                            "reading": str(val.get("reading", "")),
                            "pos": str(val.get("pos", "")),
                            "meaning": str(val.get("meaning", "")),
                        }
        except Exception as exc:
            logger.warning("加载离线词典失败 (%s): %s", path, exc)

    def lookup(self, lemma: str, surface: str = "") -> dict[str, str] | None:
        if lemma in self._entries:
            return self._entries[lemma]
        if surface and surface in self._entries:
            return self._entries[surface]
        return None

    def __len__(self) -> int:
        return len(self._entries)


class LocalNLPAnalyzer:
    """纯本地零 API 传统日语分词 + 假名/罗马音 + 离线词典分析器。"""

    uses_gpu_vram: bool = False

    def __init__(
        self,
        config: LocalNLPConfig | None = None,
        *,
        data_dir: str | Path | None = None,
    ) -> None:
        self._config = config or LocalNLPConfig()
        self._data_dir = Path(data_dir) if data_dir else None
        self._dictionary = OfflineJapaneseDictionary(
            custom_dict_path=self._config.dict_path,
            data_dir=self._data_dir,
        )
        self._sudachi_tokenizer: Any = None
        self._sudachi_mode: Any = None
        self._fugashi_tagger: Any = None
        self._kakasi: Any = None
        self._backend_name: str = "fallback"
        self._initialized: bool = False

    def _ensure_initialized(self) -> None:
        if self._initialized:
            return
        self._initialized = True

        # 1. 优先加载 SudachiPy
        try:
            from sudachipy import dictionary as sudachi_dict
            from sudachipy import tokenizer as sudachi_tok

            dict_obj = sudachi_dict.Dictionary()
            self._sudachi_tokenizer = (
                dict_obj.tokenizer() if hasattr(dict_obj, "tokenizer") else dict_obj.create()
            )
            mode_map = {
                "A": sudachi_tok.Tokenizer.SplitMode.A,
                "B": sudachi_tok.Tokenizer.SplitMode.B,
                "C": sudachi_tok.Tokenizer.SplitMode.C,
            }
            self._sudachi_mode = mode_map.get(
                self._config.sudachi_mode, sudachi_tok.Tokenizer.SplitMode.C
            )
            self._backend_name = "sudachipy"
        except Exception as exc:
            logger.debug("SudachiPy 不可用，尝试 fugashi: %s", exc)
            try:
                import fugashi

                self._fugashi_tagger = fugashi.Tagger()
                self._backend_name = "fugashi"
            except Exception as exc2:
                logger.warning(
                    "未检测到 SudachiPy 或 fugashi，将使用内置正则兜底切分。建议安装 local-nlp 扩展组: %s",
                    exc2,
                )
                self._backend_name = "fallback"

        # 2. 加载 pykakasi 用于标准赫本罗马音与兜底假名
        try:
            import pykakasi

            self._kakasi = pykakasi.kakasi()
        except Exception as exc:
            logger.debug("pykakasi 不可用，将使用内置假名转罗马音表: %s", exc)
            self._kakasi = None

    def _to_romaji(self, reading_or_text: str) -> str:
        if not reading_or_text:
            return ""
        if self._kakasi is not None:
            try:
                parts = self._kakasi.convert(reading_or_text)
                romaji = "".join(str(p.get("hepburn", "")) for p in parts).strip().lower()
                if romaji:
                    return romaji
            except Exception:
                pass
        return _fallback_kana_to_romaji(reading_or_text)

    def _to_hiragana(self, text: str) -> str:
        if not text:
            return ""
        if self._kakasi is not None:
            try:
                parts = self._kakasi.convert(text)
                hira = "".join(str(p.get("hira", "")) for p in parts).strip()
                if hira:
                    return hira
            except Exception:
                pass
        return katakana_to_hiragana(text)

    def _tokenize_line(self, text: str) -> list[dict[str, str]]:
        """返回 [{surface, lemma, reading, pos_jp, pos_cn}] 列表。"""
        self._ensure_initialized()
        results: list[dict[str, str]] = []

        if self._sudachi_tokenizer is not None:
            morphemes = self._sudachi_tokenizer.tokenize(text, self._sudachi_mode)
            for m in morphemes:
                surface = m.surface()
                if not surface:
                    continue
                pos_tuple = m.part_of_speech()
                pos_jp = pos_tuple[0] if pos_tuple else ""
                lemma = m.dictionary_form() or surface
                raw_reading = m.reading_form() or ""
                reading = katakana_to_hiragana(raw_reading) if raw_reading else self._to_hiragana(surface)
                results.append(
                    {
                        "surface": surface,
                        "lemma": lemma,
                        "reading": reading,
                        "pos_jp": pos_jp,
                        "pos_cn": _POS_CN_MAP.get(pos_jp, pos_jp),
                    }
                )
            return results

        if self._fugashi_tagger is not None:
            for word in self._fugashi_tagger(text):
                surface = word.surface
                if not surface:
                    continue
                feat = word.feature
                pos_jp = getattr(feat, "pos1", "") or ""
                lemma = getattr(feat, "lemma", None) or surface
                raw_kana = getattr(feat, "kana", None) or ""
                reading = katakana_to_hiragana(raw_kana) if raw_kana else self._to_hiragana(surface)
                results.append(
                    {
                        "surface": surface,
                        "lemma": lemma,
                        "reading": reading,
                        "pos_jp": pos_jp,
                        "pos_cn": _POS_CN_MAP.get(pos_jp, pos_jp),
                    }
                )
            return results

        # 兜底切分：按汉字/平假名/片假名/拉丁连续段切分
        for seg in _FALLBACK_SPLIT_RE.findall(text):
            dict_hit = self._dictionary.lookup(seg)
            reading = dict_hit["reading"] if dict_hit and dict_hit["reading"] else self._to_hiragana(seg)
            pos_cn = dict_hit["pos"] if dict_hit else ""
            pos_jp = "名詞" if dict_hit else ""
            results.append(
                {
                    "surface": seg,
                    "lemma": seg,
                    "reading": reading,
                    "pos_jp": pos_jp,
                    "pos_cn": pos_cn,
                }
            )
        return results

    async def analyze(
        self,
        line_drafts: list[AlignedLineDraft],
        *,
        song_title: str,
        song_artist: str,
        on_progress: Callable[[float, str], None] | None = None,
    ) -> tuple[list[LineItem], dict[str, VocabItem]]:
        """纯本地零网络解析全曲歌词，输出标准 LineItem 与去重 VocabItem。"""
        if not line_drafts:
            return [], {}

        self._ensure_initialized()
        if on_progress:
            on_progress(
                0.10,
                f"正在使用纯本地零 API 引擎 ({self._backend_name} + 离线词典) 解析 {len(line_drafts)} 句歌词...",
            )

        global_vocab: dict[str, VocabItem] = {}
        vocab_key_to_id: dict[tuple[str, str], str] = {}
        final_lines: list[LineItem] = []

        total = len(line_drafts)
        for idx, draft in enumerate(line_drafts, start=1):
            ruby_map: dict[str, str] = {
                rb.strip(): katakana_to_hiragana(rt.strip())
                for rb, rt in draft.ruby_hints
                if rb.strip() and rt.strip()
            }

            raw_tokens = self._tokenize_line(draft.original)
            tokens: list[TokenItem] = []

            for rt in raw_tokens:
                surface = rt["surface"]
                lemma = rt["lemma"]
                reading = rt["reading"] or surface
                pos_jp = rt["pos_jp"]
                pos_cn = rt["pos_cn"]
                is_ateji = False

                # 优先融合 UtaTen 官方振假名提示（识别当て字特殊唱音）
                if surface in ruby_map:
                    hint_reading = ruby_map[surface]
                    if hint_reading and hint_reading != reading:
                        is_ateji = True
                    if hint_reading:
                        reading = hint_reading

                romaji = self._to_romaji(reading)
                rhythm_tags = detect_rhythm_tags(reading)

                # 查询离线词典并生成去重词典条目
                vocab_id: str | None = None
                dict_entry = self._dictionary.lookup(lemma, surface)
                is_content_word = (pos_jp in _CONTENT_POS_SET) or (dict_entry is not None)
                if is_content_word and surface.strip() and not surface.isspace():
                    if dict_entry is not None:
                        v_reading = dict_entry["reading"] or reading
                        v_pos = dict_entry["pos"] or pos_cn
                        v_meaning = dict_entry["meaning"]
                        dedup_key = (lemma, v_reading)
                        if dedup_key not in vocab_key_to_id:
                            vid = f"v_{len(global_vocab) + 1:03d}"
                            vocab_key_to_id[dedup_key] = vid
                            global_vocab[vid] = VocabItem(
                                lemma=lemma,
                                reading=v_reading,
                                pos=v_pos,
                                meaning_in_context=v_meaning,
                                tts_file=f"tts/{vid}.opus",
                            )
                        vocab_id = vocab_key_to_id[dedup_key]

                tokens.append(
                    TokenItem(
                        surface=surface,
                        reading=reading,
                        romaji=romaji,
                        start_ms=draft.start_ms,
                        end_ms=draft.end_ms,
                        vocab_id=vocab_id,
                        is_ateji=is_ateji,
                        rhythm_tags=rhythm_tags,
                    )
                )

            if not tokens:
                tokens.append(
                    TokenItem(
                        surface=draft.original,
                        reading=self._to_hiragana(draft.original),
                        romaji=self._to_romaji(draft.original),
                        start_ms=draft.start_ms,
                        end_ms=draft.end_ms,
                        rhythm_tags=detect_rhythm_tags(draft.original),
                    )
                )

            # 优先保留网易云/B站参考译文；无译文及语法拆解时合规留空，绝不阻断
            final_lines.append(
                LineItem(
                    id=draft.id,
                    start_ms=draft.start_ms,
                    end_ms=draft.end_ms,
                    original=draft.original,
                    translation_natural=draft.reference_translation.strip(),
                    translation_literal="",
                    grammar_notes=[],
                    tts_file=f"tts/{draft.id}.opus",
                    tokens=tokens,
                )
            )

            if on_progress and (idx % 5 == 0 or idx == total):
                on_progress(
                    0.10 + 0.88 * (idx / total),
                    f"纯本地解析进度 ({idx}/{total} 句)...",
                )

        if on_progress:
            on_progress(
                1.0,
                f"纯本地零 API 解析完成（{len(final_lines)} 句，命中 {len(global_vocab)} 个离线词典词条）",
            )
        return final_lines, global_vocab

    def unload(self) -> None:
        return None
