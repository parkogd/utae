# Utae（歌え）— 跨平台离线日语练唱软件

**Utae** 是一款面向日语歌学唱场景的跨平台软件（Windows 桌面端 `.exe` + Android 移动端 `.apk`）：在电脑端按需完成联网制歌与人声分离后，双端即可 **100% 离线** 进行双轨混音练唱、四层日语歌词卡拉 OK、点词查释义朗读、难句与生词复习。

---

## 核心架构红线

- **零常驻、按需启停**：Windows 客户端日常练唱不启动任何 Python 后台进程，显存占用为 `0`；仅在制歌/升级/重对轴时按需拉起 `engine/` 子进程，完成后立即退出释放显存。
- **手机端零 AI 模型**：Android 端为纯离线轻量播放器，不内置任何语音识别、人声分离、大模型或本地 TTS 推理框架，词句朗读全部播放电脑端预渲染的 `.opus` 音频；且严禁暴露桌面路径、引擎或防火墙入口。
- **两轨无冗余存储**：双轨模式（`audio_mode="dual"`）仅保存相位对齐的 `vocals.opus` 与 `instrumental.opus`；极简单轨模式（`audio_mode="single"`）仅保存 `original.opus`，均无冗余原曲副本。
- **动静数据彻底分离**：只读歌曲媒体包（`songs/`）与个人学习记录（`user_data/`）严格分离，换气点、唱音修正、标星、备注与手动对轴覆写绝不回写只读歌曲包。
- **数据目录与模型外置**：支持自定义外部数据根目录（如 `E:\Utae_Data`），全部 AI 模型与词典缓存统一外置至 `{data_dir}/models/`，不污染 C 盘与安装目录。
- **同步按需开端口**：局域网双向同步由 Flutter 内置轻量 HTTP 服务实现，仅在打开「同步与备份」弹窗时临时监听端口，关闭弹窗即刻停服释放。

---

## 核心功能一览

- **SingRen 日系双主题**：支持日系浅青（Light）与深夜（Dark）双主题无缝切换，内置 Noto Sans JP 字体清晰呈现假名与汉字。
- **四层日语歌词逐词卡拉 OK**：原文 / 振假名 / 罗马音 / 中文翻译独立开关与一键预设（入门 / 进阶 / 盲唱），高亮促音、长音、拨音与特殊唱音（当て字），支持点击单词弹语境释义与零延迟原词朗读、点击单句展开直译与语法注释。
- **全局单调 Whisper 对齐与无损重对轴**：纯人声轨强制对齐消除片头偏移，支持 `--realign <song_id>` 无损极速重对轴（复用已有音轨、词典与 TTS，不触碰个人笔记）。
- **双轨四预设混音与原调保调变速**：支持人声 / 伴奏独立滑块与一键预设（原唱 / 导唱 / 纯伴奏 KTV / 纯清唱），提供原调播放 + `0.5x ~ 1.5x` 保调变速（`scaletempo2`）。
- **三层手动对轴与拍空格打轴**：支持全曲偏移微调、句级顺延偏移与拍空格打轴（`tap_sync`），全部记录在 `user_data/notes/`。
- **精细化练唱批注与渐进加速**：支持词间换气标记（`V`）、自定义唱音读音覆写、单句标星与备注、单句前置缓冲循环、区间 A-B 循环与**渐进加速训练器**（自定义起始/目标速度、步长与每档循环次数）。
- **跨歌曲学习本**：集中管理全曲库标星难句（支持一键跳转练唱）与生词本。
- **局域网扫码双向同步与离线备份**：电脑端展示二维码与 6 位一次性配对码（内置 Windows 一键放行防火墙与命令复制），手机端增量拉取新歌并按 `updated_at` 智能双向合并笔记；无 Wi-Fi 时支持 `.utae` 单文件导入导出与 `utae_notes_backup.json` 离线备份合并。

---

## 安装与使用指南

### Windows 桌面端

从 GitHub Releases 下载以下任一包体：

1. **安装版（推荐）**：`Utae-Windows-Setup.exe`
   - 支持免管理员安装到自定义目录，自动创建桌面/开始菜单快捷方式与「放行局域网防火墙」入口。
   - **干净卸载与分项可选清理面板**：卸载时会弹出原生分项勾选面板（支持全选 / 取消全选 / 全部保留，并具备符号链接、系统/桌面/文档目录与 `.git` 仓库防误删安全锁），由用户自由勾选以下独立清理项：
     - **应用偏好与临时文件**：`%APPDATA%\com.utae\utae`、`%LOCALAPPDATA%\com.utae\utae`（及空父目录 `com.utae`）与 `%TEMP%\utae_*`（交互卸载默认勾选）；
     - **本地 Python 虚拟环境**：安装目录内的 `engine\.venv`（默认勾选，`static-ffmpeg` 内嵌于 `.venv` 中，随 `.venv` 一并彻底清理）；
     - **外部手动指定的 `.venv`**：若在设置页手动覆写了外部 Utae Python 环境路径，自动探测并供按需清理（默认保留）；
     - **AI 模型缓存**：外置 `{data_dir}\models`（含 Whisper / Demucs / ONNX / TTS / yt-dlp 缓存，默认保留）；
     - **曲库歌曲包与个人配置**：外置 `{data_dir}\songs`、`library_index.json` 与 `config.json`（默认保留）；
     - **个人学习笔记与生词本**：外置 `{data_dir}\user_data`（默认保留）；
     - **Windows 防火墙规则**：精准按当前安装路径删除 `Utae LAN Sync` 规则，不误伤便携版（交互卸载默认勾选）；
     - **共享 `uv` 全局下载缓存**：`%LOCALAPPDATA%\uv\cache`（与其他 `uv` 项目共享，默认保留，谨慎勾选）。
   - **静默卸载默认策略**：使用 `/SILENT` 或 `/VERYSILENT` 静默卸载时，仅安全清理程序本体与安装目录内的 `engine\.venv`，完整保留个人偏好、曲库、模型、学习笔记与防火墙规则。
   - **零系统入侵声明**：Utae **不安装也不修改任何 WSL/VSL 组件**；`static-ffmpeg` 仅内嵌于 `.venv` 中，随虚拟环境移除即零残留。
