# Utae 技术规格说明书（SPEC）

## 1. 项目概览
- **软件名称**：Utae（歌え）
- **核心目标**：电脑端联网+GPU快速制作离线歌曲包（`.utae`），Windows 与 Android 双端 100% 离线高效学唱日语歌。
- **目标硬件与运行环境**：
  - 制歌宿主机：Windows + NVIDIA RTX 4060 Ti 8GB (CUDA)
  - 练唱终端：Windows 桌面端（`.exe`）、Android 手机端（`.apk`）
- **技术栈**：
  - 制歌引擎 (`engine/`)：Python 3.11+ (`uv` 隔离环境) + `yt-dlp` + `Demucs (CUDA)` + `faster-whisper` / 强制对齐 + `edge-tts` + OpenAI SDK (DeepSeek) + `ffmpeg`
  - 双端客户端 (`app/`)：Flutter (Windows + Android 单代码库) + `media_kit` (`libmpv` 双轨同步混音、原调播放与 `0.5x~1.5x` 保调变速 `scaletempo2`) + 轻量本地音效播放（点击单词零延迟发音）
  - 打包与发版：GitHub Actions 云端自动编译输出 Windows 绿色包/安装包 (`Inno Setup`) 与 Android `.apk`

---

## 2. 仓库目录结构

```text
utae/
├── GEMINI.md                     # Antigravity 常驻开发规范
├── SPEC.md                       # 本技术规格书
├── engine/                       # Python 按需制歌引擎
│   ├── pyproject.toml            # uv 依赖配置（含 PyTorch CUDA 源）
│   ├── setup_env.bat             # 一键初始化隔离环境脚本
│   ├── main.py                   # CLI 入口（输出 JSONL 进度流供客户端解析）
│   ├── core/
│   │   ├── model_cache.py        # 模型与词典缓存外置至 {data_dir}/models/ 及国内镜像开关
│   │   ├── probe.py              # 硬件体检、5套开箱预设推荐 (--probe) 与秒级配置自检 (--check-config)
│   │   ├── downloader.py         # B站音频抓取 (yt-dlp + Cookie支持) / 本地音频导入
│   │   ├── lyrics_fetcher.py     # 多源歌词瀑布流检索（手动/网易云/LRCLIB/UtaTen/Uta-Net/B站自带信息）与振假名提示提取
│   │   ├── audio_utils.py        # FFmpeg 编解码与双轨同增益/单轨响度归一化
│   │   ├── bs_roformer.py        # BS-RoFormer 歌姬/二次元人声增强纯 PyTorch 推理实现
│   │   ├── separator.py          # 可插拔人声分离后端（CUDA / DirectML ONNX / CPU / BS-RoFormer / Cloud / Skip）
│   │   ├── aligner.py            # 可插拔对齐后端（LocalWhisper / CloudWhisper / SyncedOrEstimate）
│   │   ├── llm_analyzer.py       # 多厂商 OpenAI 兼容云端 LLM 解析（DeepSeek/GLM/Qwen/Kimi 等）
│   │   ├── local_llm_analyzer.py # 本地大模型解析（Ollama/llama.cpp 服务或本地 GGUF 串行加载）
│   │   ├── local_nlp_analyzer.py # 纯本地零 API 传统日语分词 + pykakasi + 离线词典解析
│   │   ├── tts_generator.py      # 可插拔发音后端（edge-tts / sherpa-onnx 本地离线 / auto 自动降级）
│   │   ├── upgrader.py           # 单轨升双轨 (--upgrade-audio)、NLP 升 AI (--upgrade-analysis) 与无损重对轴 (--realign)
│   │   ├── packager.py           # 组装歌曲目录（兼容双轨/单轨）、更新索引、导出/解包 .utae (ZIP)
│   │   └── data/jmdict_mini.json # 内置轻量离线日语核心词典
│   └── tests/
├── app/                          # Flutter 双端客户端 (Windows + Android)
│   ├── lib/
│   │   ├── models/               # song_data / user_notes / library_index / vocab_book 数据模型
│   │   │   └── vocab_book.dart   # 跨歌曲生词本与难句收藏数据模型
│   │   ├── services/
│   │   │   ├── audio_engine.dart # 双轨混音、原调播放与 0.5x~1.5x 保调变速、A-B循环、点词发音
│   │   │   ├── progressive_speed.dart # 渐进加速训练器状态机（起始/目标速度、步长与循环计数）
│   │   │   ├── engine_runner.dart# Windows 专属：按需拉起 Python 子进程与解析进度
│   │   │   ├── sync_server.dart  # Windows 专属：按需启停局域网 HTTP 同步服务与二维码
│   │   │   ├── sync_client.dart  # Android 扫码拉取新歌与双向合并学习笔记
│   │   │   └── storage.dart      # 曲库读写与 .utae 单文件导入导出
│   │   └── ui/                   # 曲库页、练唱页、导入队列页、设置页
│   │       ├── theme/
│   │       │   └── utae_theme.dart # SingRen 日系浅青 / 深夜双主题色板与组件样式
│   │       ├── study_book_page.dart # 跨歌曲生词本与标星难句本页面
│   │       └── sync_dialog.dart  # 双端局域网双向同步（含桌面防火墙一键放行）与离线备份弹窗
│   └── ...
├── installer/                    # Windows 安装器与防火墙放行脚本
│   ├── utae_setup.iss            # Inno Setup 6 安装器脚本（输出 Utae-Windows-Setup.exe）
│   └── allow_firewall.bat        # Windows 防火墙一键 UAC 提权放行脚本（支持 /quiet）
└── .github/workflows/
    └── build.yml                 # 自动测试、构建 Windows (Setup/Portable) 与 Android (.apk) 及 Release 发版
```

