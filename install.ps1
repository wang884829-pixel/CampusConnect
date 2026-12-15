<#
.SYNOPSIS
    CampusConnect 安装与卸载脚本
.DESCRIPTION
    默认安装模式：
    1. 将脚本与启动器复制到 %LOCALAPPDATA%\CampusConnect
    2. 生成（或复制）campus-connect.ico 图标文件
    3. 在桌面创建指向启动器 (campus-connect.bat) 的快捷方式，
       启动器通过 powershell -ExecutionPolicy Bypass 运行主脚本并显示进度窗口
    卸载模式（-Uninstall）：
    1. 提示并确认后，删除桌面快捷方式与 %LOCALAPPDATA%\CampusConnect 安装目录
    2. 明确提示安装目录内的凭据文件 (credential.xml) 及备份日志会一并被删除
    兼容 Windows PowerShell 5.1，不使用高风险系统级改动。
#>

param(
    # 卸载模式：删除桌面快捷方式与安装目录（含其中的凭据文件与日志）
    [switch]$Uninstall,
    # 配合 -Uninstall 跳过交互确认提示
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$SourceDir = $PSScriptRoot
if ([string]::IsNullOrEmpty($SourceDir)) {
    $SourceDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}

$InstallDir = Join-Path $env:LOCALAPPDATA 'CampusConnect'
$DesktopDir = [Environment]::GetFolderPath('Desktop')
$ShortcutName = 'CampusConnect.lnk'
$ShortcutPath = Join-Path $DesktopDir $ShortcutName
$CredentialFile = Join-Path $InstallDir 'credential.xml'
$IconFileName = 'campus-connect.ico'

function Write-Step {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'OK')][string]$Level = 'INFO'
    )
    switch ($Level) {
        'INFO'  { Write-Host "[INFO] $Message" -ForegroundColor Cyan }
        'WARN'  { Write-Host "[WARN] $Message" -ForegroundColor Yellow }
        'ERROR' { Write-Host "[ERROR] $Message" -ForegroundColor Red }
        'OK'    { Write-Host "[OK] $Message" -ForegroundColor Green }
    }
}

function New-CampusConnectIconFile {
    param([Parameter(Mandatory = $true)][string]$OutPath)
    # 使用 .NET System.Drawing 生成 48x48 PNG-in-ICO 图标，无需外部依赖
    Add-Type -AssemblyName System.Drawing
    $size = 48
    $bmp = New-Object System.Drawing.Bitmap($size, $size)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $ms = New-Object System.IO.MemoryStream
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear([System.Drawing.Color]::Transparent)

        # 绘制蓝绿色圆形背景
        $bgBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 0, 120, 212))
        $g.FillEllipse($bgBrush, 2, 2, 44, 44)
        $bgBrush.Dispose()

        # 绘制白色信号圆弧与圆点（象征校园网 Wi-Fi 连接）
        $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 3.2)
        $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
        $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
        $g.DrawArc($pen, 11, 13, 26, 26, 225, 90)
        $g.DrawArc($pen, 17, 19, 14, 14, 225, 90)
        $pen.Dispose()

        $dotBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
        $g.FillEllipse($dotBrush, 21, 29, 6, 6)
        $dotBrush.Dispose()

        $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        $pngBytes = $ms.ToArray()

        # 组装标准 22 字节 ICO 文件头 + PNG 数据（Windows Vista 及以上原生支持）
        $header = New-Object byte[] 22
        $header[0] = 0; $header[1] = 0    # Reserved
        $header[2] = 1; $header[3] = 0    # Type = 1 (Icon)
        $header[4] = 1; $header[5] = 0    # Count = 1
        $header[6] = [byte]$size          # Width
        $header[7] = [byte]$size          # Height
        $header[8] = 0                    # ColorCount
        $header[9] = 0                    # Reserved
        $header[10] = 1; $header[11] = 0  # Planes
        $header[12] = 32; $header[13] = 0 # BitCount = 32 bpp

        $lenBytes = [System.BitConverter]::GetBytes([uint32]$pngBytes.Length)
        [Array]::Copy($lenBytes, 0, $header, 14, 4)

        $offsetBytes = [System.BitConverter]::GetBytes([uint32]22)
        [Array]::Copy($offsetBytes, 0, $header, 18, 4)

        $allBytes = New-Object byte[] ($header.Length + $pngBytes.Length)
        [Array]::Copy($header, 0, $allBytes, 0, $header.Length)
        [Array]::Copy($pngBytes, 0, $allBytes, $header.Length, $pngBytes.Length)
        [System.IO.File]::WriteAllBytes($OutPath, $allBytes)
    } finally {
        $ms.Dispose()
        $g.Dispose()
        $bmp.Dispose()
    }
}

