# Utae 项目开发铁律（Always-On Rules）

你正在协助开发跨平台日语离线练唱软件 **Utae**（Windows `.exe` + Android `.apk`）。以下为不可违背的架构红线与开发规范：

## 1. 架构红线（严禁违反）
- **零常驻、按需启停**：Windows 客户端平时练唱时严禁启动 Python 后台进程，显存占用必须为 0。仅在用户点击“开始制歌”时，由 Flutter 通过子进程按需拉起 `engine/` 执行队列，任务结束后必须立即终止进程释放 RTX 4060 Ti (8GB) 显存。
- **手机端零 AI 模型**：Android 端必须是纯离线轻量播放器（约 40MB），严禁在移动端集成任何语音识别、人声分离、大模型或本地 TTS 推理框架。单词和单句朗读全部播放电脑端预渲染的 `.opus` 音频。
- **两轨无冗余存储**：双轨分离模式（`audio_mode="dual"`）只保存相位对齐的 `vocals.opus` 和 `instrumental.opus`，禁止额外保存一份原曲文件；极简零模型单轨体验模式（`audio_mode="single"`）只保存一份 `original.opus`，同样禁止冗余存储。双轨播放时通过同步混音还原原唱或调节人声/伴奏比例。
- **动静数据彻底分离**：只读歌曲包（`songs/`）与个人学习记录（`user_data/`）必须分开存放，禁止将用户的换气标记、改过的假名、难句收藏、专属调性、手动对轴覆写写回只读媒体包。
- **数据目录与模型外置**：严禁将曲库或 AI 模型/词典缓存写死在 C 盘或 `.exe` 安装目录，必须支持自定义外部数据根目录（如 `D:\Utae_Data`），且所有模型缓存统一外置至 `{data_dir}/models/`。
- **同步按需开端口**：局域网同步不依赖 Python，由 Flutter 内置轻量 HTTP 服务实现；仅在打开“同步”弹窗时监听端口，关闭弹窗立刻停服。

## 2. LLM 与接口规范
- 使用标准 OpenAI 兼容接口（严禁硬编码 API Key，必须从 `config.json` 或未跟踪 `.env` 读取）。
- 支持多厂商云端 LLM 自由切换（内置 `deepseek` / `glm` / `qwen` / `kimi` / `siliconflow` / `openai` / `custom` 预设，默认指向 DeepSeek：`base_url = "https://api.deepseek.com"`，`model = "deepseek-chat"`），也支持纯本地免 API（`local_llm` / `local_nlp`）模式。
- LLM 仅在电脑端制歌阶段调用，要求输出严格 JSON，并对跨厂商 `response_format` 差异、`<think>` 思考块及解析失败做好重试与校验。

## 3. 工程与协作规范
- **工作区唯一路径红线**：当前唯一正式工作区为 `E:\utae`，所有代码读写、新增文件与终端命令必须严格在 `E:\utae` 根目录基准下执行，严禁写到外部目录或生成嵌套目录（如 `E:\utae\engine\engine`）。
- 与用户的对话、代码注释、文档及 UI 默认全部使用**简体中文**。
- 严格遵循 `SPEC.md` 中的 JSON Schema 和目录结构；如需变更字段，必须先同步更新 `SPEC.md`。
- Python 制歌引擎使用 `uv` 管理独立隔离环境，不污染宿主机系统 Python。
- 严格按 `SPEC.md` 中的里程碑（M1 → M4）顺序推进。每完成一个阶段，必须提供清晰的验证命令/操作步骤，确认通过后再进入下一阶段。