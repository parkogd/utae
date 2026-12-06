@echo off
chcp 65001 >nul
setlocal enabledelayedexpansion

echo ============================================================
echo   Utae 电脑端制歌环境一键初始化
echo ============================================================
echo.
echo   本窗口将自动为 Utae 配置独立的制歌运行环境（包含独立 Python
echo   与音频处理组件，不会影响电脑上已安装的其他软件）。
echo   首次安装需要下载组件，大约需要 3～10 分钟，请耐心等待。
echo.

set "ENGINE_DIR=%~dp0"
if "%ENGINE_DIR:~-1%"=="\" set "ENGINE_DIR=%ENGINE_DIR:~0,-1%"

REM 强制 copy 模式，防止 Windows 上目录联接/Junction 触发 uv trampoline os error 2
set "UV_LINK_MODE=copy"

REM 将 uv 常见安装路径临时追加到当前会话 PATH（避免刚装完未重启终端找不到）
set "PATH=%USERPROFILE%\.local\bin;%USERPROFILE%\.cargo\bin;%LOCALAPPDATA%\Microsoft\WinGet\Links;%PATH%"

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

REM ============================================================
REM [步骤 1/3] 检查并自动安装环境管理工具 uv（双通道兜底）
REM ============================================================
where uv >nul 2>&1
if not errorlevel 1 goto :uv_ready

echo [步骤 1/3] 未检测到环境管理工具 uv，正在自动安装...
echo            （安装完成后会自动准备独立 Python，不会改动系统环境）
echo.
echo [通道 1/2] 正在通过官方脚本安装 uv...
powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://astral.sh/uv/install.ps1 | iex"
set "PATH=%USERPROFILE%\.local\bin;%USERPROFILE%\.cargo\bin;%LOCALAPPDATA%\Microsoft\WinGet\Links;%PATH%"

where uv >nul 2>&1
if not errorlevel 1 goto :uv_ready

echo.
echo [通道 1 失败] 正在尝试通过 Windows 应用包管理器（winget）安装 uv...
where winget >nul 2>&1
if errorlevel 1 goto :no_winget

winget install --id astral-sh.uv -e --accept-source-agreements --accept-package-agreements
set "PATH=%USERPROFILE%\.local\bin;%USERPROFILE%\.cargo\bin;%LOCALAPPDATA%\Microsoft\WinGet\Links;%PATH%"

where uv >nul 2>&1
if not errorlevel 1 goto :uv_ready

REM 额外扫描 WinGet Packages 目录，防止某些系统未立即生成 Links 软链
for /d %%D in ("%LOCALAPPDATA%\Microsoft\WinGet\Packages\astral-sh.uv*") do (
    if exist "%%~D\uv.exe" set "PATH=%%~D;%PATH%"
)

where uv >nul 2>&1
if not errorlevel 1 goto :uv_ready
goto :uv_install_failed

:no_winget
echo [提示] 当前系统未检测到 winget，无法使用通道 2。

:uv_install_failed
echo.
echo ============================================================
echo [安装中断] 未能自动安装环境管理工具 uv
echo ============================================================
echo   这通常是由于网络暂时无法连接下载源，或当前处于离线状态。
echo   您可以按以下方式手动完成：
echo   1. 检查网络连接或开启加速器后，重新运行本脚本；
echo   2. 或用浏览器访问 https://docs.astral.sh/uv/getting-started/installation/
echo      下载 Windows 版 uv.exe；
echo   3. 将下载好的 uv.exe 放到以下文件夹中：
echo      %USERPROFILE%\.local\bin\
echo   4. 放好后重新打开本脚本即可继续自动安装。
echo.
set "EXIT_CODE=1"
goto :finish

:uv_ready
echo [步骤 1/3] 环境管理工具 uv 已就绪：
uv --version
echo.

REM 未显式指定音频档位时，自动探测是否存在 NVIDIA 显卡
if "%EXPLICIT_AUDIO%"=="1" goto :after_hw_detect
nvidia-smi >nul 2>&1
if errorlevel 1 goto :hw_cpu
set "AUDIO_EXTRA=cuda"
echo [硬件检测] 检测到 NVIDIA 显卡，将为您安装 GPU 加速版本（制歌速度更快）。
goto :after_hw_detect

:hw_cpu
set "AUDIO_EXTRA=cpu"
echo [硬件检测] 未检测到 NVIDIA 独立显卡，将为您安装通用 CPU 版本（稳定兼容，速度稍慢）。

:after_hw_detect
set "UV_EXTRAS="
if not "%AUDIO_EXTRA%"=="" set "UV_EXTRAS=!UV_EXTRAS! --extra %AUDIO_EXTRA%"
if "%WITH_NLP%"=="1" set "UV_EXTRAS=!UV_EXTRAS! --extra local-nlp"
if "%WITH_LLM%"=="1" set "UV_EXTRAS=!UV_EXTRAS! --extra local-llm"
if "%WITH_TTS%"=="1" set "UV_EXTRAS=!UV_EXTRAS! --extra local-tts"