---

## 3. 数据目录与核心 JSON 协议

### 3.1 外部用户数据目录 (`Utae_Data/`)
```text
Utae_Data/
├── config.json                   # 多后端档位、多厂商 LLM、国内镜像、B站 Cookie、TTS 等配置
├── library_index.json            # 曲库总索引
├── models/                       # 【外置模型与词典缓存】torch/ huggingface/ roformer/ onnx/ gguf/ tts/ dict/
├── songs/                        # 【只读媒体包】单向同步：Win -> Android
│   └── {song_id}/
│       ├── vocals.opus           # 双轨模式：纯人声 (~128kbps，与伴奏同增益归一化)
│       ├── instrumental.opus     # 双轨模式：纯伴奏 (~128kbps，与人声严格同长同相位)
│       ├── original.opus         # 仅单轨体验模式 (audio_mode="single") 存在，严禁与双轨并存
│       ├── cover.jpg             # 封面图
│       ├── song_data.json        # 歌曲完整结构化解析数据
│       └── tts/                  # 预渲染单词与单句发音 (v_001.opus, l_001.opus...)
└── user_data/                    # 【动态学习记录】双端按时间戳双向合并
    ├── notes/
    │   └── {song_id}.json        # 单曲个人笔记、调性偏好与三层手动对齐覆写
    └── vocab_book.json           # 跨歌曲生词本与难句错题本
```

