#Requires -Version 5.1
<#
.SYNOPSIS
    AI CLI 局域网离线安装引导脚本（Windows）
.DESCRIPTION
    从局域网 HTTP 服务下载 manifest.json 和安装包，校验 SHA256 后安装，
    并验证 codex / claude 命令。全程不访问 GitHub 或任何外网地址。
    请在 PowerShell 中运行：
        powershell -NoProfile -ExecutionPolicy Bypass -File .\bootstrap.ps1
.NOTES
    本脚本支持 Windows x64 / ARM64；.exe 独立命令行程序会安装到
    %LOCALAPPDATA%\ai-cli\bin 并加入用户 PATH；.msi 使用 msiexec 静默安装。
#>

$ErrorActionPreference = "Stop"

# ==================== 可修改配置 ====================
# 局域网分发服务器的地址（Ubuntu 笔记本固定 IP + 8000 端口）
$Server = "http://192.168.10.104:8000"
# ====================================================

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
    # 某些旧终端不支持切换编码，忽略即可
}

function Write-Info([string]$Message) { Write-Host "[信息] $Message" -ForegroundColor Green }
function Write-Warn([string]$Message) { Write-Host "[警告] $Message" -ForegroundColor Yellow }
function Write-Err([string]$Message)  { Write-Host "[错误] $Message" -ForegroundColor Red }

function Stop-WithError([string]$Message) {
    Write-Err $Message
    exit 1
}

# ---------- 识别架构 ----------
$ArchRaw = $env:PROCESSOR_ARCHITECTURE
# 32 位 PowerShell 运行在 64 位系统上时，真实架构在 PROCESSOR_ARCHITEW6432
if ($env:PROCESSOR_ARCHITEW6432) { $ArchRaw = $env:PROCESSOR_ARCHITEW6432 }

switch ($ArchRaw.ToUpperInvariant()) {
    "AMD64" { $Arch = "x64" }
    "ARM64" { $Arch = "arm64" }
    default {
        Stop-WithError "不支持的 CPU 架构：$ArchRaw。本脚本仅支持 Windows x64 / ARM64。"
    }
}

$Platform = "windows"
Write-Info "目标平台：$Platform / $Arch"
Write-Info "分发服务器：$Server"

# ---------- 临时目录 ----------
$WorkDir = Join-Path $env:TEMP ("ai-cli-installer-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null

$InstallDir = Join-Path $env:LOCALAPPDATA "ai-cli\bin"
$Softwares = @("codex", "claude-code")
$Failures = 0

# ---------- 下载（强制不走系统代理，只访问局域网地址） ----------
function Get-RemoteFile([string]$RelativeUrl, [string]$Destination) {
    $Uri = "$Server/$RelativeUrl"
    $Dir = Split-Path -Parent $Destination
    if ($Dir) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }

    Write-Info "下载：$Uri"
    $Client = $null
    try {
        $Client = New-Object System.Net.WebClient
        $Client.Proxy = $null
        $Client.Headers.Add("User-Agent", "ai-cli-installer/1.0")
        $Client.DownloadFile($Uri, $Destination)
    } catch {
        throw "下载失败：$Uri`n$($_.Exception.Message)`n请检查：HTTP 服务是否启动、SERVER 地址是否正确、两台机器是否在同一局域网、防火墙是否放行 8000 端口。"
    } finally {
        if ($Client) { $Client.Dispose() }
    }

    if (-not (Test-Path -LiteralPath $Destination) -or (Get-Item -LiteralPath $Destination).Length -eq 0) {
        throw "下载到的文件为空：$Uri。服务器上的文件可能不完整，请重新同步。"
    }
}

