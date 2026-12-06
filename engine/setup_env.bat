@echo off
chcp 65001 >nul
setlocal enabledelayedexpansion

echo ============================================================
echo   Utae 电脑端制歌引擎环境初始化 (多后端按需安装)
echo ============================================================

set "ENGINE_DIR=%~dp0"
if "%ENGINE_DIR:~-1%"=="\" set "ENGINE_DIR=%ENGINE_DIR:~0,-1%"

REM 强制 copy 模式，防止 Windows 上目录联接/Junction 触发 uv trampoline os error 2
set "UV_LINK_MODE=copy"

REM 将 uv 常见安装路径临时追加到当前会话 PATH（避免刚装完未重启终端找不到）
set "PATH=%USERPROFILE%\.local\bin;%USERPROFILE%\.cargo\bin;%PATH%"

REM 解析命令行参数
set "AUDIO_EXTRA=cuda"
set "EXPLICIT_AUDIO=0"
set "WITH_NLP=1"
set "WITH_LLM=0"
set "WITH_TTS=0"
set "CN_MIRROR=0"
set "NO_PAUSE=0"

for %%A in (%*) do (
    if /I "%%~A"=="cuda" (
        set "AUDIO_EXTRA=cuda"
        set "EXPLICIT_AUDIO=1"
    )
    if /I "%%~A"=="--cuda" (
        set "AUDIO_EXTRA=cuda"
        set "EXPLICIT_AUDIO=1"
    )
    if /I "%%~A"=="directml" (
        set "AUDIO_EXTRA=directml"
        set "EXPLICIT_AUDIO=1"
    )
    if /I "%%~A"=="--directml" (
        set "AUDIO_EXTRA=directml"
        set "EXPLICIT_AUDIO=1"
    )
    if /I "%%~A"=="cpu" (
        set "AUDIO_EXTRA=cpu"
        set "EXPLICIT_AUDIO=1"
    )
    if /I "%%~A"=="--cpu" (
        set "AUDIO_EXTRA=cpu"
        set "EXPLICIT_AUDIO=1"
    )
    if /I "%%~A"=="lite" (
        set "AUDIO_EXTRA="
        set "WITH_NLP=1"
        set "EXPLICIT_AUDIO=1"
    )
    if /I "%%~A"=="--lite" (
        set "AUDIO_EXTRA="
        set "WITH_NLP=1"
        set "EXPLICIT_AUDIO=1"
    )
    if /I "%%~A"=="--with-nlp" set "WITH_NLP=1"
    if /I "%%~A"=="--no-nlp" set "WITH_NLP=0"
    if /I "%%~A"=="--with-llm" set "WITH_LLM=1"
    if /I "%%~A"=="--with-tts" set "WITH_TTS=1"
    if /I "%%~A"=="--cn-mirror" set "CN_MIRROR=1"
    if /I "%%~A"=="--no-pause" set "NO_PAUSE=1"
)

REM 自动查找或一键安装 uv
where uv >nul 2>&1
if errorlevel 1 (
    echo [提示] 未检测到 uv，正在自动下载安装独立包管理器 uv（随后将自动拉取独立 Python 3.11，不污染系统 Python）...
    powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://astral.sh/uv/install.ps1 | iex"
    set "PATH=%USERPROFILE%\.local\bin;%USERPROFILE%\.cargo\bin;%PATH%"
    where uv >nul 2>&1
    if errorlevel 1 (
        echo.
        echo [错误] 自动安装 uv 失败，可能由于网络受限或当前处于离线环境。
        echo        离线/手动安装指引：
        echo        1. 请在联网设备访问 https://docs.astral.sh/uv/getting-started/installation/ 或 GitHub Releases 下载 uv.exe；
        echo        2. 将 uv.exe 放入 %USERPROFILE%\.local\bin\ 目录，或加入系统 PATH；
        echo        3. 重新运行本脚本（国内网络建议追加 --cn-mirror 参数）。
        set "EXIT_CODE=1"
        goto :finish
    )
)

REM 未显式指定音频档位时，自动探测是否存在 NVIDIA GPU
if "%EXPLICIT_AUDIO%"=="0" (
    nvidia-smi >nul 2>&1
    if errorlevel 1 (
        set "AUDIO_EXTRA=cpu"
        echo [硬件] 未检测到 NVIDIA GPU，已自动切换为 CPU 通用档（如需 CUDA 请手动传入 --cuda）
    ) else (
        set "AUDIO_EXTRA=cuda"
        echo [硬件] 检测到 NVIDIA GPU，已自动选择 CUDA 加速档
    )
)