### 3.2 `song_data.json` Schema
```json
{
  "schema_version": 1,
  "song_id": "song_20261202_001",
  "meta": {
    "title": "夜に駆ける",
    "artist": "YOASOBI",
    "duration_ms": 261000,
    "source_url": "[https://www.bilibili.com/video/BV](https://www.bilibili.com/video/BV)...",
    "lyrics_source": "netease",
    "audio_mode": "dual",
    "audio_profile": "local_cuda",
    "analysis_profile": "cloud_llm",
    "alignment_quality": "aligned",
    "lyrics_duration_mismatch": false,
    "lyrics_span_ms": 252000,
    "created_at": "2026-12-02T22:00:00Z"
  },
  "lines": [
    {
      "id": "l_001",
      "start_ms": 12400,
      "end_ms": 16800,
      "original": "沈むように溶けてゆくように",
      "translation_natural": "如同沉沦一般 如同融化一般",
      "translation_literal": "像沉下去一样 像逐渐融化一样",
      "grammar_notes": [
        "〜ように：表示比喻，意为“如同……一般”",
        "溶けてゆく：溶けていく的文学/歌词常见写法，表示逐渐融化"
      ],
      "tts_file": "tts/l_001.opus",
      "tokens": [
        {
          "surface": "沈む",
          "reading": "しずむ",
          "romaji": "shizumu",
          "start_ms": 12400,
          "end_ms": 13200,
          "vocab_id": "v_001",
          "tts_file": "tts/t_001.opus",
          "is_ateji": false,
          "rhythm_tags": []
        }
      ]
    }
  ],
  "vocab": {
    "v_001": {
      "lemma": "沈む",
      "reading": "しずむ",
      "pos": "动词（五段）",
      "meaning_in_context": "沉没、沉沦（此处形容情绪或夕阳下沉）",
      "tts_file": "tts/v_001.opus"
    }
  }
}
```
> 说明：
> - `meta.lyrics_source` 合法枚举值：`manual` | `netease` | `lrclib` | `utaten` | `utanet` | `bilibili_meta` | `whisper_fallback`。
> - `meta.audio_mode` 合法枚举值：`dual`（双轨 `vocals.opus` + `instrumental.opus`）| `single`（单轨 `original.opus`）。
> - `meta.audio_profile` 合法枚举值：`local_cuda` | `local_directml` | `local_cpu` | `cloud_full` | `lite_single`。
> - `meta.analysis_profile` 合法枚举值：`cloud_llm` | `local_llm` | `local_nlp`。
> - `meta.alignment_quality` 合法枚举值：`aligned`（Whisper 强制对齐）| `synced_lyrics`（原生 LRC/YRC 时间轴）| `unaligned_estimate`（无轴按拍数估算占位时间轴）。
> - `meta.lyrics_duration_mismatch` / `meta.lyrics_span_ms`：当歌词总跨度（尾句结束时间）显著短于音频总时长（同时满足差值 > 30 秒且跨度 < 音频总时长 × 0.72，疑似 Game size 片段歌词配全曲完整音频）时，标记 `lyrics_duration_mismatch = true` 并记录 `lyrics_span_ms`，供客户端展示轻量提示且避免超出歌词尾句后错误高亮。
> - `tts_file`（`lines[].tts_file`、`lines[].tokens[].tts_file` 与 `vocab.*.tts_file`）**空串语义**：引擎渲染结束后严格按磁盘上实际存在且非空的 `tts/*.opus` 回写（其中分词按全曲 `(surface, reading)` 去重生成 `tts/t_xxx.opus`，用于点词原词跟读）；文件缺失（TTS 被关闭、离线模型缺失、渲染失败）时为 `""`，客户端见到空串必须隐藏/禁用发音按钮，**不得**拼接路径请求。
> - `tokens[].vocab_id` 无词条时序列化为 `null`。
> - `rhythm_tags` 可标注 `sokuon`(促音っ)、`chouon`(长音ー)、`hatsuon`(拨音ん)，供前端视觉高亮。`is_ateji` 标记通过“人声听写 / 官方振假名 vs 官方汉字”交叉比对识别出的特殊唱音。