function Get-SafeRelativePath([string]$Path) {
    $Normalized = $Path.Replace('\', '/').TrimStart('/')
    if ($Normalized -match '(^|/)\.\.(/|$)') {
        throw "清单中的 file 路径非法（包含 ..）：$Path"
    }
    return $Normalized
}

function Get-PackageEntry([string]$Software) {
    $Entry = $manifest.packages | Where-Object {
        $_.software -eq $Software -and $_.platform -eq $Platform -and $_.arch -eq $Arch
    } | Select-Object -First 1

    if (-not $Entry) {
        throw "清单中没有 $Software（$Platform/$Arch）的条目。请更新 GitHub 上的 manifest.json，然后重新运行 sync-packages.sh。"
    }

    foreach ($Field in @("software", "platform", "arch", "version", "file", "sha256", "source_url")) {
        if (-not $Entry.$Field) {
            throw "$Software 条目缺少字段：$Field"
        }
    }
    return $Entry
}

# ---------- PATH 处理 ----------
function Add-ToUserPath([string]$Directory) {
    $Directory = $Directory.TrimEnd('\')

    $UserPath = [Environment]::GetEnvironmentVariable("Path", "User")
    $Entries = @()
    if ($UserPath) { $Entries = $UserPath.Split(';') | Where-Object { $_ -ne "" } }

    $Already = $Entries | Where-Object { $_.TrimEnd('\') -ieq $Directory }
    if (-not $Already) {
        $NewPath = (($Entries + $Directory) -join ';')
        [Environment]::SetEnvironmentVariable("Path", $NewPath, "User")
    }

    $ProcessEntries = $env:Path.Split(';') | Where-Object { $_ -ne "" }
    $ProcessAlready = $ProcessEntries | Where-Object { $_.TrimEnd('\') -ieq $Directory }
    if (-not $ProcessAlready) {
        $env:Path = "$Directory;$env:Path"
    }
}

function Update-ProcessPath {
    $MachinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
    $UserPath = [Environment]::GetEnvironmentVariable("Path", "User")
    $env:Path = (@($MachinePath, $UserPath) | Where-Object { $_ }) -join ';'
}

# ---------- 安装 ----------
function Test-StandaloneCli([string]$Path) {
    $Name = [IO.Path]::GetFileNameWithoutExtension($Path).ToLowerInvariant()
    # 安装器通常带有 setup / installer 字样，不能当成独立命令行程序处理
    if ($Name -match 'setup|installer|install') { return $false }
    return ($Name -match '^(codex|claude)([._-]|$)')
}

function Install-Package([object]$Entry, [string]$FilePath) {
    $Extension = [IO.Path]::GetExtension($FilePath).ToLowerInvariant()

    switch ($Extension) {
        ".msi" {
            Write-Info "使用 msiexec 静默安装：$([IO.Path]::GetFileName($FilePath))"
            $Process = Start-Process -FilePath "msiexec.exe" `
                -ArgumentList @("/i", "`"$FilePath`"", "/qn", "/norestart") `
                -Wait -PassThru
            if ($Process.ExitCode -notin @(0, 3010)) {
                throw "MSI 安装失败，退出码：$($Process.ExitCode)。请以管理员身份重试，或查看系统事件日志。"
            }
            Write-Info "MSI 安装完成（退出码 $($Process.ExitCode)）。"
        }
        ".exe" {
            if (Test-StandaloneCli $FilePath) {
                # 独立命令行程序：复制到用户目录，避免修改系统目录
                New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
                $TargetName = if ($Entry.software -eq "claude-code") { "claude.exe" } else { "codex.exe" }
                $Target = Join-Path $InstallDir $TargetName

                Copy-Item -Path $FilePath -Destination $Target -Force
                Unblock-File -Path $Target
                Add-ToUserPath $InstallDir
                Write-Info "独立命令行程序已安装到：$Target（已解除文件锁定并加入用户 PATH）"
            } else {
                Write-Info "使用静默参数安装：$([IO.Path]::GetFileName($FilePath))"
                $Process = Start-Process -FilePath $FilePath `
                    -ArgumentList @("/S", "/norestart") `
                    -Wait -PassThru
                if ($Process.ExitCode -notin @(0, 3010)) {
                    throw "安装程序退出码：$($Process.ExitCode)。请查看安装程序日志；如果该安装器不支持 /S 参数，请把它换成官方独立命令行版本。"
                }
                Write-Info "安装程序完成（退出码 $($Process.ExitCode)）。"
            }
        }
        default {
            throw "不支持的安装包类型：$Extension（$FilePath）。本脚本支持 .exe / .msi。"
        }
    }
}

# ---------- 验证 ----------
function Invoke-VersionCheck([string]$Command) {
    $Found = Get-Command $Command -ErrorAction SilentlyContinue
    if (-not $Found) {
        Write-Err "安装后找不到命令：$Command"
        Write-Err "处理建议：关闭并重新打开终端；或检查 %LOCALAPPDATA%\ai-cli\bin 是否在用户 PATH 中。"
        return $false
    }

    Write-Info "验证：$Command --version"
    try {
        & $Command --version
        if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) {
            Write-Err "$Command --version 返回非零退出码：$LASTEXITCODE"
            return $false
        }
    } catch {
        Write-Err "$Command --version 执行失败：$($_.Exception.Message)"
        return $false
    }
    return $true
}

# ---------- 主流程 ----------
try {
    $ManifestPath = Join-Path $WorkDir "manifest.json"
    Get-RemoteFile "manifest.json" $ManifestPath

    try {
        $manifest = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Stop-WithError "manifest.json 不是合法 JSON：$($_.Exception.Message)"
    }

    if (-not $manifest.packages) {
        Stop-WithError "manifest.json 缺少 packages 数组。请确认清单来自 GitHub 权威副本。"
    }

    foreach ($Software in $Softwares) {
        try {
            $Entry = Get-PackageEntry $Software
            $Relative = Get-SafeRelativePath $Entry.file
            $LocalRelative = $Relative -replace '/', '\'
            $Destination = Join-Path $WorkDir $LocalRelative

            Get-RemoteFile $Relative $Destination

            Write-Info "校验 SHA256：$($Entry.file)"
            $ActualHash = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash.ToLowerInvariant()
            $ExpectedHash = $Entry.sha256.ToLowerInvariant()
            if ($ActualHash -ne $ExpectedHash) {
                Stop-WithError "SHA256 校验失败：$($Entry.file)`n  期望：$ExpectedHash`n  实际：$ActualHash`n请不要继续安装。重新运行 sync-packages.sh，并确认 GitHub 上的 manifest.json 使用官方校验值。"
            }
            Write-Info "SHA256 校验通过。"

            # 下载后先解除“来自网络”的锁定标记，再安装
            Unblock-File -Path $Destination

            Install-Package $Entry $Destination
            Write-Info "$Software $($Entry.version) 安装步骤完成。"
        } catch {
            Write-Err "[$Software] $($_.Exception.Message)"
            $Failures++
        }
    }

    Update-ProcessPath

    Write-Info "开始验证安装结果"
    if (-not (Invoke-VersionCheck "codex"))  { $Failures++ }
    if (-not (Invoke-VersionCheck "claude")) { $Failures++ }

    if ($Failures -ne 0) {
        Write-Err "安装未全部成功。请根据上方错误逐项处理；修复后可以重新运行本脚本。"
        exit 1
    }

    Write-Info "全部完成：codex 和 claude 均已安装并通过版本验证。"
    Write-Info "如果命令仍不可用，请关闭并重新打开终端，让新的用户 PATH 生效。"
} finally {
    Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
}
