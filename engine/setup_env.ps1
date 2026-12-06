# Utae 电脑端制歌环境一键初始化脚本（兼容 Windows PowerShell 5.1）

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
'@ -Name 'UtaeConsoleModeEnv' -Namespace 'Win32' -PassThru -ErrorAction Stop
    $stdInHandle = $winApi::GetStdHandle(-10)
    [uint32]$consoleMode = 0
    if ($winApi::GetConsoleMode($stdInHandle, [ref]$consoleMode)) {
        # 清除 ENABLE_QUICK_EDIT_MODE (0x0040)，同时保持 ENABLE_EXTENDED_FLAGS (0x0080)
        $newMode = ([uint32]($consoleMode -band [uint32]0xFFFFFFBF)) -bor [uint32]0x0080
        [void]$winApi::SetConsoleMode($stdInHandle, $newMode)
    }
} catch {}

# 强制 copy 模式，防止 Windows 上目录联接/Junction 触发 uv trampoline os error 2
$env:UV_LINK_MODE = "copy"

$EngineDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($EngineDir)) {
    $EngineDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
$EngineDir = $EngineDir.TrimEnd('\')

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

function Refresh-UvPaths {
    Add-PathEntry (Join-Path $env:USERPROFILE ".local\bin")
    Add-PathEntry (Join-Path $env:USERPROFILE ".cargo\bin")
    Add-PathEntry (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links")
}

function Finish-Setup {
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
$AudioExtra = "cuda"
$ExplicitAudio = $false
$WithNlp = $true
$WithLlm = $false
$WithTts = $false
$CnMirror = $false
$NoPause = $false
$DataDir = ""

for ($i = 0; $i -lt $args.Count; $i++) {
    $rawArg = "$($args[$i])".Trim()
    if ([string]::IsNullOrWhiteSpace($rawArg)) { continue }
    $lowerArg = $rawArg.ToLowerInvariant()

    if ($lowerArg -eq "cuda" -or $lowerArg -eq "--cuda") {
        $AudioExtra = "cuda"
        $ExplicitAudio = $true
    } elseif ($lowerArg -eq "cpu" -or $lowerArg -eq "--cpu") {
        $AudioExtra = "cpu"
        $ExplicitAudio = $true
    } elseif ($lowerArg -eq "directml" -or $lowerArg -eq "--directml") {
        $AudioExtra = "directml"
        $ExplicitAudio = $true
    } elseif ($lowerArg -eq "lite" -or $lowerArg -eq "--lite") {
        $AudioExtra = ""
        $WithNlp = $true
        $ExplicitAudio = $true
    } elseif ($lowerArg -eq "--cn-mirror") {
        $CnMirror = $true
    } elseif ($lowerArg -eq "--with-nlp") {
        $WithNlp = $true
    } elseif ($lowerArg -eq "--no-nlp") {
        $WithNlp = $false
    } elseif ($lowerArg -eq "--with-llm") {
        $WithLlm = $true
    } elseif ($lowerArg -eq "--with-tts") {
        $WithTts = $true
    } elseif ($lowerArg -eq "--no-pause") {
        $NoPause = $true
    } elseif ($lowerArg -eq "--data-dir") {
        if (($i + 1) -lt $args.Count) {
            $nextVal = "$($args[$i + 1])".Trim()
            if (-not [string]::IsNullOrWhiteSpace($nextVal)) {
                $DataDir = $nextVal.TrimEnd('\')
            }
            $i++
        }
    } elseif ($lowerArg.StartsWith("--data-dir=")) {
        $val = $rawArg.Substring(11).Trim()
        if (-not [string]::IsNullOrWhiteSpace($val)) {
            $DataDir = $val.TrimEnd('\')
        }
    }
}

Write-Host "============================================================"
Write-Host "  Utae 电脑端制歌环境一键初始化"
Write-Host "============================================================"
Write-Host ""
Write-Host "  本窗口将自动为 Utae 配置独立的制歌运行环境（包含独立 Python"
Write-Host "  与音频处理组件，不会影响电脑上已安装的其他软件）。"
Write-Host "  首次安装需要下载组件，大约需要 3～10 分钟，请耐心等待。"
Write-Host ""

# ============================================================
# [步骤 0/3] 开场硬件体检与方案推荐
# ============================================================
Write-Host "[步骤 0/3] 正在进行电脑硬件体检..."

$CpuCores = $null
try {
    $cpuSum = (Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
    if ($cpuSum -and $cpuSum -gt 0) {
        $CpuCores = [int]$cpuSum
    }
} catch {}
if ($null -eq $CpuCores -and -not [string]::IsNullOrWhiteSpace($env:NUMBER_OF_PROCESSORS)) {
    $parsedCores = 0
    if ([int]::TryParse($env:NUMBER_OF_PROCESSORS, [ref]$parsedCores)) {
        $CpuCores = $parsedCores
    }
}

$RamGb = $null
try {
    $totalMem = (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory
    if ($totalMem -and $totalMem -gt 0) {
        $RamGb = [math]::Round(($totalMem / 1GB), 1)
    }
} catch {}

$EngineDrive = ""
$FreeSpaceGb = $null
try {
    $rootPath = [System.IO.Path]::GetPathRoot($EngineDir)
    if (-not [string]::IsNullOrWhiteSpace($rootPath) -and $rootPath.Length -ge 1) {
        $driveLetter = $rootPath.Substring(0, 1)
        $EngineDrive = "${driveLetter}:"
        $driveInfo = New-Object System.IO.DriveInfo($driveLetter)
        $FreeSpaceGb = [math]::Round(($driveInfo.AvailableFreeSpace / 1GB), 1)
    }
} catch {}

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

Write-Host "------------------------------------------------------------"
Write-Host "  本机硬件体检报告："
if ($null -ne $CpuCores) {
    Write-Host "  - CPU 逻辑核心数：$CpuCores 核"
} else {
    Write-Host "  - CPU 逻辑核心数：未知"
}
if ($null -ne $RamGb) {
    Write-Host "  - 物理内存容量：  $RamGb GB"
} else {
    Write-Host "  - 物理内存容量：  未知"
}
if ($null -ne $FreeSpaceGb) {
    Write-Host "  - 引擎所在磁盘：  $EngineDrive（可用空间 $FreeSpaceGb GB）"
} else {
    Write-Host "  - 引擎所在磁盘：  $EngineDir"
}
if ($HasNvidiaGpu) {
    Write-Host "  - 独立显卡检测：  $GpuName（显存 $GpuVramMb MB）"
} else {
    Write-Host "  - 独立显卡检测：  未检测到 NVIDIA 独立显卡"
}
Write-Host "------------------------------------------------------------"

if ($null -ne $FreeSpaceGb -and $FreeSpaceGb -lt 6) {
    Write-Host "[空间提示] 当前 $EngineDrive 盘可用空间仅剩 $FreeSpaceGb GB，建议至少预留 6 GB 空间以避免组件下载中断。"
}

if (-not $ExplicitAudio) {
    if ($HasNvidiaGpu -and $GpuVramMb -ge 3800) {
        $AudioExtra = "cuda"
        Write-Host "[推荐方案] 检测到满足要求的 NVIDIA 显卡，将自动安装：NVIDIA 显卡加速版（速度更快）。"
    } elseif ($HasNvidiaGpu) {
        $AudioExtra = "cpu"
        Write-Host "[推荐方案] 检测到 NVIDIA 显卡，但显存（$GpuVramMb MB）低于 3800 MB，将自动安装：通用 CPU 兼容版（兼容所有电脑）。"
    } else {
        $AudioExtra = "cpu"
        Write-Host "[推荐方案] 未检测到 NVIDIA 独立显卡，将自动安装：通用 CPU 兼容版（兼容所有电脑）。"
    }
} else {
    $modeLabel = "精简模式（仅基础单轨）"
    if ($AudioExtra -eq "cuda") { $modeLabel = "NVIDIA 显卡加速版（cuda）" }
    elseif ($AudioExtra -eq "cpu") { $modeLabel = "通用 CPU 兼容版（cpu）" }
    elseif ($AudioExtra -eq "directml") { $modeLabel = "DirectML 显卡加速版（directml）" }
    Write-Host "[指定方案] 已按启动参数选用：$modeLabel。"
}
Write-Host ""

# ============================================================
# [步骤 1/3] 检查并自动安装环境管理工具 uv（双通道兜底）
# ============================================================
Refresh-UvPaths

$uvCmd = Get-Command uv -ErrorAction SilentlyContinue
if (-not $uvCmd) {
    Write-Host "[步骤 1/3] 未检测到环境管理工具 uv，正在自动安装..."
    Write-Host "           （安装完成后会自动准备独立 Python，不会改动系统环境）"
    Write-Host ""
    Write-Host "[通道 1/2] 正在通过官方脚本安装 uv..."
    try {
        Invoke-RestMethod -Uri "https://astral.sh/uv/install.ps1" | Invoke-Expression
    } catch {
        Write-Host "[通道 1 提示] 官方脚本执行未成功：$($_.Exception.Message)"
    }
    Refresh-UvPaths
    $uvCmd = Get-Command uv -ErrorAction SilentlyContinue
}

if (-not $uvCmd) {
    Write-Host ""
    Write-Host "[通道 1 失败] 正在尝试通过 Windows 应用包管理器（winget）安装 uv..."
    $wingetCmd = Get-Command winget -ErrorAction SilentlyContinue
    if ($wingetCmd) {
        & winget install --id astral-sh.uv -e --accept-source-agreements --accept-package-agreements
        Refresh-UvPaths
        $uvCmd = Get-Command uv -ErrorAction SilentlyContinue

        if (-not $uvCmd) {
            $wingetPkgRoot = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages"
            if (Test-Path -LiteralPath $wingetPkgRoot) {
                $pkgDirs = Get-ChildItem -Path $wingetPkgRoot -Directory -Filter "astral-sh.uv*" -ErrorAction SilentlyContinue
                foreach ($pkgDir in $pkgDirs) {
                    $directExe = Join-Path $pkgDir.FullName "uv.exe"
                    if (Test-Path -LiteralPath $directExe) {
                        Add-PathEntry $pkgDir.FullName
                        break
                    }
                    $nestedExe = Get-ChildItem -Path $pkgDir.FullName -Filter "uv.exe" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
                    if ($nestedExe) {
                        Add-PathEntry $nestedExe.DirectoryName
                        break
                    }
                }
            }
            $uvCmd = Get-Command uv -ErrorAction SilentlyContinue
        }
    } else {
        Write-Host "[提示] 当前系统未检测到 winget，无法使用通道 2。"
    }
}

if (-not $uvCmd) {
    Write-Host ""
    Write-Host "============================================================"
    Write-Host "[安装中断] 未能自动安装环境管理工具 uv"
    Write-Host "============================================================"
    Write-Host "  这通常是由于网络暂时无法连接下载源，或当前处于离线状态。"
    Write-Host "  您可以按以下方式手动完成："
    Write-Host "  1. 检查网络连接或开启加速器后，重新运行本脚本；"
    Write-Host "  2. 或用浏览器访问 https://docs.astral.sh/uv/getting-started/installation/"
    Write-Host "     下载 Windows 版 uv.exe；"
    Write-Host "  3. 将下载好的 uv.exe 放到以下文件夹中："
    Write-Host "     $env:USERPROFILE\.local\bin\"
    Write-Host "  4. 放好后重新打开本脚本即可继续自动安装。"
    Finish-Setup -Code 1 -SkipPause $NoPause
}

Write-Host "[步骤 1/3] 环境管理工具 uv 已就绪："
& uv --version
Write-Host ""

# ============================================================
# [步骤 2/3] 全链路下载独立 Python 3.11 与制歌组件（三级容灾）
# ============================================================
$UvExtras = @()
if (-not [string]::IsNullOrWhiteSpace($AudioExtra)) {
    $UvExtras += @("--extra", $AudioExtra)
}
if ($WithNlp) {
    $UvExtras += @("--extra", "local-nlp")
}
if ($WithLlm) {
    $UvExtras += @("--extra", "local-llm")
}
if ($WithTts) {
    $UvExtras += @("--extra", "local-tts")
}

$extrasText = if ($UvExtras.Count -gt 0) { $UvExtras -join " " } else { "（无额外扩展）" }
Write-Host "[说明] 本次安装将同步所选功能组件（扩展组：$extrasText）。"
Write-Host "       若日后重新运行本脚本，环境会按当次所选配置自动更新。"
Write-Host ""
Write-Host "[步骤 2/3] 正在下载并配置制歌运行环境（首次约需 3～10 分钟，请勿关闭窗口）..."

$SyncOk = $false
if ($CnMirror) {
    if ([string]::IsNullOrWhiteSpace($env:HF_ENDPOINT)) {
        $env:HF_ENDPOINT = "https://hf-mirror.com"
    }
    $env:UV_PYTHON_INSTALL_MIRROR = "https://registry.npmmirror.com/-/binary/python-build-standalone"
    Write-Host "[加速镜像] 已启用国内镜像源（PyPI + Python 运行时镜像），下载组件将更稳定快速。"

    Write-Host "[镜像 1/3] 正在尝试通过阿里云镜像下载组件..."
    & uv sync --project $EngineDir --default-index https://mirrors.aliyun.com/pypi/simple/ @UvExtras
    if ($LASTEXITCODE -eq 0) {
        $SyncOk = $true
    }

    if (-not $SyncOk) {
        # 回退官方 Python 源，避免国内 Python 镜像偶发版本滞后
        Remove-Item Env:UV_PYTHON_INSTALL_MIRROR -ErrorAction SilentlyContinue
        Write-Host ""
        Write-Host "[镜像 1/3 失败] 已回退官方 Python 下载源，正在自动切换到腾讯云镜像（2/3）..."
        & uv sync --project $EngineDir --default-index https://mirrors.cloud.tencent.com/pypi/simple/ @UvExtras
        if ($LASTEXITCODE -eq 0) {
            $SyncOk = $true
        }
    }

    if (-not $SyncOk) {
        Write-Host ""
        Write-Host "[镜像 2/3 失败] 正在自动回退到官方锁定源（3/3）..."
        & uv sync --frozen --project $EngineDir @UvExtras
        if ($LASTEXITCODE -eq 0) {
            $SyncOk = $true
        }
    }
} else {
    Write-Host "[通道 1/2] 正在通过官方锁定源同步组件..."
    & uv sync --frozen --project $EngineDir @UvExtras
    if ($LASTEXITCODE -eq 0) {
        $SyncOk = $true
    }

    if (-not $SyncOk) {
        Write-Host ""
        Write-Host "[提示] 锁定模式同步未通过，正在尝试常规模式重新同步（2/2）..."
        & uv sync --project $EngineDir @UvExtras
        if ($LASTEXITCODE -eq 0) {
            $SyncOk = $true
        }
    }
}

if (-not $SyncOk) {
    Write-Host ""
    Write-Host "[错误] 组件下载或环境配置失败（全部可用通道均未成功）。"
    Write-Host "       请检查网络连接，或尝试加上 --cn-mirror 参数重试。"
    Finish-Setup -Code 1 -SkipPause $NoPause
}

# ============================================================
# [步骤 3/3] 环境自检 + 自动写入适配本机的默认 config.json
# ============================================================
Write-Host ""
Write-Host "[步骤 3/3] 正在检查制歌环境是否正常工作..."

if ($AudioExtra -eq "cuda") {
    & uv run --no-sync --project $EngineDir python -c "import torch; ok = torch.cuda.is_available(); print('PyTorch:', torch.__version__, '| GPU 加速可用:', ok, '| 显卡:', torch.cuda.get_device_name(0) if ok else '未检测到')"
} else {
    & uv run --no-sync --project $EngineDir python -c "import sys, scipy, numpy; print('Python:', sys.version.split()[0], '| 基础音频组件就绪')"
}

if ($LASTEXITCODE -ne 0) {
    Write-Host "[警告] 环境自检未通过，您可以回到软件查看诊断信息或重新运行本脚本。"
    Finish-Setup -Code 1 -SkipPause $NoPause
}

if ($AudioExtra -eq "directml") {
    Write-Host "[DirectML] 正在检查显卡 DirectML 加速支持..."
    & uv run --no-sync --project $EngineDir python -c "import sys, onnxruntime as ort; p = ort.get_available_providers(); print('onnxruntime', ort.__version__, p); sys.exit(0 if 'DmlExecutionProvider' in p else 3)"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "[错误] 未检测到 DirectML 加速模块，可能是普通 CPU 版本覆盖了 DirectML 版本。"
        Write-Host "       请尝试依次执行以下命令修复，或改用通用 CPU 档位（setup_env.bat cpu）："
        Write-Host "       uv pip uninstall --python `"$EngineDir\.venv\Scripts\python.exe`" onnxruntime"
        Write-Host "       uv pip install --python `"$EngineDir\.venv\Scripts\python.exe`" --reinstall onnxruntime-directml"
        Finish-Setup -Code 1 -SkipPause $NoPause
    }
    Write-Host "[DirectML] 提示：DirectML 模式需要将兼容的 Demucs ONNX 模型放入数据目录的 models\onnx\ 文件夹；"
    Write-Host "           如无该模型，建议改用通用 CPU 模式。"
}

if ($WithLlm) {
    Write-Host "[本地大模型] 正在检查 llama-cpp-python 显卡加速支持..."
    & uv run --no-sync --project $EngineDir python -c "import llama_cpp; print('llama-cpp-python', llama_cpp.__version__, '| GPU 加速支持:', llama_cpp.llama_supports_gpu_offload())"
    Write-Host "[本地大模型] 提示：更推荐使用 Ollama（无需编译、即装即用），可运行 setup_ollama.bat 一键配置。"
}

# 自动写入适配本机的默认 config.json（仅在不存在时写入，绝不覆盖已有配置）
if (-not [string]::IsNullOrWhiteSpace($DataDir)) {
    try {
        if (-not (Test-Path -LiteralPath $DataDir)) {
            New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
        }
        $ConfigPath = Join-Path $DataDir "config.json"
        if (-not (Test-Path -LiteralPath $ConfigPath)) {
            $AudioProfile = "lite_single"
            if ($AudioExtra -eq "cuda") {
                $AudioProfile = "local_cuda"
            } elseif ($AudioExtra -eq "cpu") {
                $AudioProfile = "local_cpu"
            } elseif ($AudioExtra -eq "directml") {
                $AudioProfile = "local_directml"
            }

            $defaultConfig = [ordered]@{
                audio_profile    = $AudioProfile
                analysis_profile = "cloud_llm"
                use_cn_mirror    = [bool]$CnMirror
            }
            $jsonText = $defaultConfig | ConvertTo-Json -Depth 4
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($ConfigPath, ($jsonText + "`r`n"), $utf8NoBom)
            Write-Host "[自动配置] 已根据本机硬件自动写入默认配置：$ConfigPath"
        } else {
            Write-Host "[配置保留] 检测到已有配置文件，已保留您原有的设置。"
        }
    } catch {
        Write-Host "[提示] 自动写入默认配置文件时出现异常（不影响已完成的环境安装）：$($_.Exception.Message)"
    }
}

Write-Host ""
Write-Host "============================================================"
Write-Host "  [安装完成] Utae 制歌环境已全部准备就绪！"
Write-Host "  您现在可以关闭本窗口，回到 Utae 软件中点击右上角「重新检测」即可开始制歌。"
Write-Host "============================================================"

Finish-Setup -Code 0 -SkipPause $NoPause
