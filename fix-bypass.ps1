<#
.SYNOPSIS
    将校园网门户地址 (58.240.51.118) 与私有网段追加到 Windows 系统代理绕过列表 (ProxyOverride)
.DESCRIPTION
    1. 仅操作 HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings\ProxyOverride
    2. 修改前自动备份到脚本同级 logs\ 目录
    3. 去重追加，已存在的条目不重复添加（保留原有顺序并将 <local> 置后）
    4. 通过 WinINet InternetSetOption (39 / 37) 立即通知系统刷新
    5. 支持 -Restore 参数从最早的备份（即第一次运行前的原始值；或用 -BackupFile 指定备份）恢复
    6. 兼容 Windows PowerShell 5.1，不做其他系统级改动，不删除任何文件或注册表项
#>

param(
    [switch]$Restore,
    [string]$BackupFile = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ==============================================================================
# 顶部配置块
# ==============================================================================
$BypassConfig = @{
    # 校园网门户主机/IP（v2 门户地址 58.240.51.118）
    PortalHost = '58.240.51.118'

    # 需要确保存在于 ProxyOverride 中的私有网段与本地地址（参考 Clash Verge Rev DEFAULT_BYPASS）
    PrivateAndLocalEntries = @(
        'localhost',
        '127.*',
        '10.*',
        '172.16.*', '172.17.*', '172.18.*', '172.19.*',
        '172.20.*', '172.21.*', '172.22.*', '172.23.*',
        '172.24.*', '172.25.*', '172.26.*', '172.27.*',
        '172.28.*', '172.29.*', '172.30.*', '172.31.*',
        '192.168.*',
        '*.local',
        '<local>'
    )
}

# ==============================================================================
# 日志与注册表路径初始化
# ==============================================================================
$ScriptDir = $PSScriptRoot
if ([string]::IsNullOrEmpty($ScriptDir)) {
    $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
$LogDir = Join-Path $ScriptDir 'logs'
if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}
$LogFile = Join-Path $LogDir ('fix-bypass-' + (Get-Date -Format 'yyyyMMdd') + '.log')
$RegInternetSettings = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'OK')][string]$Level = 'INFO'
    )
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$ts] [$Level] $Message"
    try {
        Add-Content -Path $LogFile -Value $line -Encoding UTF8
    } catch { }

    switch ($Level) {
        'INFO'  { Write-Host $line -ForegroundColor Cyan }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'OK'    { Write-Host $line -ForegroundColor Green }
    }
}

# ==============================================================================
# WinINet 通知 API（INTERNET_OPTION_SETTINGS_CHANGED = 39, REFRESH = 37）
# ==============================================================================
if (-not ([System.Management.Automation.PSTypeName]'WinINet.NativeMethods').Type) {
    Add-Type -Namespace 'WinINet' -Name 'NativeMethods' -MemberDefinition @'
        [DllImport("wininet.dll", SetLastError = true, CharSet = CharSet.Auto)]
        public static extern bool InternetSetOption(
            IntPtr hInternet,
            int dwOption,
            IntPtr lpBuffer,
            int dwBufferLength
        );
'@
}

function Invoke-WinINetRefresh {
    try {
        $ok1 = [WinINet.NativeMethods]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0)
        $ok2 = [WinINet.NativeMethods]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0)
        if ($ok1 -and $ok2) {
            Write-Log '已通知 WinINet 刷新系统代理配置 (39 / 37)。' 'OK'
        } else {
            Write-Log "WinINet 刷新返回异常 (SETTINGS_CHANGED=$ok1, REFRESH=$ok2)" 'WARN'
        }
    } catch {
        Write-Log ("WinINet 刷新调用失败（不影响已写入的注册表值，重开浏览器即可生效）: {0}" -f $_.Exception.Message) 'WARN'
    }
}

