@echo off
chcp 65001 >nul
setlocal enabledelayedexpansion

echo ============================================================
echo   Utae 电脑端制歌引擎环境初始化 (多后端按需安装)
echo ============================================================

set "ENGINE_DIR=%~dp0"
if "%ENGINE_DIR:~-1%"=="\" set "ENGINE_DIR=%ENGINE_DIR:~0,-1%"

where uv >nul 2>&1
if errorlevel 1 (
    echo [错误] 未检测到 uv，请先安装 uv: https://docs.astral.sh/uv/getting-started/installation/
    exit /b 1
)

REM 默认安装 cuda + local-nlp（确保本机 RTX 4060 Ti 与纯本地零 API 档均开箱即用）
set "AUDIO_EXTRA=cuda"
set "WITH_NLP=1"
set "WITH_LLM=0"
set "WITH_TTS=0"
set "CN_MIRROR=0"

for %%A in (%*) do (
    if /I "%%~A"=="cuda" set "AUDIO_EXTRA=cuda"
    if /I "%%~A"=="--cuda" set "AUDIO_EXTRA=cuda"
    if /I "%%~A"=="directml" set "AUDIO_EXTRA=directml"
    if /I "%%~A"=="--directml" set "AUDIO_EXTRA=directml"
    if /I "%%~A"=="cpu" set "AUDIO_EXTRA=cpu"
    if /I "%%~A"=="--cpu" set "AUDIO_EXTRA=cpu"
    if /I "%%~A"=="lite" (
        set "AUDIO_EXTRA="
        set "WITH_NLP=1"
    )
    if /I "%%~A"=="--lite" (
        set "AUDIO_EXTRA="
        set "WITH_NLP=1"
    )
    if /I "%%~A"=="--with-nlp" set "WITH_NLP=1"
    if /I "%%~A"=="--no-nlp" set "WITH_NLP=0"
    if /I "%%~A"=="--with-llm" set "WITH_LLM=1"
    if /I "%%~A"=="--with-tts" set "WITH_TTS=1"
    if /I "%%~A"=="--cn-mirror" set "CN_MIRROR=1"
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
    exit /b 1
)

echo [3/3] 正在自检已安装环境...
if /I "%AUDIO_EXTRA%"=="cuda" (
    uv run --no-sync --project "%ENGINE_DIR%" python -c "import torch; ok = torch.cuda.is_available(); print('PyTorch:', torch.__version__, '| CUDA可用:', ok, '| GPU:', torch.cuda.get_device_name(0) if ok else 'N/A')"
) else (
    uv run --no-sync --project "%ENGINE_DIR%" python -c "import sys, scipy, numpy; print('Python:', sys.version.split()[0], '| 基础音频依赖就绪')"
)
if errorlevel 1 (
    echo [警告] 环境自检出现异常，请运行 main.py --probe 或 --check-config 查看详细诊断。
    exit /b 1
)

if /I "%AUDIO_EXTRA%"=="directml" (
    echo [DirectML] 正在检查 onnxruntime 是否提供 DmlExecutionProvider...
    uv run --no-sync --project "%ENGINE_DIR%" python -c "import sys, onnxruntime as ort; p = ort.get_available_providers(); print('onnxruntime', ort.__version__, p); sys.exit(0 if 'DmlExecutionProvider' in p else 3)"
    if errorlevel 1 (
        echo [错误] 未检测到 DmlExecutionProvider。可能是 CPU 版 onnxruntime 覆盖了 onnxruntime-directml。
        echo        请执行：uv pip uninstall --python "%ENGINE_DIR%\.venv\Scripts\python.exe" onnxruntime
        echo        然后：  uv pip install --python "%ENGINE_DIR%\.venv\Scripts\python.exe" --reinstall onnxruntime-directml
        echo        或改用 local_cpu 档位（setup_env.bat cpu，100%% 稳定兜底）。
        exit /b 1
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
exit /b 0