set "UV_EXTRAS="
if not "%AUDIO_EXTRA%"=="" set "UV_EXTRAS=!UV_EXTRAS! --extra %AUDIO_EXTRA%"
if "%WITH_NLP%"=="1" set "UV_EXTRAS=!UV_EXTRAS! --extra local-nlp"
if "%WITH_LLM%"=="1" set "UV_EXTRAS=!UV_EXTRAS! --extra local-llm"
if "%WITH_TTS%"=="1" set "UV_EXTRAS=!UV_EXTRAS! --extra local-tts"

set "UV_INDEX_ARGS="
if "%CN_MIRROR%"=="1" (
    echo [镜像] 已启用国内 PyPI 与 HuggingFace 镜像加速（兼容系统代理）
    set "UV_INDEX_ARGS=--default-index https://pypi.tuna.tsinghua.edu.cn/simple"
    if "%HF_ENDPOINT%"=="" set "HF_ENDPOINT=https://hf-mirror.com"
)

echo.
echo [重要] 重跑行为提示：本脚本使用 `uv sync`（精确同步）。
echo        重新运行时，只会保留本次命令行所选的扩展组；上次安装但本次未指定的可选组
echo        （例如 --with-llm / --with-tts / 其他音频档位）会被自动卸载。
echo        如需保留，请在每次运行时重复指定相同参数，例如：setup_env.bat cuda --with-llm --with-tts
echo [重要] 程序运行（Flutter 客户端 / 命令行）请直接使用 engine\.venv\Scripts\python.exe engine\main.py，
echo        或 `uv run --no-sync --frozen`，切勿使用不带 --no-sync 的 `uv run`/`uv sync` 以免改动已装环境。
echo.

echo [1/3] 检测到 uv 版本：
uv --version

echo [2/3] 正在使用 uv 初始化 Python 3.11 隔离环境 (扩展组:%UV_EXTRAS%)...
uv sync --project "%ENGINE_DIR%" %UV_INDEX_ARGS% %UV_EXTRAS%
if errorlevel 1 (
    echo [错误] uv sync 失败，请检查网络连接、系统代理或尝试追加 --cn-mirror 参数。
    set "EXIT_CODE=1"
    goto :finish
)

echo [3/3] 正在自检已安装环境...
if /I "%AUDIO_EXTRA%"=="cuda" (
    uv run --no-sync --project "%ENGINE_DIR%" python -c "import torch; ok = torch.cuda.is_available(); print('PyTorch:', torch.__version__, '| CUDA可用:', ok, '| GPU:', torch.cuda.get_device_name(0) if ok else 'N/A')"
) else (
    uv run --no-sync --project "%ENGINE_DIR%" python -c "import sys, scipy, numpy; print('Python:', sys.version.split()[0], '| 基础音频依赖就绪')"
)
if errorlevel 1 (
    echo [警告] 环境自检出现异常，请运行 main.py --probe 或 --check-config 查看详细诊断。
    set "EXIT_CODE=1"
    goto :finish
)

if /I "%AUDIO_EXTRA%"=="directml" (
    echo [DirectML] 正在检查 onnxruntime 是否提供 DmlExecutionProvider...
    uv run --no-sync --project "%ENGINE_DIR%" python -c "import sys, onnxruntime as ort; p = ort.get_available_providers(); print('onnxruntime', ort.__version__, p); sys.exit(0 if 'DmlExecutionProvider' in p else 3)"
    if errorlevel 1 (
        echo [错误] 未检测到 DmlExecutionProvider。可能是 CPU 版 onnxruntime 覆盖了 onnxruntime-directml。
        echo        请执行：uv pip uninstall --python "%ENGINE_DIR%\.venv\Scripts\python.exe" onnxruntime
        echo        然后：  uv pip install --python "%ENGINE_DIR%\.venv\Scripts\python.exe" --reinstall onnxruntime-directml
        echo        或改用 local_cpu 档位（setup_env.bat cpu，100%% 稳定兜底）。
        set "EXIT_CODE=1"
        goto :finish
    )
    echo [DirectML] 提示：local_directml 需自备「单波形输入 [1,2,samples] -^> 波形输出」的 Demucs ONNX 模型，
    echo            放入 {data_dir}\models\onnx\ ；不满足时请使用 local_cpu。
)

if "%WITH_LLM%"=="1" (
    echo [local-llm] 正在检查 llama-cpp-python GPU offload 支持...
    uv run --no-sync --project "%ENGINE_DIR%" python -c "import llama_cpp; print('llama-cpp-python', llama_cpp.__version__, '| GPU offload:', llama_cpp.llama_supports_gpu_offload())"
    echo [local-llm] 提示：零编译首选方案是 Ollama，设置 local_llm.mode=openai_server 即可，无需本扩展组。
)

echo.
echo [完成] Utae 制歌引擎隔离环境已就绪！
set "EXIT_CODE=0"

:finish
if "%NO_PAUSE%"=="0" (
    echo.
    pause
)
exit /b %EXIT_CODE%
