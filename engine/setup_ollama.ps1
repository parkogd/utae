# Utae 本地日语翻译引擎（Ollama）一键安装与配置脚本（兼容 Windows PowerShell 5.1）

# ============================================================
# 控制台防坑初始化：UTF-8 输出 + 禁用 QuickEdit 防止误点窗口冻结
# ============================================================
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $OutputEncoding = [Console]::OutputEncoding
} catch {}

try {
    $winApi = Add-Type -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true)]
public static extern IntPtr GetStdHandle(int nStdHandle);
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
'@ -Name 'UtaeConsoleModeOllama' -Namespace 'Win32' -PassThru -ErrorAction Stop
    $stdInHandle = $winApi::GetStdHandle(-10)
    [uint32]$consoleMode = 0
    if ($winApi::GetConsoleMode($stdInHandle, [ref]$consoleMode)) {
        # 清除 ENABLE_QUICK_EDIT_MODE (0x0040)，同时保持 ENABLE_EXTENDED_FLAGS (0x0080)
        $newMode = ([uint32]($consoleMode -band [uint32]0xFFFFFFBF)) -bor [uint32]0x0080
        [void]$winApi::SetConsoleMode($stdInHandle, $newMode)
    }
} catch {}

function Add-PathEntry {
    param([string]$DirPath)
    if ([string]::IsNullOrWhiteSpace($DirPath)) { return }
    $normalized = $DirPath.TrimEnd('\')
    $parts = @()
    if (-not [string]::IsNullOrWhiteSpace($env:PATH)) {
        $parts = $env:PATH -split ';'
    }
    foreach ($p in $parts) {
        if ($p.Trim().TrimEnd('\') -ieq $normalized) {
            return
        }
    }
    $env:PATH = "$normalized;$env:PATH"
}

function Refresh-OllamaPaths {
    Add-PathEntry (Join-Path $env:LOCALAPPDATA "Programs\Ollama")
    Add-PathEntry (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links")
}

function Resolve-OllamaExe {
    Refresh-OllamaPaths
    $cmd = Get-Command ollama -ErrorAction SilentlyContinue
    if ($cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
        return $cmd.Source
    }
    $defaultExe = Join-Path $env:LOCALAPPDATA "Programs\Ollama\ollama.exe"
    if (Test-Path -LiteralPath $defaultExe) {
        return $defaultExe
    }
    return $null
}

function Test-OllamaApi {
    try {
        $resp = Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:11434/api/tags" -TimeoutSec 2 -ErrorAction Stop
        return ($resp.StatusCode -eq 200)
    } catch {
        return $false
    }
}

function Finish-OllamaSetup {
    param(
        [int]$Code,
        [bool]$SkipPause
    )
    if (-not $SkipPause) {
        Write-Host ""
        Read-Host "按回车键关闭窗口" | Out-Null
    }
    exit $Code
}

# ============================================================
# 解析命令行参数
# ============================================================
$ModelsDir = ""
$TargetModel = ""
$NoPause = $false

for ($i = 0; $i -lt $args.Count; $i++) {
    $rawArg = "$($args[$i])".Trim()
    if ([string]::IsNullOrWhiteSpace($rawArg)) { continue }
    $lowerArg = $rawArg.ToLowerInvariant()

    if ($lowerArg -eq "--models-dir") {
        if (($i + 1) -lt $args.Count) {
            $nextVal = "$($args[$i + 1])".Trim()
            if (-not [string]::IsNullOrWhiteSpace($nextVal)) {
                $ModelsDir = $nextVal.TrimEnd('\')
            }
            $i++
        }
    } elseif ($lowerArg.StartsWith("--models-dir=")) {
        $val = $rawArg.Substring(13).Trim()
        if (-not [string]::IsNullOrWhiteSpace($val)) {
            $ModelsDir = $val.TrimEnd('\')
        }
    } elseif ($lowerArg -eq "--model") {
        if (($i + 1) -lt $args.Count) {
            $nextVal = "$($args[$i + 1])".Trim()
            if (-not [string]::IsNullOrWhiteSpace($nextVal)) {
                $TargetModel = $nextVal
            }
            $i++
        }
    } elseif ($lowerArg.StartsWith("--model=")) {
        $val = $rawArg.Substring(8).Trim()
        if (-not [string]::IsNullOrWhiteSpace($val)) {
            $TargetModel = $val
        }
    } elseif ($lowerArg -eq "--no-pause") {
        $NoPause = $true
    }
}

Write-Host "============================================================"
Write-Host "  Utae 本地日语翻译引擎（Ollama）一键安装与配置"
Write-Host "============================================================"
Write-Host ""
Write-Host "  即将为您自动完成以下步骤："
Write-Host "  1. 检测本机显卡并匹配合适的日语翻译模型"
Write-Host "  2. 检查或安装 Ollama（本地 AI 运行框架）"
Write-Host "  3. 设置模型外置存放目录（如已指定，避免占用 C 盘空间）"
Write-Host "  4. 启动本地服务并下载日语歌词翻译模型"
Write-Host ""

# ============================================================
# 开场显卡与显存检测 + 自动选择目标模型
# ============================================================
$HasNvidiaGpu = $false
$GpuName = ""
$GpuVramMb = 0

if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
    try {
        $smiLines = & nvidia-smi --query-gpu=name,memory.total --format=csv,noheader,nounits 2>$null
        if ($LASTEXITCODE -eq 0 -and $smiLines) {
            foreach ($line in @($smiLines)) {
                $text = "$line".Trim()
                if ([string]::IsNullOrWhiteSpace($text)) { continue }
                $parts = $text -split ','
                if ($parts.Count -ge 2) {
                    $candName = $parts[0].Trim()
                    $candVramRaw = ($parts[1].Trim() -split '\.')[0]
                    $candVram = 0
                    if ([int]::TryParse($candVramRaw, [ref]$candVram)) {
                        if (-not $HasNvidiaGpu -or $candVram -gt $GpuVramMb) {
                            $HasNvidiaGpu = $true
                            $GpuName = $candName
                            $GpuVramMb = $candVram
                        }
                    }
                }
            }
        }
    } catch {}
}

if ($HasNvidiaGpu) {
    Write-Host "[显卡检测] 检测到 NVIDIA 显卡：$GpuName（显存 $GpuVramMb MB）"
} else {
    Write-Host "[显卡检测] 未检测到 NVIDIA 独立显卡（将按通用配置选择轻量模型）"
}

if ([string]::IsNullOrWhiteSpace($TargetModel)) {
    if ($GpuVramMb -ge 5500) {
        $TargetModel = "qwen2.5:7b"
        Write-Host "[模型选择] 显存充足（$GpuVramMb MB >= 5500 MB），自动选用推荐模型：qwen2.5:7b"
        Write-Host "           （翻译更准确、格式更稳定，约 4.7GB）"
    } else {
        $TargetModel = "qwen2.5:3b"
        Write-Host "[模型选择] 自动选用轻量模型：qwen2.5:3b"
        Write-Host "           （体积小巧、普通电脑也能流畅运行，约 1.9GB）"
    }
} else {
    Write-Host "[模型选择] 将使用指定模型：$TargetModel"
}
Write-Host ""

# ============================================================
# [步骤 1/3] 检查或双通道自动安装 Ollama
# ============================================================
Write-Host "[步骤 1/3] 正在检查电脑上是否已安装 Ollama..."
$OllamaExe = Resolve-OllamaExe

if (-not $OllamaExe) {
    Write-Host "[提示] 尚未检测到 Ollama，正在为您自动安装..."
    Write-Host ""

    # 通道 1：通过 winget 安装
    $wingetCmd = Get-Command winget -ErrorAction SilentlyContinue
    if ($wingetCmd) {
        Write-Host "[通道 1/2] 正在通过 Windows 应用包管理器（winget）安装 Ollama..."
        & winget install --id Ollama.Ollama -e --accept-source-agreements --accept-package-agreements
        $OllamaExe = Resolve-OllamaExe
    } else {
        Write-Host "[通道 1/2] 当前系统未检测到 winget，将直接使用官方安装包下载。"
    }
}

if (-not $OllamaExe) {
    Write-Host ""
    Write-Host "[通道 2/2] 正在从官方地址下载 Ollama 安装包（约 500MB～1GB，请耐心等待）..."
    $InstallerPath = Join-Path $env:TEMP "OllamaSetup.exe"
    $downloadOk = $false
    $prevProgress = $ProgressPreference
    try {
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -UseBasicParsing -Uri "https://ollama.com/download/OllamaSetup.exe" -OutFile $InstallerPath -TimeoutSec 300 -ErrorAction Stop
        if (Test-Path -LiteralPath $InstallerPath) {
            $downloadOk = $true
        }
    } catch {
        Write-Host "[下载异常] $($_.Exception.Message)"
    } finally {
        $ProgressPreference = $prevProgress
    }

    if ($downloadOk) {
        Write-Host "[提示] 安装包下载完成，正在启动 Ollama 安装程序，请按提示完成安装..."
        try {
            Start-Process -FilePath $InstallerPath -Wait
        } catch {
            Write-Host "[安装异常] 启动安装程序失败：$($_.Exception.Message)"
        }
        Remove-Item -LiteralPath $InstallerPath -Force -ErrorAction SilentlyContinue
        $OllamaExe = Resolve-OllamaExe
    }
}

if (-not $OllamaExe) {
    Write-Host ""
    Write-Host "============================================================"
    Write-Host "[安装未完成] 自动下载或安装 Ollama 失败"
    Write-Host "============================================================"
    Write-Host "  这通常是由于当前网络访问海外下载源较慢或受限导致的。"
    Write-Host "  您可以回到 Utae 设置页，点击「查看手动安装教程」自行下载并安装 Ollama，"
    Write-Host "  安装完成后再回到设置页点击「自动检测已装模型」并保存即可生效。"
    Finish-OllamaSetup -Code 1 -SkipPause $NoPause
}

Write-Host "[步骤 1/3] Ollama 已就绪："
& $OllamaExe --version
Write-Host ""

# ============================================================
# [步骤 2/3] 配置模型外置目录（如提供 --models-dir）
# ============================================================
if (-not [string]::IsNullOrWhiteSpace($ModelsDir)) {
    Write-Host "[步骤 2/3] 正在配置模型外置目录：$ModelsDir"
    try {
        if (-not (Test-Path -LiteralPath $ModelsDir)) {
            New-Item -ItemType Directory -Path $ModelsDir -Force | Out-Null
        }
        $env:OLLAMA_MODELS = $ModelsDir
        [Environment]::SetEnvironmentVariable("OLLAMA_MODELS", $ModelsDir, "User")
        Write-Host "[已设置] 已将 OLLAMA_MODELS 设为：$ModelsDir"
        Write-Host "         后续模型将保存在此处，不会占满 C 盘空间。"
        Write-Host "[提示]   如果 Ollama 此前已在后台运行，建议右键退出任务栏右下角的"
        Write-Host "         Ollama 托盘图标后重新启动，以确保新目录彻底生效。"
    } catch {
        Write-Host "[警告] 创建或设置模型目录失败：$ModelsDir（$($_.Exception.Message)）"
        Finish-OllamaSetup -Code 1 -SkipPause $NoPause
    }
} else {
    Write-Host "[步骤 2/3] 未指定自定义模型目录，将使用 Ollama 默认存储位置。"
}
Write-Host ""

# ============================================================
# [步骤 3/3] 启动本地服务并下载日语翻译模型
# ============================================================
Write-Host "[步骤 3/3] 正在检查 Ollama 本地服务是否已启动..."

$serviceReady = Test-OllamaApi
if (-not $serviceReady) {
    Write-Host "[提示] 本地服务尚未启动，正在后台启动 Ollama 服务..."
    try {
        Start-Process -FilePath $OllamaExe -ArgumentList "serve" -WindowStyle Hidden
    } catch {
        Write-Host "[提示] 后台启动进程异常：$($_.Exception.Message)"
    }

    for ($attempt = 1; $attempt -le 5; $attempt++) {
        Start-Sleep -Seconds 2
        if (Test-OllamaApi) {
            $serviceReady = $true
            break
        }
        Write-Host "         正在等待 Ollama 服务响应（第 $attempt/5 次检测）..."
    }
}

if (-not $serviceReady) {
    Write-Host ""
    Write-Host "[错误] 等待 10 秒后仍未检测到 Ollama 服务响应（http://127.0.0.1:11434）。"
    Write-Host "       请尝试从开始菜单手动打开一次 Ollama 应用，然后再重新运行本脚本。"
    Finish-OllamaSetup -Code 1 -SkipPause $NoPause
}

Write-Host "[服务就绪] Ollama 本地服务运行正常（http://127.0.0.1:11434）。"
Write-Host ""
Write-Host "[正在下载] 开始下载日语翻译模型 $TargetModel..."
Write-Host "           （首次下载需要几分钟，支持断点续传，请勿关闭窗口）"
Write-Host ""

& $OllamaExe pull $TargetModel
if ($LASTEXITCODE -ne 0) {
    Write-Host ""
    Write-Host "[错误] 模型 $TargetModel 下载失败。"
    Write-Host "       请检查网络连接后重新运行本脚本（支持断点续传，不会白下）。"
    Finish-OllamaSetup -Code 1 -SkipPause $NoPause
}

Write-Host ""
Write-Host "============================================================"
Write-Host "  [配置完成] 本地日语翻译引擎已准备就绪！"
Write-Host "============================================================"
Write-Host "  服务地址：http://127.0.0.1:11434/v1"
Write-Host "  模型名称：$TargetModel"
if (-not [string]::IsNullOrWhiteSpace($ModelsDir)) {
    Write-Host "  模型目录：$ModelsDir"
}
Write-Host ""
Write-Host "  您现在可以关闭本窗口，回到 Utae 设置页点击「自动检测已装模型」并保存即可生效！"
Write-Host "============================================================"

Finish-OllamaSetup -Code 0 -SkipPause $NoPause
