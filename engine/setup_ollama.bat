@echo off
chcp 65001 >nul
setlocal EnableDelayedExpansion

echo ============================================================
echo   Utae 本地日语翻译引擎（Ollama）一键安装与配置
echo ============================================================
echo.
echo   即将为您自动完成以下步骤：
echo   1. 检查或安装 Ollama（本地 AI 运行框架）
echo   2. 设置模型外置存放目录（如已指定，避免占用 C 盘空间）
echo   3. 启动本地服务并下载日语歌词翻译模型
echo.

REM 解析命令行参数
set "MODELS_DIR="
set "TARGET_MODEL="
set "NO_PAUSE=0"

:parse_args
if "%~1"=="" goto :args_done
if /I "%~1"=="--models-dir" (
    if not "%~2"=="" (
        set "MODELS_DIR=%~2"
        shift
    )
    shift
    goto :parse_args
)
if /I "%~1"=="--model" (
    if not "%~2"=="" (
        set "TARGET_MODEL=%~2"
        shift
    )
    shift
    goto :parse_args
)
if /I "%~1"=="--no-pause" (
    set "NO_PAUSE=1"
    shift
    goto :parse_args
)
shift
goto :parse_args
:args_done

REM 将常见 Ollama 及 WinGet 目录补充进当前会话 PATH
set "PATH=%LOCALAPPDATA%\Programs\Ollama;%LOCALAPPDATA%\Microsoft\WinGet\Links;%PATH%"

REM ============================================================
REM [步骤 1/3] 检查或安装 Ollama
REM ============================================================
echo [步骤 1/3] 正在检查电脑上是否已安装 Ollama...
where ollama >nul 2>&1
if not errorlevel 1 goto :ollama_ready
if exist "%LOCALAPPDATA%\Programs\Ollama\ollama.exe" goto :ollama_ready

echo [提示] 尚未检测到 Ollama，正在为您自动安装...
echo.

REM 通道 1：通过 winget 安装
where winget >nul 2>&1
if errorlevel 1 goto :no_winget

echo [通道 1/2] 正在通过 Windows 应用包管理器（winget）安装 Ollama...
winget install --id Ollama.Ollama -e --accept-source-agreements --accept-package-agreements
set "PATH=%LOCALAPPDATA%\Programs\Ollama;%LOCALAPPDATA%\Microsoft\WinGet\Links;%PATH%"

where ollama >nul 2>&1
if not errorlevel 1 goto :ollama_ready
if exist "%LOCALAPPDATA%\Programs\Ollama\ollama.exe" goto :ollama_ready
goto :ollama_channel2

:no_winget
echo [通道 1/2] 当前系统未检测到 winget，将直接使用官方安装包下载。

:ollama_channel2
echo.
echo [通道 2/2] 正在从官方地址下载 Ollama 安装包（约 500MB～1GB，请耐心等待）...
set "OLLAMA_INSTALLER=%TEMP%\OllamaSetup.exe"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$ProgressPreference = 'SilentlyContinue'; try { Invoke-WebRequest -UseBasicParsing -Uri 'https://ollama.com/download/OllamaSetup.exe' -OutFile '%OLLAMA_INSTALLER%' -TimeoutSec 300; exit 0 } catch { Write-Host $_.Exception.Message; exit 1 }"
if errorlevel 1 goto :ollama_install_failed
if not exist "%OLLAMA_INSTALLER%" goto :ollama_install_failed

echo [提示] 安装包下载完成，正在启动 Ollama 安装程序，请按提示完成安装...
start /wait "" "%OLLAMA_INSTALLER%"
del /f /q "%OLLAMA_INSTALLER%" >nul 2>&1

set "PATH=%LOCALAPPDATA%\Programs\Ollama;%LOCALAPPDATA%\Microsoft\WinGet\Links;%PATH%"
where ollama >nul 2>&1
if not errorlevel 1 goto :ollama_ready
if exist "%LOCALAPPDATA%\Programs\Ollama\ollama.exe" goto :ollama_ready

:ollama_install_failed
echo.
echo ============================================================
echo [安装未完成] 自动下载或安装 Ollama 失败
echo ============================================================
echo   这通常是由于当前网络访问海外下载源较慢或受限导致的。
echo   您可以回到 Utae 设置页，点击「查看手动安装教程」自行下载并安装 Ollama，
echo   安装完成后再回到设置页点击「自动检测已装模型」并保存即可生效。
echo.
set "EXIT_CODE=1"
goto :finish

:ollama_ready
set "PATH=%LOCALAPPDATA%\Programs\Ollama;%PATH%"
where ollama >nul 2>&1
if errorlevel 1 goto :ollama_not_found

echo [步骤 1/3] Ollama 已就绪：
ollama --version
echo.
goto :step2_models_dir

:ollama_not_found
echo [错误] 未能定位到 ollama.exe，请尝试重启电脑或重新安装 Ollama。
set "EXIT_CODE=1"
goto :finish

REM ============================================================
REM [步骤 2/3] 配置模型外置目录（如提供 --models-dir）
REM ============================================================
:step2_models_dir
if "%MODELS_DIR%"=="" goto :models_dir_default
if "%MODELS_DIR:~-1%"=="\" set "MODELS_DIR=%MODELS_DIR:~0,-1%"
echo [步骤 2/3] 正在配置模型外置目录：%MODELS_DIR%
if exist "%MODELS_DIR%" goto :models_dir_ready
mkdir "%MODELS_DIR%" >nul 2>&1
if errorlevel 1 goto :models_dir_failed