# ==============================================================================
# 卸载分支 (-Uninstall)
# ==============================================================================
if ($Uninstall) {
    Write-Step '========== 开始卸载 CampusConnect ==========' 'INFO'

    $hasShortcut = Test-Path -LiteralPath $ShortcutPath
    $hasInstallDir = Test-Path -LiteralPath $InstallDir
    $hasCred = Test-Path -LiteralPath $CredentialFile
    $hasLogs = Test-Path -LiteralPath (Join-Path $InstallDir 'logs')

    if (-not $hasShortcut -and -not $hasInstallDir) {
        Write-Step '未检测到桌面快捷方式或安装目录，无需卸载。' 'INFO'
        exit 0
    }

    Write-Step '卸载将删除以下项目：' 'WARN'
    if ($hasShortcut) { Write-Host "  - 桌面快捷方式: $ShortcutPath" }
    if ($hasInstallDir) { Write-Host "  - 安装目录: $InstallDir" }

    if ($hasCred) {
        Write-Step ("注意：凭据文件位于安装目录内 ({0})，卸载将会一并删除！" -f $CredentialFile) 'WARN'
    } else {
        Write-Step '提示：若曾保存过校园网凭据文件 (credential.xml) 或代理备份日志，均位于安装目录内，卸载会一并删除。' 'WARN'
    }
    if ($hasLogs) {
        Write-Step '提示：如当前需要恢复系统代理到原始状态，建议先取消卸载并运行 campus-connect.ps1 -Restore。' 'WARN'
    }

    if (-not $Force) {
        $confirm = Read-Host '确认继续卸载并删除以上内容吗？输入 Y 确认，其他输入取消'
        if ($confirm -notmatch '^(y|yes)$') {
            Write-Step '已取消卸载。' 'INFO'
            exit 0
        }
    }

    if ($hasShortcut) {
        Remove-Item -LiteralPath $ShortcutPath -Force
        Write-Step "已删除桌面快捷方式: $ShortcutPath" 'OK'
    }

    if ($hasInstallDir) {
        # 若当前工作目录恰好在安装目录内，先切换到 TEMP，避免目录被占用导致删除失败
        $curLoc = (Get-Location).ProviderPath
        $normCur = [System.IO.Path]::GetFullPath($curLoc).TrimEnd('\')
        $normInst = [System.IO.Path]::GetFullPath($InstallDir).TrimEnd('\')
        if ($normCur -ieq $normInst -or $normCur.StartsWith($normInst + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            Set-Location -Path $env:TEMP
        }

        Remove-Item -LiteralPath $InstallDir -Recurse -Force
        Write-Step "已删除安装目录（含其中凭据文件与日志）: $InstallDir" 'OK'
    }

    Write-Step '========== CampusConnect 卸载完成 ==========' 'OK'
    exit 0
}

# ==============================================================================
# 安装分支（默认）
# ==============================================================================
Write-Step '========== 开始安装 CampusConnect ==========' 'INFO'

$requiredFiles = @('campus-connect.ps1', 'campus-connect.bat', 'fix-bypass.ps1', 'install.ps1', $IconFileName)
$optionalFiles = @('install.bat', 'uninstall.bat', 'README.md')

foreach ($rf in $requiredFiles) {
    $srcPath = Join-Path $SourceDir $rf
    if (-not (Test-Path -LiteralPath $srcPath -PathType Leaf)) {
        Write-Step "缺少必需文件: $srcPath，无法完成安装。" 'ERROR'
        exit 1
    }
}

if (-not (Test-Path -LiteralPath $InstallDir)) {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    Write-Step "已创建安装目录: $InstallDir" 'OK'
}

$normSource = [System.IO.Path]::GetFullPath($SourceDir).TrimEnd('\')
$normTarget = [System.IO.Path]::GetFullPath($InstallDir).TrimEnd('\')
$sameDir = ($normSource -ieq $normTarget)

if (-not $sameDir) {
    foreach ($f in ($requiredFiles + $optionalFiles)) {
        $src = Join-Path $SourceDir $f
        if (Test-Path -LiteralPath $src -PathType Leaf) {
            $dst = Join-Path $InstallDir $f
            Copy-Item -LiteralPath $src -Destination $dst -Force
            Write-Step "已复制: $f -> $dst" 'INFO'
        }
    }
} else {
    Write-Step '当前已在安装目录中运行，跳过文件自复制。' 'INFO'
}

# 确保图标文件存在
$installedIcon = Join-Path $InstallDir $IconFileName
$iconLocation = "$installedIcon,0"
if (-not (Test-Path -LiteralPath $installedIcon -PathType Leaf)) {
    try {
        New-CampusConnectIconFile -OutPath $installedIcon
        Write-Step "已生成快捷方式图标: $installedIcon" 'OK'
    } catch {
        Write-Step ("生成图标文件失败，将回退使用系统网络图标: {0}" -f $_.Exception.Message) 'WARN'
        $iconLocation = "$env:SystemRoot\System32\shell32.dll,14"
    }
} else {
    Write-Step "使用现有图标文件: $installedIcon" 'INFO'
}

# 在桌面创建快捷方式（指向启动器 campus-connect.bat，由其调用 powershell -ExecutionPolicy Bypass 并显示进度窗口）
$installedLauncher = Join-Path $InstallDir 'campus-connect.bat'
$wsh = $null
try {
    $wsh = New-Object -ComObject WScript.Shell
    $sc = $wsh.CreateShortcut($ShortcutPath)
    $sc.TargetPath = $installedLauncher
    $sc.WorkingDirectory = $InstallDir
    $sc.WindowStyle = 1
    $sc.IconLocation = $iconLocation
    $sc.Description = 'CampusConnect 校园网一键连接与 Clash Verge Rev 启动器'
    $sc.Save()
    Write-Step "已在桌面创建快捷方式: $ShortcutPath" 'OK'
} finally {
    if ($null -ne $wsh) {
        try { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($wsh) } catch { }
    }
}

Write-Step '========== 安装完成 ==========' 'OK'
Write-Step "安装目录: $InstallDir" 'INFO'
Write-Step "桌面快捷方式: $ShortcutPath" 'INFO'
Write-Step '提示：如需把校园网门户 (58.240.51.118) 与私有网段加入系统代理绕过列表，可按需运行 install 目录下的 fix-bypass.ps1。' 'INFO'
exit 0
