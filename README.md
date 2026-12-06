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
   - **彻底卸载与可选数据清理**：卸载程序会自动清理安装目录、快捷方式、Python 缓存/虚拟环境、Windows 防火墙规则及 `%APPDATA%\com.utae` 应用偏好缓存；卸载完成后会弹出确认框，由用户自主选择**是否一并清理外置 `Utae_Data` 曲库、外置模型与个人学习笔记**（默认保留，并具备防误删桌面/系统目录/代码仓库保护）。
2. **便携绿色版**：`Utae-Windows-Portable.zip`
   - 解压到非 C 盘目录后直接双击 `utae.exe` 运行；如需局域网同步，可双击同级目录的 `allow_firewall.bat` 或在同步弹窗内点击「一键放行防火墙」。

#### 初始化 Python 制歌引擎（仅电脑端制歌需要）

首次制歌前，进入程序目录下的 `engine/` 文件夹运行 `setup_env.bat`，按自身硬件与需求选择安装扩展组（由 `uv` 隔离管理，不污染系统 Python）：

```bat
cd engine
setup_env.bat --cuda
```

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