:models_dir_ready
set "OLLAMA_MODELS=%MODELS_DIR%"
setx OLLAMA_MODELS "%MODELS_DIR%" >nul 2>&1
echo [已设置] 已将 OLLAMA_MODELS 设为：%MODELS_DIR%
echo          后续模型将保存在此处，不会占满 C 盘空间。
echo [提示]   如果 Ollama 此前已在后台运行，建议右键退出任务栏右下角的
echo          Ollama 托盘图标后重新启动，以确保新目录彻底生效。
goto :after_models_dir

:models_dir_failed
echo [警告] 创建目录失败：%MODELS_DIR%，请检查磁盘权限或路径是否正确。
set "EXIT_CODE=1"
goto :finish

:models_dir_default
echo [步骤 2/3] 未指定自定义模型目录，将使用 Ollama 默认存储位置。

:after_models_dir
echo.

REM ============================================================
REM 自动选择或确认目标翻译模型
REM ============================================================
if not "%TARGET_MODEL%"=="" goto :model_specified
set "GPU_VRAM_MB=0"
set "CANDIDATE_MB=0"
nvidia-smi >nul 2>&1
if errorlevel 1 goto :select_model_by_vram
for /f "usebackq tokens=1 delims=,. " %%M in (`nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2^>nul`) do (
    set "CANDIDATE_MB=0"
    set /a "CANDIDATE_MB=%%M" 2>nul
    if !CANDIDATE_MB! GTR !GPU_VRAM_MB! set "GPU_VRAM_MB=!CANDIDATE_MB!"
)

:select_model_by_vram
if !GPU_VRAM_MB! GEQ 5500 goto :select_model_7b
set "TARGET_MODEL=qwen2.5:3b"
echo [模型选择] 自动选用轻量模型：qwen2.5:3b
echo            （体积小巧、普通电脑也能流畅运行，约 1.9GB）
goto :after_model_select

:select_model_7b
set "TARGET_MODEL=qwen2.5:7b"
echo [模型选择] 检测到 NVIDIA 显卡（显存 !GPU_VRAM_MB! MB），自动选用推荐模型：qwen2.5:7b
echo            （翻译更准确、格式更稳定，约 4.7GB）
goto :after_model_select

:model_specified
echo [模型选择] 将使用指定模型：%TARGET_MODEL%

:after_model_select
echo.

REM ============================================================
REM [步骤 3/3] 启动本地服务并下载日语翻译模型
REM ============================================================
echo [步骤 3/3] 正在检查 Ollama 本地服务是否已启动...
call :check_ollama_api
if not errorlevel 1 goto :service_running

echo [提示] 本地服务尚未启动，正在后台启动 Ollama 服务...
start "" /b ollama serve >nul 2>&1

set "WAIT_TRY=0"
:wait_service_loop
set /a WAIT_TRY+=1
timeout /t 2 /nobreak >nul
call :check_ollama_api
if not errorlevel 1 goto :service_running
if !WAIT_TRY! GEQ 5 goto :service_timeout
echo          正在等待 Ollama 服务响应（第 !WAIT_TRY!/5 次检测）...
goto :wait_service_loop

:service_timeout
echo.
echo [错误] 等待 10 秒后仍未检测到 Ollama 服务响应（http://127.0.0.1:11434）。
echo        请尝试从开始菜单手动打开一次 Ollama 应用，然后再重新运行本脚本。
set "EXIT_CODE=1"
goto :finish

:service_running
echo [服务就绪] Ollama 本地服务运行正常（http://127.0.0.1:11434）。
echo.
echo [正在下载] 开始下载日语翻译模型 %TARGET_MODEL%...
echo            （首次下载需要几分钟，支持断点续传，请勿关闭窗口）
echo.
ollama pull %TARGET_MODEL%
if errorlevel 1 goto :pull_failed

echo.
echo ============================================================
echo   [配置完成] 本地日语翻译引擎已准备就绪！
echo ============================================================
echo   服务地址：http://127.0.0.1:11434/v1
echo   模型名称：%TARGET_MODEL%
if not "%MODELS_DIR%"=="" echo   模型目录：%MODELS_DIR%
echo.
echo   您现在可以关闭本窗口，回到 Utae 设置页点击「自动检测已装模型」并保存即可生效！
echo ============================================================
set "EXIT_CODE=0"
goto :finish

:pull_failed
echo.
echo [错误] 模型 %TARGET_MODEL% 下载失败。
echo        请检查网络连接后重新运行本脚本（支持断点续传，不会白下）。
set "EXIT_CODE=1"
goto :finish

:check_ollama_api
powershell -NoProfile -Command "try { $r = Invoke-WebRequest -UseBasicParsing -Uri 'http://127.0.0.1:11434/api/tags' -TimeoutSec 2; if ($r.StatusCode -eq 200) { exit 0 } else { exit 1 } } catch { exit 1 }" >nul 2>&1
exit /b %errorlevel%

:finish
if "%NO_PAUSE%"=="1" goto :eof_exit
echo.
pause
:eof_exit
exit /b %EXIT_CODE%