### 3.3 `user_data/notes/{song_id}.json` Schema（含三层手动对齐协议）
```json
{
  "song_id": "song_20261202_001",
  "updated_at": "2026-12-02T23:10:00Z",
  "preferred_pitch_semitones": 0,
  "preferred_speed": 1.0,
  "lyrics_offset_ms": 0,
  "line_time_overrides": [
    {
      "line_id": "l_005",
      "start_ms": 28400,
      "end_ms": 32100,
      "cascade_delta_ms": 0,
      "source": "tap_sync"
    }
  ],
  "starred_lines": ["l_005", "l_012"],
  "breath_marks": [
    { "line_id": "l_001", "after_token_index": 2 }
  ],
  "reading_overrides": [
    { "line_id": "l_003", "token_index": 1, "custom_reading": "ほし", "custom_romaji": "hoshi" }
  ],
  "line_memos": {
    "l_012": "这里换气后切假声"
  }
}
```
> 三层手动对齐协议优先级：客户端渲染时间轴时，① 先对全曲叠加全局 `lyrics_offset_ms`；② 再按句序累积生效 `line_time_overrides[].cascade_delta_ms`（从该 `line_id` 起后续所有句子顺延 Δt）；③ 最后对指定 `line_id` 应用显式 `start_ms` / `end_ms` 覆写（支持单句微调或客户端拍空格打轴 `source="tap_sync"` 落盘）。所有修改均只写入 `user_data/notes/`，绝不回写只读 `songs/`。

---

## 4. `engine/` 电脑端制歌流水线规格

### 4.1 调用与退出机制
- Flutter 通过命令行**直接调用 venv 解释器**（推荐，零同步开销、不会改动已装环境）：`engine\.venv\Scripts\python.exe engine\main.py --jobs jobs.json --data-dir "D:\Utae_Data"`；若必须经 uv，则使用 `uv run --no-sync --frozen --project engine python engine/main.py ...`。**严禁**不带 `--no-sync` 的 `uv run` / 任何 `uv sync`（会重新解析锁文件、可能增删已装的 cuda / local-nlp / local-llm 等扩展组）。`setup_env.bat` 重跑时采用精确同步，只保留本次命令行指定的扩展组（脚本会明确提示）。
- **stdout / stderr 约定**：进程启动即把真实 stdout（含 OS 级 fd 1）专供 JSON 输出，默认 `sys.stdout` 与 fd 1 全局改道到 stderr，因此第三方库（static-ffmpeg / yt-dlp / onnxruntime / llama.cpp / torch 等）的任何杂讯只会出现在 stderr，绝不污染 stdout。
- **两种 stdout 输出形态（客户端必须区分）**：
  - **单行 JSONL 进度流**：制歌 / 升级 / 导出 / 导入的进度与失败事件，每行一个紧凑 JSON 对象，逐行解析。
  - **多行缩进 JSON（整段 stdout 即一个 JSON 文档）**：`--probe`、`--check-config`、`--clean-models`，需等进程结束后整体 `json.loads`。
- **统一失败事件**：`--upgrade-*`、`--realign`、`--export`、`--import-utae`、`--clean-models` 及批量制歌的未捕获异常，统一输出 `{"job_id": "...", "stage": "failed", "progress": 1.0, "message": "...", "error": "..."}` 并以退出码 `1` 结束。
- **升级完成事件**附带 `"notes_may_be_stale": true`：升级会重做时间轴 / 分词，`user_data/notes/` 中的绝对 `start_ms/end_ms` 覆写与 `token_index` 类覆写可能失效（引擎绝不改写 notes，由客户端提示用户复核）。
- **开箱辅助与升级命令**：
  - `--probe`：硬件体检（NVIDIA GPU / DirectML / CPU / 内存 / 磁盘 / 本机 Ollama / 已装依赖组）并输出 5 套开箱预设推荐 JSON（返回字段见下方「`--probe` 返回字段表」）。
  - `--check-config`：数秒内校验当前所选档位对应的依赖、磁盘空间、ffmpeg（含 `libopus` 编码器）及所需 API Key（纯本地免 API 模式跳过云端 Key 校验）。`local_cuda` 必须 `torch.cuda.is_available()` 为真；`local_directml` 缺 `DmlExecutionProvider` 为 error；`cloud_full` 会联网校验 Replicate `/v1/account`；云端 LLM 默认请求 `/models`，若厂商返回 404，追加 `--deep` 可用 `max_tokens=1` 的 chat 探针真实校验密钥；输出中文诊断 JSON（`ok`=false 时退出码 1）。
  - `--clean-models`：清理 `{data_dir}/models/` 外置模型缓存并输出释放空间统计。
  - `--upgrade-audio <song_id>`：将单轨歌曲无损升级为双轨精准对齐（移除 `original.opus`，绝不触碰 `user_data/notes/`）。
  - `--upgrade-analysis <song_id>`：将轻量 NLP 歌曲无损升级为 AI 深度翻译/词典（复用音轨与时间轴，绝不触碰 `user_data/notes/`）。
  - `--realign <song_id>`：无损极速重新对轴。复用已有 `songs/{song_id}/` 中的音轨（双轨优先 `vocals.opus`，单轨使用 `original.opus`）、封面、歌词分词、翻译词典与 TTS 资产，跳过下载/人声分离/LLM/TTS，仅重新执行 Whisper 语音对齐并原位原子更新 `song_data.json` 与 `library_index.json`（绝不触碰 `user_data/notes/`，完成事件附带 `"notes_may_be_stale": true`）；`lite_single` 档位或 Whisper 无识别词时报错中断，不覆盖旧轴。