# ==============================================================================
# 恢复逻辑 (-Restore)
# ==============================================================================
if ($Restore) {
    $targetBackup = $BackupFile
    if ([string]::IsNullOrWhiteSpace($targetBackup)) {
        # 默认取最早的一份备份 = 第一次运行本脚本之前的原始值
        $earliest = Get-ChildItem -Path $LogDir -Filter 'proxy-override-backup-*.json' -ErrorAction SilentlyContinue |
            Sort-Object -Property Name |
            Select-Object -First 1
        if ($null -eq $earliest) {
            Write-Log "在 $LogDir 下未找到任何 ProxyOverride 备份文件，无法恢复。" 'ERROR'
            exit 1
        }
        $targetBackup = $earliest.FullName
    }

    if (-not (Test-Path -LiteralPath $targetBackup)) {
        Write-Log "指定的备份文件不存在: $targetBackup" 'ERROR'
        exit 1
    }

    Write-Log "正在从备份恢复 ProxyOverride: $targetBackup" 'INFO'
    $backupData = Get-Content -LiteralPath $targetBackup -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $backupData -or -not ($backupData.PSObject.Properties.Name -contains 'Existed')) {
        Write-Log "备份文件格式无效，缺少 Existed 字段: $targetBackup" 'ERROR'
        exit 1
    }

    if (-not (Test-Path -Path $RegInternetSettings)) {
        Write-Log "注册表路径不存在: $RegInternetSettings" 'ERROR'
        exit 1
    }

    if ($backupData.Existed -eq $true) {
        $origVal = ''
        if ($backupData.PSObject.Properties.Name -contains 'Value' -and $null -ne $backupData.Value) {
            $origVal = [string]$backupData.Value
        }
        Set-ItemProperty -Path $RegInternetSettings -Name 'ProxyOverride' -Value $origVal -Type String
        Write-Log "已恢复 ProxyOverride 为备份原值: $origVal" 'OK'
    } else {
        # 严格遵守「不删除任何注册表项」，原值不存在时置为空字符串
        Set-ItemProperty -Path $RegInternetSettings -Name 'ProxyOverride' -Value '' -Type String
        Write-Log '备份记录显示原 ProxyOverride 不存在；未执行删除操作，已将其置为空字符串。' 'WARN'
    }

    Invoke-WinINetRefresh
    exit 0
}

# ==============================================================================
# 追加逻辑（默认模式）
# ==============================================================================
if (-not (Test-Path -Path $RegInternetSettings)) {
    Write-Log "注册表路径不存在: $RegInternetSettings" 'ERROR'
    exit 1
}

$props = Get-ItemProperty -Path $RegInternetSettings -ErrorAction SilentlyContinue
$existed = $false
$currentRaw = ''
if ($null -ne $props -and ($props.PSObject.Properties.Name -contains 'ProxyOverride')) {
    $existed = $true
    if ($null -ne $props.ProxyOverride) {
        $currentRaw = [string]$props.ProxyOverride
    }
}

# 1. 解析并去重合并（保留原有条目顺序，将 <local> 置于末尾以符合 Windows 习惯）
$existingList = New-Object 'System.Collections.Generic.List[string]'
$seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
$hasLocalToken = $false

if (-not [string]::IsNullOrWhiteSpace($currentRaw)) {
    foreach ($part in ($currentRaw -split ';')) {
        $item = $part.Trim()
        if ([string]::IsNullOrEmpty($item)) { continue }
        if ($item -ieq '<local>') {
            $hasLocalToken = $true
            continue
        }
        if ($seen.Add($item)) {
            $existingList.Add($item)
        }
    }
}

$desiredList = New-Object 'System.Collections.Generic.List[string]'
if (-not [string]::IsNullOrWhiteSpace($BypassConfig.PortalHost)) {
    $desiredList.Add($BypassConfig.PortalHost.Trim())
}
foreach ($entry in $BypassConfig.PrivateAndLocalEntries) {
    if (-not [string]::IsNullOrWhiteSpace($entry)) {
        $desiredList.Add($entry.Trim())
    }
}

$addedItems = New-Object 'System.Collections.Generic.List[string]'
$wantLocalToken = $false
foreach ($target in $desiredList) {
    if ($target -ieq '<local>') {
        $wantLocalToken = $true
        continue
    }
    if ($seen.Add($target)) {
        $existingList.Add($target)
        $addedItems.Add($target)
    }
}

if ($hasLocalToken -or $wantLocalToken) {
    if (-not $hasLocalToken -and $wantLocalToken) {
        $addedItems.Add('<local>')
    }
    $existingList.Add('<local>')
}

if ($addedItems.Count -eq 0) {
    Write-Log '当前 ProxyOverride 已包含门户地址 58.240.51.118 与所有指定私有网段，无需修改。' 'OK'
    exit 0
}

# 2. 确认需要修改后，先备份原值再写入注册表
$backupSnapshot = [ordered]@{
    CapturedAt   = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK')
    RegistryPath = $RegInternetSettings
    PropertyName = 'ProxyOverride'
    Existed      = $existed
    Value        = $(if ($existed) { $currentRaw } else { $null })
}
$backupPath = Join-Path $LogDir ('proxy-override-backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json')
[System.IO.File]::WriteAllText($backupPath, ($backupSnapshot | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
Write-Log "已备份原 ProxyOverride 到: $backupPath" 'OK'

$newRaw = ($existingList.ToArray()) -join ';'
Set-ItemProperty -Path $RegInternetSettings -Name 'ProxyOverride' -Value $newRaw -Type String
Write-Log ("已追加 {0} 项到 ProxyOverride: {1}" -f $addedItems.Count, ($addedItems -join ', ')) 'OK'
Write-Log "更新后完整 ProxyOverride: $newRaw" 'INFO'

# 3. 通知 WinINet 刷新
Invoke-WinINetRefresh
exit 0