echo.
echo [说明] 本次安装将同步所选功能组件（扩展组:%UV_EXTRAS%）。
echo        若日后重新运行本脚本，环境会按当次所选配置自动更新。
echo.
echo [步骤 2/3] 正在下载并配置制歌运行环境（首次约需 3～10 分钟，请勿关闭窗口）...
if "%CN_MIRROR%"=="1" goto :sync_cn_mirror

REM 默认模式：优先使用锁定文件加速，失败时回退常规模式
uv sync --frozen --project "%ENGINE_DIR%" %UV_EXTRAS%
if not errorlevel 1 goto :sync_ok

echo.
echo [提示] 锁定模式同步未通过，正在尝试常规模式重新同步...
uv sync --project "%ENGINE_DIR%" %UV_EXTRAS%
if not errorlevel 1 goto :sync_ok
goto :sync_failed

:sync_cn_mirror
if "%HF_ENDPOINT%"=="" set "HF_ENDPOINT=https://hf-mirror.com"
echo [加速镜像] 已启用国内镜像源，下载组件将更稳定快速。
echo [镜像 1/3] 正在尝试通过阿里云镜像下载组件...
uv sync --project "%ENGINE_DIR%" --default-index https://mirrors.aliyun.com/pypi/simple/ %UV_EXTRAS%
if not errorlevel 1 goto :sync_ok

echo.
echo [镜像 1/3 失败] 正在自动切换到腾讯云镜像（2/3）...
uv sync --project "%ENGINE_DIR%" --default-index https://mirrors.cloud.tencent.com/pypi/simple/ %UV_EXTRAS%
if not errorlevel 1 goto :sync_ok

echo.
echo [镜像 2/3 失败] 正在自动回退到官方锁定源（3/3）...
uv sync --frozen --project "%ENGINE_DIR%" %UV_EXTRAS%
if not errorlevel 1 goto :sync_ok

:sync_failed
echo.
echo [错误] 组件下载或环境配置失败（全部可用通道均未成功）。
echo        请检查网络连接，或尝试加上 --cn-mirror 参数重试。
set "EXIT_CODE=1"
goto :finish

:sync_ok
echo.
echo [步骤 3/3] 正在检查制歌环境是否正常工作...
if /I "%AUDIO_EXTRA%"=="cuda" goto :check_cuda
uv run --no-sync --project "%ENGINE_DIR%" python -c "import sys, scipy, numpy; print('Python:', sys.version.split()[0], '| 基础音频组件就绪')"
if errorlevel 1 goto :check_failed
goto :check_directml

:check_cuda
uv run --no-sync --project "%ENGINE_DIR%" python -c "import torch; ok = torch.cuda.is_available(); print('PyTorch:', torch.__version__, '| GPU 加速可用:', ok, '| 显卡:', torch.cuda.get_device_name(0) if ok else '未检测到')"
if errorlevel 1 goto :check_failed
goto :check_directml

:check_failed
echo [警告] 环境自检未通过，您可以回到软件查看诊断信息或重新运行本脚本。
set "EXIT_CODE=1"
goto :finish

:check_directml
if /I not "%AUDIO_EXTRA%"=="directml" goto :check_llm
echo [DirectML] 正在检查显卡 DirectML 加速支持...
uv run --no-sync --project "%ENGINE_DIR%" python -c "import sys, onnxruntime as ort; p = ort.get_available_providers(); print('onnxruntime', ort.__version__, p); sys.exit(0 if 'DmlExecutionProvider' in p else 3)"
if errorlevel 1 goto :directml_failed
echo [DirectML] 提示：DirectML 模式需要将兼容的 Demucs ONNX 模型放入数据目录的 models\onnx\ 文件夹；
echo            如无该模型，建议改用通用 CPU 模式。
goto :check_llm

:directml_failed
echo [错误] 未检测到 DirectML 加速模块，可能是普通 CPU 版本覆盖了 DirectML 版本。
echo        请尝试依次执行以下命令修复，或改用通用 CPU 档位（setup_env.bat cpu）：
echo        uv pip uninstall --python "%ENGINE_DIR%\.venv\Scripts\python.exe" onnxruntime
echo        uv pip install --python "%ENGINE_DIR%\.venv\Scripts\python.exe" --reinstall onnxruntime-directml
set "EXIT_CODE=1"
goto :finish

:check_llm
if not "%WITH_LLM%"=="1" goto :all_done
echo [本地大模型] 正在检查 llama-cpp-python 显卡加速支持...
uv run --no-sync --project "%ENGINE_DIR%" python -c "import llama_cpp; print('llama-cpp-python', llama_cpp.__version__, '| GPU 加速支持:', llama_cpp.llama_supports_gpu_offload())"
echo [本地大模型] 提示：更推荐使用 Ollama（无需编译、即装即用），可运行 setup_ollama.bat 一键配置。

:all_done
echo.
echo ============================================================
echo   [安装完成] Utae 制歌环境已全部准备就绪！
echo   您现在可以关闭本窗口，回到 Utae 软件中点击右上角「重新检测」即可开始制歌。
echo ============================================================
set "EXIT_CODE=0"

:finish
if "%NO_PAUSE%"=="1" goto :eof_exit
echo.
pause
:eof_exit
exit /b %EXIT_CODE%