- **三维度正交后端与显存串行调度**：
  - 音频后端 `audio_profile`：`local_cuda` | `local_directml` | `local_cpu` | `cloud_full` | `lite_single`。其中 `local_cpu` 是 100% 稳定兜底；`local_cuda` / `local_cpu` 支持通过 `config.json` 的 `demucs.model_name` 或 CLI `--demucs-model` 在 `htdemucs`（默认，标准人声/流行推荐）、`htdemucs_ft`（精细四轨）与 `bs_roformer`（歌姬/二次元人声增强，权重缓存至 `{data_dir}/models/roformer/`，按 `original - vocals` 严格相位对齐）间切换；`local_directml` 不会静默回退 CPU，且需用户自备「单波形输入 `[1, 2, samples]` → 波形输出」的 Demucs ONNX 模型（放入 `{data_dir}/models/onnx/`，含频谱双输入或需 STFT 预处理的模型不被支持，加载时会校验输入契约并给出明确报错）。`cloud_full` 的 Replicate 分离通过 Files API 上传音频（不再内联 base64）。
  - 文本解析后端 `analysis_profile`：`cloud_llm`（多厂商 OpenAI 兼容预设；`DEEPSEEK_*` 环境变量仅当最终 provider 为 `deepseek` 时生效，各厂商默认 `max_tokens` 见预设，可用 `deepseek.max_tokens` / `UTAE_LLM_MAX_TOKENS` 覆盖；未知 `UTAE_LLM_PROVIDER` 直接报错）| `local_llm`（**首选零编译方案：本机 Ollama**，`mode="openai_server"`；进阶：内置 GGUF 需 `--with-llm` 从 abetlen 预编译 CUDA 轮子源安装 llama-cpp-python，`--check-config` 会检查其 GPU offload 支持）| `local_nlp`（纯本地零 API 日语分词 + 离线词典）
  - 发音后端 `tts.provider`：`edge_tts` | `local_onnx`（`sherpa-onnx` 纯离线）| `auto`（优先 `edge_tts`，断网或离线模式自动切 `local_onnx`）
  - 当涉及多个本地显存模型（如 `local_cuda` + `local_llm(gguf)`）时，严格执行「分离 → 卸载释放显存 → 对齐 → 卸载释放显存 → 本地大模型 → 卸载释放显存」串行调度，确保 8GB 显存不 OOM。