2. **便携绿色版**：`Utae-Windows-Portable.zip`
   - 解压到非 C 盘目录后直接双击 `utae.exe` 运行；如需局域网同步，可双击同级目录的 `allow_firewall.bat` 或在同步弹窗内点击「一键放行防火墙」。

#### 全新裸机电脑上手指南

- **纯离线练唱（零前置依赖）**：直接安装或解压启动 `utae.exe`，无需预装 Python、CUDA 或任何运行环境，导入已有曲库或 `.utae` 歌曲包即可立即双轨练唱。
- **电脑端一键初始化制歌引擎**：如需在全新电脑上制作新歌，只需打开软件右上角「引擎设置与体检中心」，点击 **「一键初始化制歌引擎」**（或直接运行开始菜单中的 **「初始化制歌引擎」**）。初始化脚本将全自动完成：
  1. 自动检测并按需安装独立包管理器 `uv`；
  2. 自动拉取独立 Python 3.11 隔离虚拟环境（完全不污染系统 Python）；
  3. 自动检测本机是否配备 NVIDIA 显卡：有 N 卡默认启用 `cuda` 加速档，无 N 卡自动切换为 `cpu` 通用档。
  等待终端窗口提示完成后，回到设置页点击右上角刷新按钮即可就绪。

#### 手动/进阶初始化 Python 制歌引擎（可选）

首次制歌前，进入程序目录下的 `engine/` 文件夹运行 `setup_env.bat`，按自身硬件与需求选择安装扩展组（由 `uv` 隔离管理，不污染系统 Python；档位参数兼容无横杠与 `--` 两种写法）：

```bat
cd engine
rem 按需任选其一运行（档位支持无横杠与 -- 两种写法）：
rem 1) NVIDIA GPU（默认）：
setup_env.bat --cuda
rem 2) 纯 CPU 兜底：
setup_env.bat --cpu
rem 3) AMD / Intel GPU DirectML：
setup_env.bat --directml
rem 4) 极简单轨零模型档：
setup_env.bat --lite
```

> 可追加可选参数：`--with-llm`（本地 GGUF 模型）、`--with-tts`（本地离线 TTS）、`--no-nlp`、`--cn-mirror`（国内镜像加速）。

- 启动 `utae.exe` 后，在设置页指定外部数据目录（如 `E:\Utae_Data`）、配置 LLM 服务商（默认 DeepSeek，亦支持 GLM / Qwen / Kimi / SiliconFlow / OpenAI / 自定义，或纯本地 Ollama / NLP 免 API 模式），即可在「制歌」页导入 B 站链接或本地音频排队制作歌曲包。

### Android 手机端

1. 从 GitHub Releases 下载 `Utae-Android.apk` 离线安装到 Android（arm64-v8a）设备。
2. 确保手机与电脑处于同一 Wi-Fi，在电脑端打开「同步与备份」弹窗，手机端打开「同步与备份」输入电脑地址与 6 位配对码（或粘贴完整 `utae://` 链接）即可增量拉取歌曲并双向合并笔记。
3. 在无局域网或路由器隔离环境下，可通过 `.utae` 单曲文件与 `utae_notes_backup.json` 完成离线传输与合并。

---

## 自动发版流程（GitHub Actions）

本仓库通过 [`.github/workflows/build.yml`](.github/workflows/build.yml) 自动执行静态检查、单元测试与双端构建：

- **日常提交 / PR**：推送至 `main` 分支自动运行 `flutter analyze`、`flutter test`，并产出 Windows 便携包、Windows 安装包与 Android APK 构建产物。
- **正式发版**：推送以 `v` 开头的版本标签即可自动构建并发布包含三件套的 GitHub Release：

```bash
git tag v1.0.0
git push origin v1.0.0
```

Release 自动附带三件套产物：
- `Utae-Windows-Setup.exe`（Inno Setup 6 安装器）
- `Utae-Windows-Portable.zip`（便携绿色包，含 `engine/` 与 `allow_firewall.bat`）
- `Utae-Android.apk`（Android arm64-v8a 离线安装包）

---

## 本地与离线测试

- **Python 制歌引擎单测**（在已初始化的 `engine/.venv` 中离线运行）：
  ```powershell
  engine\.venv\Scripts\python.exe -m pytest engine\tests
  ```
- **Flutter 客户端静态检查与单测**：
  由 GitHub Actions `Analyze & Unit Tests` 任务自动执行：
  ```bash
  cd app
  flutter analyze --no-fatal-infos
  flutter test
  ```

详细数据协议与架构设计请参阅 [`SPEC.md`](SPEC.md)。
