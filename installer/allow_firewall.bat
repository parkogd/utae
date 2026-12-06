@echo off
chcp 65001 >nul
setlocal EnableExtensions EnableDelayedExpansion

set "RULE_NAME=Utae LAN Sync"
set "QUIET=0"
set "CUSTOM_EXE="

:parse_args
if "%~1"=="" goto :args_done
if /i "%~1"=="/quiet" (
    set "QUIET=1"
) else if /i "%~1"=="-quiet" (
    set "QUIET=1"
) else if not defined CUSTOM_EXE (
    set "CUSTOM_EXE=%~1"
)
shift
goto :parse_args

:args_done
if defined CUSTOM_EXE (
    if exist "!CUSTOM_EXE!" (
        set "EXE_PATH=!CUSTOM_EXE!"
    ) else (
        set "EXE_PATH=%~dp0utae.exe"
    )
) else (
    set "EXE_PATH=%~dp0utae.exe"
)

if not exist "!EXE_PATH!" (
    echo [错误] 未找到 Utae 主程序：!EXE_PATH!
    echo 请将本脚本放在 utae.exe 同级目录，或在命令行中传入 utae.exe 的完整路径。
    if "!QUIET!"=="0" pause
    exit /b 1
)

rem 检测管理员权限；若非管理员则通过 PowerShell 触发 UAC 提权重新运行
net session >nul 2>&1
if not "!errorlevel!"=="0" (
    echo 正在请求管理员权限以配置 Windows 防火墙入站放行规则...
    set "UTAE_SELF=%~f0"
    set "UTAE_EXE=!EXE_PATH!"
    set "UTAE_Q="
    if "!QUIET!"=="1" set "UTAE_Q= /quiet"
    powershell -NoProfile -ExecutionPolicy Bypass -Command "$q=[char]34; Start-Process -FilePath $env:UTAE_SELF -ArgumentList ($q + $env:UTAE_EXE + $q + $env:UTAE_Q) -Verb RunAs"
    if not "!errorlevel!"=="0" (
        echo [提示] 未获得管理员授权，已取消防火墙配置。
        if "!QUIET!"=="0" pause
        exit /b 1
    )
    exit /b 0
)

echo ============================================================
echo   Utae 局域网同步 Windows 防火墙一键放行工具
echo ============================================================
echo 目标程序：!EXE_PATH!
echo 规则名称：!RULE_NAME!（仅专用网络入站放行）
echo.

netsh advfirewall firewall delete rule name="!RULE_NAME!" >nul 2>&1
netsh advfirewall firewall add rule name="!RULE_NAME!" dir=in action=allow program="!EXE_PATH!" enable=yes profile=private description="Allow Utae desktop to serve on-demand LAN sync for Android"
if not "!errorlevel!"=="0" (
    echo.
    echo [失败] 添加防火墙规则失败（退出码 !errorlevel!）。
    echo 请检查系统防火墙服务状态，或手动在 Windows 安全中心放行 utae.exe。
    if "!QUIET!"=="0" pause
    exit /b 1
)

echo.
echo [成功] 已放行 Utae 局域网同步入站连接（规则：!RULE_NAME!，作用域：专用网络）。
echo 现在可返回 Utae 桌面端打开「同步与备份」弹窗，使用手机扫码同步歌曲与笔记。
if "!QUIET!"=="0" (
    echo.
    pause
)
exit /b 0