- **批量队列**：单次运行可处理多首歌曲，全部完成后进程退出并释放所有显存。
- **进度协议**：通过 `stdout` 逐行输出 JSONL，例如：
  `{"job_id": "1", "stage": "separating", "progress": 0.45, "message": "正在使用 GPU 分离人声与伴奏..."}`
  - **缺词拦截事件**：默认禁止静默降级至纯 Whisper 听写（仅在显式开启 `--allow-whisper-fallback` 或 `config.json` 中 `lyrics.allow_whisper_fallback=true` 时允许）。当全部词源均未命中有效日语歌词时，在 GPU 分离前直接输出 `{"job_id": "1", "stage": "lyrics_missing", "progress": 1.0, "message": "..."}` 并清理该任务临时文件；单曲模式或整批均缺词时以退出码 `2` 优雅退出（`0` 成功、`1` 异常错误、`2` 缺词拦截），批量队列中有其他任务时不中断整批处理。

### 4.1.1 `--probe` 返回字段表（多行缩进 JSON）
| 路径 | 类型 | 说明 |
|---|---|---|
| `hardware.platform` / `python_version` / `cpu_cores` | string / string / int | 系统平台、Python 版本、CPU 核数 |
| `hardware.ram_total_mb` / `ram_available_mb` | int | 物理内存（MB） |
| `hardware.data_dir` / `models_dir` | string | 数据目录与外置模型目录 |
| `hardware.disk_free_mb` / `disk_free_gb` | int / float | 数据盘剩余空间 |
| `hardware.nvidia_gpu` | object | `detected` / `name` / `vram_mb` / `cuda_available` |
| `hardware.directml` | object | `supported_os` / `ort_directml_installed`（是否有 `DmlExecutionProvider`）/ `onnx_providers` / `separator_model_present`（是否已放入 ONNX 分离模型）/ `model_contract`（DirectML 模型契约说明，非 N 卡用户必读） |
| `hardware.local_llm_service` | object | 本机 Ollama / OpenAI 兼容服务探测：`running` / `service_type` / `base_url` / `models` |
| `hardware.installed_extras` | object<bool> | `cuda` / `directml` / `cpu` / `local-nlp` / `local-llm` / `local-tts` 是否已装 |
| `hardware.ffmpeg` | object | `available` / `path` |
| `recommended_preset_id` | string | 自动推荐预设 id（DirectML 仅当运行时与模型均就绪才会被推荐，否则回落到 `local_cpu` 路径） |
| `presets[]` | array | 5 套预设：`id` / `name` / `audio_profile` / `analysis_profile` / `tts_provider` / `available` / `unavailable_reason` / `estimated_download_mb` / `estimated_time_desc` / `capabilities[]` / `limitations[]` / `required_api_keys[]` / `recommended`；`pure_local` 另含 `tiers[]`（`light_nlp` 与 `local_llm`，后者首选 Ollama 零编译方案） |

### 4.2 单曲处理 6 步流程
1. **音源获取**：支持 B 站 URL（`yt-dlp` 自动选最高音质音轨，支持传入 `cookies.txt` 或浏览器 Cookie 防 412 限流，并提取视频简介与 CC 字幕轨道元数据）及本地音频文件（MP3/FLAC/WAV/M4A）。
2. **多源歌词瀑布流检索（前置执行）**：
   - 在 GPU 推理前按优先级依次检索，命中有效日语歌词（校验假名数量与占比，防误匹配中文歌）即停止；任意单源超时、403/404 或解析失败均记录日志并无缝降级到下一源：
     - **优先级 0 (`manual`)**：用户手动传入的歌词文本或本地 `.lrc`/`.txt` 文件。
     - **优先级 1 (`netease`)**：网易云音乐（支持 YRC 逐字轴、LRC 与参考中文译文）。
     - **优先级 2 (`lrclib`)**：LRCLIB（`https://lrclib.net/api/search`，优先 `syncedLyrics`，其次 `plainLyrics`）。
     - **优先级 3 (`utaten`)**：UtaTen（`utaten.com`，抓取官方歌词并提取 `<ruby>` 振假名提示辅助识别当て字）。
     - **优先级 4 (`utanet`)**：Uta-Net（`uta-net.com`，纯文本歌词补漏，交由 `aligner.py` 强制对轴）。
     - **优先级 5 (`bilibili_meta`)**：B 站视频自带信息兜底（优先日语/双语 CC 字幕，其次视频简介中的多行日语歌词段落，自动过滤时间戳与无关广告）。
   - 全部源均未命中时，默认触发 `lyrics_missing` 拦截；仅在显式开启 `--allow-whisper-fallback` 时标记 `whisper_fallback` 并继续。
3. **人声伴奏分离与强制对齐**：
   - 默认使用 `Demucs` (`htdemucs`, CUDA) 输出纯人声与纯伴奏；针对初音未来 / Vocaloid 等歌姬或二次元高频合成人声，可通过 `demucs.model_name="bs_roformer"` 或 `--demucs-model bs_roformer` 切换为 `BS-RoFormer`（伴奏按 `original - vocals` 严格相位相减）。统一用 `ffmpeg` 转码为严格同采样率同长度的 `vocals.opus` 与 `instrumental.opus`。
   - 使用 `faster-whisper` (CUDA) 在纯人声轨上获取实际唱词听写与词级时间轴，自动消除 B 站 MV 片头偏移并完成逐句/逐词对齐。
4. **DeepSeek 深度解析**：
   - 将“官方歌词 + Whisper 实际唱音听写 + 官方振假名提示（如有）+ 参考译文（如有）”发送给 DeepSeek API。
   - 要求返回严格 JSON：分词、振假名、罗马音、特殊唱音（当て字）标注、意译、直译、语法注释、以及全曲去重后的**语境专属词典**（`vocab`）。
5. **预渲染真人发音**：调用 `edge-tts`（默认 `ja-JP-NanamiNeural` 或 `ja-JP-KeitaNeural`）并发生成 `vocab` 中所有词汇和各单句（0.85x 清晰朗读）的 `.opus` 语音文件。
6. **打包与索引更新**：写入 `songs/{song_id}/`，更新 `library_index.json`，清理临时缓存文件。

---

## 5. `app/` 双端客户端核心功能规格

### 5.1 练唱播放器（Windows + Android 一致）
- **双轨混音**：人声滑块 (0%~100%) + 伴奏滑块 (0%~100%)，一键切换预设（原唱 / 导唱30% / 纯享KTV / 纯清唱）。
- **原调播放与保调变速**：原调播放 + `0.5x ~ 1.5x` 保调变速（`scaletempo2`），自动记忆到 `user_notes`。
- **循环训练**：
  - 单句点击循环，默认附带 `400ms` 前置吸气缓冲（Pre-roll，可调）。
  - 区间 A-B 循环（选中连续多句副歌）。
  - **渐进加速训练器**：设定起始速度、目标速度与步长（如 0.7x 起，每 2 遍 +0.05x 至 1.0x）。
- **四层歌词与交互**：
  - 独立开关：原文 / 振假名 / 罗马音 / 中文翻译，提供一键模式预设（入门 / 进阶 / 盲唱）。
  - 促音、长音、拨音视觉高亮标记。
  - 点击单词弹出语境释义卡片 + 零延迟播放 `tts/v_xxx.opus` + 一键加入生词本。
  - 点击单句展开直译、语法解析与慢速朗读 `tts/l_xxx.opus`。
  - 双击单词手动修正唱音读音；支持在词间添加换气点（`V`）及单句备注。
  - 播放页提供 `±0.1s` 歌词全局微调按钮并持久化。
- **跟唱录音对比（Shadowing，后续可选增强项预留）**：单句模式下预留“播原唱 → 自动录音 → 自动交替回放对比”扩展能力。
- **跨歌曲学习本**：汇总所有标星难句（支持连续循环刷难句）与生词本。

### 5.2 电脑端专属功能（Windows）
- **导入与制歌队列页**：输入 B 站链接或拖入本地文件，内置网易云歌词搜索匹配（或手贴歌词），支持多首排队并实时显示 6 步进度条。
- **环境管理与设置**：配置 DeepSeek API、B 站 Cookie、数据目录路径；首次制歌前检测并引导一键运行 `setup_env.bat` 初始化 4060 Ti 引擎。

### 5.3 内置局域网同步 + 隔离网络兜底
- **局域网扫码双向同步**：
  - Windows 点开“同步”弹窗时临时启动轻量 HTTP 服务，自动枚举本机所有局域网网卡 IP（排除虚拟代理网卡）并生成二维码；提供“一键添加 Windows 防火墙规则”按钮及代理绕过提示。
  - Android 扫码握手：单向增量下载缺失的 `songs/{song_id}/`，同时对 `user_data/` 按 `updated_at` 字段做双向最新合并。
- **单文件兜底**：支持将任意歌曲打包导出为单文件 `.utae`（ZIP），以及导出/导入 `utae_notes_backup.json`，用于光猫/二级路由隔离或无 Wi-Fi 环境。

---

## 6. 里程碑开发计划与验收标准

- **里程碑 1（M1）：制歌引擎跑通 (`engine/`) — 已完成**
  - 完成 `pyproject.toml`、`setup_env.bat` 及全部 6 步处理模块，支持三维度正交后端（CUDA / DirectML / CPU / Cloud / Lite、多厂商云端 LLM / Ollama / 本地 NLP、edge-tts / sherpa-onnx）、`--probe` / `--check-config` / `--clean-models` / `--upgrade-*` / `--realign` 无损重对轴与全局单调 Whisper 对齐。
  - **验收**：命令行输入 B 站链接或本地音频，按需完成制歌输出符合 Schema 的 `songs/{song_id}/`，跑完立即退出并释放显存。
- **里程碑 2（M2）：双端播放器 MVP + 云端出包 (`app/` + CI) — 已完成**
  - 完成 SingRen 日系浅青/深夜双主题 Flutter 曲库页、双轨四预设混音练唱页（原调播放 + `0.5x~1.5x` 保调变速、单句带缓冲循环、区间 A-B 循环、四层日语歌词逐词卡拉 OK、点词查词朗读、Noto Sans JP 字体嵌入）以及 `.github/workflows/build.yml`。
  - **验收**：GitHub Actions 通过 `flutter analyze` / `flutter test` 并成功输出 Windows 便携包与 Android `.apk`，双端均可 100% 离线练唱。
- **里程碑 3（M3）：电脑导入 UI + 内置双向同步 + 进阶练唱 — 已完成**
  - 完成 Windows 按需拉起制歌队列界面与设置页、局域网扫码双向同步（`sync_server.dart` / `sync_client.dart` / `sync_dialog.dart`）、`.utae` 单文件导入导出与 `utae_notes_backup.json` 离线备份合并、渐进加速训练器（`progressive_speed.dart`）、拍空格打轴、换气点批注、手动改读音、单句标星/备注与跨歌曲学习本（`study_book_page.dart`）。
  - **说明**：跟唱录音对比（Shadowing）作为后续可选增强项预留，不阻塞 M4 正式发版。
  - **验收**：电脑一键制歌，手机同局域网扫码增量同步，两端笔记与难句收藏按时间戳双向合并无冲突。
- **里程碑 4（M4）：成品打磨、安装器封装与自动发版 (`installer/` + Release CI) — 已完成**
  - 完成 `installer/allow_firewall.bat`（支持 UAC 自动提权与 `/quiet` 静默参数）、桌面同步弹窗「一键放行防火墙」与「复制放行命令」入口、Inno Setup 6 安装器脚本 `installer/utae_setup.iss`、GitHub Actions 推送 `v*` 标签自动构建并发布三件套（`Utae-Windows-Setup.exe`、`Utae-Windows-Portable.zip`、`Utae-Android.apk`）及 `SPEC.md` / `README.md` 终版对齐。