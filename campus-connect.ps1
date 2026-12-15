<#
.SYNOPSIS
    校园网断网一键恢复、系统代理恢复与 Clash Verge Rev TUN 自动开启脚本（v2）
.DESCRIPTION
    适用于：开机或休眠唤醒后，因 Windows 系统代理残留导致无法打开校园网认证门户的场景。
    主要特性（v2）：
    1. 动态解析 Clash Verge Rev 开始菜单快捷方式（.lnk）定位真实可执行文件，失败时回退常见路径。
    2. 动态探测校园网认证门户 URL（3xx Location / 正文跳转 / 活动网卡 IPv4 拼接 / 兜底 URL）。
    3. 支持通过 DPAPI（Export-Clixml）在本机安全保存校园网凭据，支持 -SetCredential / -ForgetCredential。
       因 58.240.51.118 暂无已核实的自动登录接口，未联网时打开门户页由用户手动登录，预留 AutoLoginEnabled 开关。
    4. 认证成功后：启动 Clash -> 自动读取 Clash Verge Rev 配置并尝试开启 TUN -> 恢复系统代理。
       （注：先启动 Clash 再恢复系统代理，可避免 Clash 尚未监听端口时系统代理指向空端口；
         即使 Clash 启动失败，仍会按用户意愿恢复系统代理并给出提示。）
    5. 解决「上次中途失败导致 ProxyEnable=0」的恢复难题：通过 desired-proxy.json 与历史 ProxyEnable=1 备份兜底。
    6. 严格兼容 Windows PowerShell 5.1，仅修改 HKCU Internet Settings 注册表，不删除任何注册表项。
#>

param(
    # 从备份恢复系统代理设置（默认使用 logs 中最早的一份 proxy-backup-*.json）
    [switch]$Restore,
    # 配合 -Restore 指定某份备份文件
    [string]$BackupFile = '',
    # 弹窗输入并加密保存校园网账号密码到 %LOCALAPPDATA%\CampusConnect\credential.xml
    [switch]$SetCredential,
    # 清除本机已保存的校园网凭据文件（需主动传入此参数才会删除）
    [switch]$ForgetCredential,
    # 内部使用：由非提升实例通过 explorer.exe 间接启动时带上，防止反复自我提升
    [switch]$ElevatedLaunch
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ==============================================================================
# 顶部配置块
# ==============================================================================
$Config = @{
    # 校园网门户主机与 URL 模板（v2 门户地址 58.240.51.118）
    PortalHost                      = '58.240.51.118'
    PortalUrlTemplate               = 'http://58.240.51.118/?wlanuserip={0}&basname=&ssid=school'
    FallbackPortalUrl               = 'http://58.240.51.118/?wlanuserip=YOUR_CAMPUS_IP&basname=&ssid=school'

    # 直连连通性与门户劫持探测 URL（禁用代理直连、禁止自动跳转）
    DirectCheckUrl                  = 'http://www.msftconnecttest.com/connecttest.txt'
    DirectCheckExpectedStatus       = 200
    DirectCheckExpectedBody         = 'Microsoft Connect Test'
    PortalProbeRedirectUrl          = 'http://www.msftconnecttest.com/redirect'

    # 经 TUN 连通性校验 URL（预期返回 204）
    TunCheckUrl                     = 'http://www.gstatic.com/generate_204'
    TunCheckExpectedStatus          = 204
    TunCheckExpectedBody            = ''

    # Clash Verge Rev 路径发现配置（ClashExePath 留空表示优先从开始菜单 .lnk 自动解析）
    ClashExePath                    = ''
    ClashStartMenuSubDir            = 'Microsoft\Windows\Start Menu\Programs\Clash Verge'
    ClashFallbackPaths              = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Clash Verge\clash-verge.exe'),
        (Join-Path $env:LOCALAPPDATA 'Clash Verge\clash-verge.exe'),
        (Join-Path $env:ProgramFiles 'Clash Verge\clash-verge.exe'),
        'C:\Program Files\Clash Verge\clash-verge.exe',
        'C:\Program Files (x86)\Clash Verge\clash-verge.exe'
    )
    ClashProcessNames               = @('clash-verge', 'Clash Verge')
    ClashStartupWaitSeconds         = 12

    # 认证完成后是否恢复系统代理（v2 按主人要求默认 $true）
    # 说明：实际执行顺序调整为「认证成功 -> 启动 Clash -> 开 TUN -> 恢复系统代理」，
    # 避免 Clash 尚未监听本地代理端口时提前打开系统代理导致短时断网；若 Clash 启动失败，仍会恢复系统代理。
    RestoreSystemProxy              = $true

    # Clash Verge Rev 应用数据目录（用于自动读取 clash-verge.yaml / config.yaml / verge.yaml）
    ClashVergeAppId                 = 'io.github.clash-verge-rev.clash-verge-rev'
    DefaultExternalControllerUrl    = 'http://127.0.0.1:9097'
    DefaultExternalControllerSecret = 'set-your-secret'

    # 校园网凭据与自动登录开关
    # 说明：当前未核实 58.240.51.118 的门户提交接口，禁止实现猜测接口；
    # 故 AutoLoginEnabled 保持 $false，仅保留 DPAPI 凭据保存能力供后续接入。
    # 首次运行是否弹窗保存凭据。当前版本不会自动提交登录，默认 $false，避免首跑多弹一个暂时用不到的窗口；
    # 需要保存时可随时运行 campus-connect.bat -SetCredential
    PromptCredentialOnFirstRun      = $false
    AutoLoginEnabled                = $false

    # 轮询与重试超时参数
    AuthPollIntervalSeconds         = 3
    AuthTimeoutSeconds              = 180
    HttpTimeoutMs                   = 5000
    TunEnableMaxRetries             = 3
    TunRetryIntervalSeconds         = 2
    TunSettleSeconds                = 2

    # mihomo 创建的 TUN 虚拟网卡名称（留空 '' 则跳过网卡检查）
    TunAdapterName                  = 'Meta'
    TunAdapterCheckWaitSeconds      = 8

    # ---- v3：管理员权限（TUN 需要）----
    # 用户反馈：打开 TUN 需要以管理员身份运行 Clash Verge Rev。
    # ElevateMode 取值：
    #   'ClashOnly'（默认）：CampusConnect 本身保持普通权限；只有在 Clash Verge Rev 尚未运行时，
    #                      才用管理员身份启动它（弹一次 UAC）。浏览器、注册表、配置文件都在普通权限的登录用户下操作。
    #   'Self'           ：CampusConnect 启动时若不是管理员，就通过 explorer.exe 以管理员身份重新启动自己
    #                      （弹一次 UAC），之后启动的 Clash 继承管理员权限。
    #   'None'           ：不做任何提升（例如已安装 Clash Verge Rev「服务模式」，TUN 不需要管理员）。
    ElevateMode                     = 'ClashOnly'
    # ClashOnly 模式下，如果 Clash 已经在运行但不是管理员，是否结束它并以管理员身份重新启动。
    # 结束进程属于强制操作，默认 $false，只提示用户手动退出 Clash 后再运行本脚本。
    RestartClashIfNotElevated       = $false
}

# ==============================================================================
# 路径与日志初始化
# ==============================================================================
$ScriptDir = $PSScriptRoot
if ([string]::IsNullOrEmpty($ScriptDir)) {
    $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
$LogDir = Join-Path $ScriptDir 'logs'
if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}
$LogFile = Join-Path $LogDir ('campus-connect-' + (Get-Date -Format 'yyyyMMdd') + '.log')
$DesiredProxyFile = Join-Path $LogDir 'desired-proxy.json'

# 凭据文件统一存放在 %LOCALAPPDATA%\CampusConnect\credential.xml（DPAPI 加密，仅当前用户可解密）
$AppDataLocalDir = Join-Path $env:LOCALAPPDATA 'CampusConnect'
$CredentialFile = Join-Path $AppDataLocalDir 'credential.xml'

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
    } catch {
        # 日志写入失败时不中断主流程
    }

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
        $INTERNET_OPTION_SETTINGS_CHANGED = 39
        $INTERNET_OPTION_REFRESH = 37

        $ok1 = [WinINet.NativeMethods]::InternetSetOption([IntPtr]::Zero, $INTERNET_OPTION_SETTINGS_CHANGED, [IntPtr]::Zero, 0)
        $ok2 = [WinINet.NativeMethods]::InternetSetOption([IntPtr]::Zero, $INTERNET_OPTION_REFRESH, [IntPtr]::Zero, 0)

        if (-not ($ok1 -and $ok2)) {
            Write-Log "WinINet 刷新返回异常 (SETTINGS_CHANGED=$ok1, REFRESH=$ok2)" 'WARN'
        } else {
            Write-Log '已通知 WinINet 刷新系统代理设置 (39 / 37)。' 'INFO'
        }
    } catch {
        Write-Log ("WinINet 刷新调用失败（不影响已写入的注册表值，重开浏览器即可生效）: {0}" -f $_.Exception.Message) 'WARN'
    }
}

# ==============================================================================
# 校园网凭据管理（DPAPI Export-Clixml，严禁将账号密码写入日志）
# ==============================================================================
function Save-CampusCredentialInteractive {
    param(
        [string]$PromptMessage = '请输入校园网账号与密码（将通过 Windows DPAPI 加密保存于本机，留空或取消可跳过）'
    )
    if (-not (Test-Path -LiteralPath $AppDataLocalDir)) {
        New-Item -ItemType Directory -Path $AppDataLocalDir -Force | Out-Null
    }
    try {
        # 使用 Get-Credential 弹窗获取凭据；按取消时会返回 $null 或抛出中断异常
        $cred = Get-Credential -Message $PromptMessage
        if ($null -eq $cred -or [string]::IsNullOrWhiteSpace($cred.UserName)) {
            Write-Log '未输入有效凭据或已取消凭据保存。' 'INFO'
            return $false
        }
        $cred | Export-Clixml -Path $CredentialFile
        Write-Log "校园网凭据已通过 Windows DPAPI 加密保存至: $CredentialFile" 'OK'
        return $true
    } catch [System.Management.Automation.PipelineStoppedException] {
        Write-Log '用户已取消凭据输入。' 'INFO'
        return $false
    } catch [System.OperationCanceledException] {
        Write-Log '用户已取消凭据输入。' 'INFO'
        return $false
    } catch {
        Write-Log ("保存凭据失败或已取消: {0}" -f $_.Exception.Message) 'WARN'
        return $false
    }
}

function Invoke-ForgetCredentialMode {
    if (Test-Path -LiteralPath $CredentialFile) {
        Remove-Item -LiteralPath $CredentialFile -Force
        Write-Log "已删除本机保存的校园网凭据文件: $CredentialFile" 'OK'
    } else {
        Write-Log "未找到凭据文件 ($CredentialFile)，无需清除。" 'INFO'
    }
    exit 0
}

# ==============================================================================
# 代理注册表读取、备份与智能恢复（仅操作 HKCU Internet Settings，不删除键值）
# ==============================================================================
function Write-Utf8NoBomText {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

function Test-SnapshotHasProxyEnabled {
    param($Snapshot)
    if ($null -eq $Snapshot) { return $false }
    $values = $null
    if ($Snapshot -is [System.Collections.IDictionary]) {
        if ($Snapshot.Contains('Values')) { $values = $Snapshot['Values'] }
    } elseif ($Snapshot.PSObject.Properties.Name -contains 'Values') {
        $values = $Snapshot.Values
    }
    if ($null -eq $values) { return $false }

    $entry = $null
    if ($values -is [System.Collections.IDictionary]) {
        if ($values.Contains('ProxyEnable')) { $entry = $values['ProxyEnable'] }
    } elseif ($values.PSObject.Properties.Name -contains 'ProxyEnable') {
        $entry = $values.ProxyEnable
    }
    if ($null -eq $entry) { return $false }

    $existed = $false
    $val = 0
    if ($entry -is [System.Collections.IDictionary]) {
        $existed = ($entry['Existed'] -eq $true)
        if ($existed -and $null -ne $entry['Value']) { $val = [int]$entry['Value'] }
    } else {
        $existed = ($entry.Existed -eq $true)
        if ($existed -and $null -ne $entry.Value) { $val = [int]$entry.Value }
    }
    return ($existed -and $val -eq 1)
}

function Get-ProxyBackupSnapshot {
    $keys = @('ProxyEnable', 'ProxyServer', 'ProxyOverride', 'AutoConfigURL')
    $snapshot = [ordered]@{
        CapturedAt   = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK')
        RegistryPath = $RegInternetSettings
        Values       = [ordered]@{}
    }

    $props = $null
    if (Test-Path -Path $RegInternetSettings) {
        $props = Get-ItemProperty -Path $RegInternetSettings -ErrorAction SilentlyContinue
    }

    foreach ($k in $keys) {
        if ($null -ne $props -and ($props.PSObject.Properties.Name -contains $k)) {
            $snapshot.Values[$k] = [ordered]@{
                Existed = $true
                Value   = $props.$k
            }
        } else {
            $snapshot.Values[$k] = [ordered]@{
                Existed = $false
                Value   = $null
            }
        }
    }
    return $snapshot
}

function Save-ProxyBackup {
    $snapshot = Get-ProxyBackupSnapshot
    $backupPath = Join-Path $LogDir ('proxy-backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json')
    $json = $snapshot | ConvertTo-Json -Depth 5
    Write-Utf8NoBomText -Path $backupPath -Content $json
    Write-Log "已备份当前系统代理设置到: $backupPath" 'OK'

    # 仅当当前系统代理处于开启状态（ProxyEnable=1）时，刷新用户的期望代理状态 desired-proxy.json；
    # 若上次运行异常中断导致开机时 ProxyEnable 停留在 0，则保留之前有效的 desired-proxy.json 不被覆盖。
    if (Test-SnapshotHasProxyEnabled -Snapshot $snapshot) {
        Write-Utf8NoBomText -Path $DesiredProxyFile -Content $json
        Write-Log "已更新期望系统代理记录: $DesiredProxyFile (ProxyEnable=1)" 'INFO'
    } else {
        Write-Log '检测到当前备份中 ProxyEnable 不为 1，不覆盖历史期望状态 desired-proxy.json。' 'INFO'
    }

    return @{
        Path     = $backupPath
        Snapshot = $snapshot
    }
}

function Disable-SystemProxy {
    if (-not (Test-Path -Path $RegInternetSettings)) {
        Write-Log "注册表路径不存在: $RegInternetSettings" 'ERROR'
        return $false
    }
    Set-ItemProperty -Path $RegInternetSettings -Name 'ProxyEnable' -Value 0 -Type DWord
    Write-Log '已将 HKCU Internet Settings\ProxyEnable 设为 0（临时关闭系统代理以便直连门户）。' 'OK'
    Invoke-WinINetRefresh
    return $true
}

function Restore-SystemProxyFromSnapshot {
    param(
        [Parameter(Mandatory = $true)]$Snapshot,
        [string]$SourceDesc = '备份'
    )
    if (-not (Test-Path -Path $RegInternetSettings)) {
        Write-Log "注册表路径不存在，无法恢复代理: $RegInternetSettings" 'ERROR'
        return $false
    }

    $values = $null
    if ($Snapshot -is [System.Collections.IDictionary]) {
        $values = $Snapshot['Values']
    } elseif ($Snapshot.PSObject.Properties.Name -contains 'Values') {
        $values = $Snapshot.Values
    }
    if ($null -eq $values) {
        Write-Log '代理快照缺少 Values 字段，无法恢复。' 'ERROR'
        return $false
    }

    # 仅恢复备份时原本存在的项，不删除任何注册表项
    foreach ($k in @('ProxyEnable', 'ProxyServer', 'ProxyOverride', 'AutoConfigURL')) {
        $entry = $null
        if ($values -is [System.Collections.IDictionary]) {
            if ($values.Contains($k)) { $entry = $values[$k] }
        } elseif ($values.PSObject.Properties.Name -contains $k) {
            $entry = $values.$k
        }
        if ($null -eq $entry) { continue }

        $existed = $false
        $val = $null
        if ($entry -is [System.Collections.IDictionary]) {
            $existed = ($entry['Existed'] -eq $true)
            $val = $entry['Value']
        } else {
            $existed = ($entry.Existed -eq $true)
            $val = $entry.Value
        }

        if ($existed) {
            if ($k -eq 'ProxyEnable') {
                Set-ItemProperty -Path $RegInternetSettings -Name $k -Value ([int]$val) -Type DWord
            } else {
                Set-ItemProperty -Path $RegInternetSettings -Name $k -Value ([string]$val) -Type String
            }
        }
    }

    Invoke-WinINetRefresh
    Write-Log ("已从{0}恢复系统代理设置。" -f $SourceDesc) 'OK'
    return $true
}

function Resolve-EffectiveRestoreTarget {
    param($CurrentBackupSnapshot)

    # 1. 如果本次运行前系统代理本来就是开启的（ProxyEnable=1），直接用本次快照恢复
    if (Test-SnapshotHasProxyEnabled -Snapshot $CurrentBackupSnapshot) {
        return @{
            Snapshot   = $CurrentBackupSnapshot
            SourceDesc = '本次运行前快照 (ProxyEnable=1)'
        }
    }

    # 2. 若本次备份中 ProxyEnable=0（可能是上次运行中途失败遗留），优先读取 desired-proxy.json
    if (Test-Path -LiteralPath $DesiredProxyFile) {
        try {
            $desiredObj = Get-Content -LiteralPath $DesiredProxyFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if (Test-SnapshotHasProxyEnabled -Snapshot $desiredObj) {
                return @{
                    Snapshot   = $desiredObj
                    SourceDesc = "期望代理记录 ($DesiredProxyFile)"
                }
            }
        } catch {
            Write-Log ("读取 desired-proxy.json 失败，将继续查找历史备份: {0}" -f $_.Exception.Message) 'WARN'
        }
    }

    # 3. 回退搜索 logs 中最近一份 ProxyEnable=1 的 proxy-backup-*.json
    $backups = @(Get-ChildItem -Path $LogDir -Filter 'proxy-backup-*.json' -ErrorAction SilentlyContinue |
        Sort-Object -Property Name -Descending)
    foreach ($bf in $backups) {
        try {
            $obj = Get-Content -LiteralPath $bf.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if (Test-SnapshotHasProxyEnabled -Snapshot $obj) {
                return @{
                    Snapshot   = $obj
                    SourceDesc = "最近一次 ProxyEnable=1 的历史备份 ($($bf.Name))"
                }
            }
        } catch {
            continue
        }
    }

    # 4. 如果历史上从未记录过 ProxyEnable=1，则按本次快照恢复，并提示原因
    Write-Log '未找到 desired-proxy.json 或 ProxyEnable=1 的历史备份，将按本次快照恢复（ProxyEnable=0）。如需后续自动开启系统代理，请先在 Windows 或 Clash 中启用一次系统代理后再运行本脚本。' 'WARN'
    return @{
        Snapshot   = $CurrentBackupSnapshot
        SourceDesc = '本次运行前快照'
    }
}

function Restore-SystemProxyAfterAuth {
    param(
        $CurrentBackupSnapshot,
        [switch]$ClashFailed
    )
    if ($Config.RestoreSystemProxy -ne $true) {
        Write-Log 'RestoreSystemProxy 为 $false，系统代理保持关闭。' 'INFO'
        return
    }

    $target = Resolve-EffectiveRestoreTarget -CurrentBackupSnapshot $CurrentBackupSnapshot
    $ok = Restore-SystemProxyFromSnapshot -Snapshot $target.Snapshot -SourceDesc $target.SourceDesc
    if ($ClashFailed) {
        if ($ok) {
            Write-Log '提示：Clash 启动未成功，但已按您的设置恢复系统代理；如浏览器无法联网，请手动启动 Clash Verge Rev 或暂时关闭系统代理。' 'WARN'
        } else {
            Write-Log '提示：Clash 启动未成功，且系统代理恢复失败，请检查注册表或运行 -Restore。' 'ERROR'
        }
    }
}

function Invoke-RestoreMode {
    $target = $BackupFile
    if ([string]::IsNullOrWhiteSpace($target)) {
        # 默认取最早的一份备份 = 第一次运行脚本前的原始状态
        $first = Get-ChildItem -Path $LogDir -Filter 'proxy-backup-*.json' -ErrorAction SilentlyContinue |
            Sort-Object -Property Name | Select-Object -First 1
        if ($null -eq $first) {
            Write-Log "在 $LogDir 下没有找到 proxy-backup-*.json，无法恢复。" 'ERROR'
            exit 1
        }
        $target = $first.FullName
    }
    if (-not (Test-Path -LiteralPath $target)) {
        Write-Log "备份文件不存在: $target" 'ERROR'
        exit 1
    }
    try {
        $data = Get-Content -LiteralPath $target -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Log ("读取备份失败: {0}" -f $_.Exception.Message) 'ERROR'
        exit 1
    }
    if ($null -eq $data -or -not ($data.PSObject.Properties.Name -contains 'Values')) {
        Write-Log "备份文件格式无效: $target" 'ERROR'
        exit 1
    }

    Write-Log "正在从备份恢复系统代理设置: $target" 'INFO'
    foreach ($k in @('ProxyEnable', 'ProxyServer', 'ProxyOverride', 'AutoConfigURL')) {
        if (-not ($data.Values.PSObject.Properties.Name -contains $k)) { continue }
        $entry = $data.Values.$k
        if ($entry.Existed -eq $true) {
            if ($k -eq 'ProxyEnable') {
                Set-ItemProperty -Path $RegInternetSettings -Name $k -Value ([int]$entry.Value) -Type DWord
            } else {
                Set-ItemProperty -Path $RegInternetSettings -Name $k -Value ([string]$entry.Value) -Type String
            }
            Write-Log ("已恢复 {0} = {1}" -f $k, $entry.Value) 'OK'
        } else {
            Write-Log ("备份中 {0} 原本不存在，按「不删除」原则未改动当前值，请自行确认。" -f $k) 'WARN'
        }
    }
    Invoke-WinINetRefresh
    Write-Log '恢复完成。若 Clash Verge Rev 正在运行且开启了系统代理守卫，它可能会再次改写这些值。' 'INFO'
    exit 0
}

# ==============================================================================
# HTTP 直连请求与连通性检测（强制 Proxy = $null，禁止自动重定向）
# ==============================================================================
function Read-HttpResponseText {
    param([System.Net.HttpWebResponse]$WebResponse)
    if ($null -eq $WebResponse) { return '' }
    $stream = $WebResponse.GetResponseStream()
    if ($null -eq $stream) { return '' }

    $encoding = [System.Text.Encoding]::UTF8
    if (-not [string]::IsNullOrWhiteSpace($WebResponse.CharacterSet)) {
        try {
            $encoding = [System.Text.Encoding]::GetEncoding($WebResponse.CharacterSet)
        } catch {
            $encoding = [System.Text.Encoding]::UTF8
        }
    }
    $reader = $null
    try {
        $reader = New-Object System.IO.StreamReader($stream, $encoding)
        return $reader.ReadToEnd()
    } finally {
        if ($null -ne $reader) { $reader.Dispose() }
    }
}

function Invoke-DirectHttpRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [int]$TimeoutMs = 5000
    )
    $response = $null
    try {
        [System.Net.HttpWebRequest]$req = [System.Net.WebRequest]::Create($Url)
        $req.Method = 'GET'
        # 关键：Proxy = $null 强制不走系统代理，防止未认证时被旧代理拦截
        $req.Proxy = $null
        # 关键：禁止自动跟随 302/301，以便捕获校园网门户的 Location 头
        $req.AllowAutoRedirect = $false
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.UserAgent = 'CampusConnectCheck/2.0'

        $response = [System.Net.HttpWebResponse]$req.GetResponse()
        $statusCode = [int]$response.StatusCode
        $location = [string]$response.Headers['Location']
        $body = Read-HttpResponseText -WebResponse $response

        return @{
            Reachable  = $true
            StatusCode = $statusCode
            Location   = $location
            Body       = $body
            Error      = ''
        }
    } catch [System.Net.WebException] {
        $resp = $_.Exception.Response
        if ($resp -is [System.Net.HttpWebResponse]) {
            try {
                $code = [int]$resp.StatusCode
                $loc = [string]$resp.Headers['Location']
                $errBody = ''
                try { $errBody = Read-HttpResponseText -WebResponse $resp } catch { }
                return @{
                    Reachable  = $true
                    StatusCode = $code
                    Location   = $loc
                    Body       = $errBody
                    Error      = $_.Exception.Message
                }
            } finally {
                $resp.Close()
            }
        }
        return @{
            Reachable  = $false
            StatusCode = 0
            Location   = ''
            Body       = ''
            Error      = $_.Exception.Message
        }
    } catch {
        return @{
            Reachable  = $false
            StatusCode = 0
            Location   = ''
            Body       = ''
            Error      = $_.Exception.Message
        }
    } finally {
        if ($null -ne $response) { $response.Close() }
    }
}

function Invoke-DirectHttpCheck {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][int]$ExpectedStatus,
        [string]$ExpectedBody = '',
        [int]$TimeoutMs = 5000
    )
    $res = Invoke-DirectHttpRequest -Url $Url -TimeoutMs $TimeoutMs
    if (-not $res.Reachable) {
        return @{
            Success = $false
            Reason  = $res.Error
            Raw     = $res
        }
    }
    if ($res.StatusCode -ne $ExpectedStatus) {
        return @{
            Success = $false
            Reason  = "状态码不匹配: 实际 $($res.StatusCode)，期望 $ExpectedStatus"
            Raw     = $res
        }
    }
    if (-not [string]::IsNullOrEmpty($ExpectedBody)) {
        if ($res.Body.Trim() -ne $ExpectedBody.Trim()) {
            return @{
                Success = $false
                Reason  = '响应正文不匹配（疑似被门户认证页劫持）'
                Raw     = $res
            }
        }
    }
    return @{
        Success = $true
        Reason  = "HTTP $($res.StatusCode) 校验通过"
        Raw     = $res
    }
}

# ==============================================================================
# 动态门户地址发现（3xx Location -> 正文 JS/Meta -> 活动网卡 IPv4 -> 兜底 URL）
# ==============================================================================
function Test-IsPortalCandidateUrl {
    param([string]$CandidateUrl)
    if ([string]::IsNullOrWhiteSpace($CandidateUrl)) { return $false }
    try {
        $uri = [System.Uri]$CandidateUrl
        if ($uri.Scheme -ne 'http' -and $uri.Scheme -ne 'https') { return $false }
        # 只接受指向门户主机 58.240.51.118 的地址，避免把其它跳转误当成门户
        return ($uri.Host -eq $Config.PortalHost)
    } catch {
        return $false
    }
}

function Resolve-AbsoluteUrl {
    param(
        [string]$BaseUrl,
        [string]$TargetUrl
    )
    if ([string]::IsNullOrWhiteSpace($TargetUrl)) { return '' }
    $trimmed = $TargetUrl.Trim()
    try {
        $baseUri = [System.Uri]$BaseUrl
        $absUri = New-Object System.Uri($baseUri, $trimmed)
        return $absUri.AbsoluteUri
    } catch {
        return $trimmed
    }
}

function Find-PortalUrlInBody {
    param(
        [string]$Body,
        [string]$BaseUrl
    )
    if ([string]::IsNullOrWhiteSpace($Body)) { return '' }

    # 1. 优先匹配显式包含门户主机或 wlanuserip= 的 URL
    $escapedHost = [regex]::Escape($Config.PortalHost)
    $directPattern = "https?://[^\s'""<>``]+(?:$escapedHost|wlanuserip=)[^\s'""<>``]*"
    $mDirect = [regex]::Match($Body, $directPattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($mDirect.Success) {
        $u = $mDirect.Value -replace '&amp;', '&'
        if (Test-IsPortalCandidateUrl -CandidateUrl $u) { return $u }
    }

    # 2. 匹配 HTML <meta http-equiv="refresh" content="0;url=...">
    $metaPatterns = @(
        '<meta[^>]+http-equiv\s*=\s*[''"]?refresh[''"]?[^>]+content\s*=\s*[''"][^''"]*url\s*=\s*([^''">\s]+)',
        '<meta[^>]+content\s*=\s*[''"][^''"]*url\s*=\s*([^''">\s]+)[^>]+http-equiv\s*=\s*[''"]?refresh[''"]?'
    )
    foreach ($mp in $metaPatterns) {
        $mMeta = [regex]::Match($Body, $mp, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($mMeta.Success -and $mMeta.Groups.Count -gt 1) {
            $u = Resolve-AbsoluteUrl -BaseUrl $BaseUrl -TargetUrl ($mMeta.Groups[1].Value -replace '&amp;', '&')
            if (Test-IsPortalCandidateUrl -CandidateUrl $u) { return $u }
        }
    }

    # 3. 匹配常见 JS 重定向（location.href / window.location / top.location / location.replace）
    $jsPatterns = @(
        '(?:window\.|top\.|self\.)?location(?:\.href)?\s*=\s*[''"]([^''"]+)[''"]',
        '(?:window\.|top\.|self\.)?location\.replace\(\s*[''"]([^''"]+)[''"]\s*\)'
    )
    foreach ($jp in $jsPatterns) {
        $jsMatches = [regex]::Matches($Body, $jp, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        foreach ($mj in $jsMatches) {
            if ($mj.Success -and $mj.Groups.Count -gt 1) {
                $u = Resolve-AbsoluteUrl -BaseUrl $BaseUrl -TargetUrl ($mj.Groups[1].Value -replace '&amp;', '&')
                if (Test-IsPortalCandidateUrl -CandidateUrl $u) { return $u }
            }
        }
    }

    return ''
}

function Get-ActiveLocalIPv4 {
    # 优先选活动物理网卡（Status=Up、非环回/隧道/虚拟网卡、且带默认网关）的 IPv4 地址
    try {
        $nics = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()
        $virtualPattern = 'Meta|Clash|Wintun|TAP|Hyper-V|vEthernet|WSL|VMware|VirtualBox|Loopback|Teredo|isatap'

        $candidatesWithGw = New-Object 'System.Collections.Generic.List[string]'
        $candidatesNoGw = New-Object 'System.Collections.Generic.List[string]'

        foreach ($nic in $nics) {
            if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
            if ($nic.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Loopback) { continue }
            if ($nic.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Tunnel) { continue }
            $desc = ($nic.Name + ' ' + $nic.Description)
            if ($desc -match $virtualPattern) { continue }

            $ipProps = $nic.GetIPProperties()
            if ($null -eq $ipProps) { continue }

            $hasGw = $false
            foreach ($gw in $ipProps.GatewayAddresses) {
                if ($null -ne $gw.Address -and $gw.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                    $gwStr = $gw.Address.ToString()
                    if ($gwStr -ne '0.0.0.0') {
                        $hasGw = $true
                        break
                    }
                }
            }

            foreach ($uni in $ipProps.UnicastAddresses) {
                if ($null -eq $uni.Address -or $uni.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
                $ipStr = $uni.Address.ToString()
                if ($ipStr -like '127.*' -or $ipStr -like '169.254.*' -or $ipStr -eq '0.0.0.0') { continue }
                if ($hasGw) {
                    $candidatesWithGw.Add($ipStr)
                } else {
                    $candidatesNoGw.Add($ipStr)
                }
            }
        }

        if ($candidatesWithGw.Count -gt 0) { return $candidatesWithGw[0] }
        if ($candidatesNoGw.Count -gt 0) { return $candidatesNoGw[0] }
    } catch {
        Write-Log ("读取活动网卡 IPv4 失败: {0}" -f $_.Exception.Message) 'WARN'
    }
    return ''
}

function Resolve-PortalUrl {
    param($InitialCheckRaw)

    # 1. 先检查初次 connecttest.txt 请求的响应
    if ($null -ne $InitialCheckRaw -and $InitialCheckRaw.Reachable) {
        if ($InitialCheckRaw.StatusCode -ge 300 -and $InitialCheckRaw.StatusCode -lt 400 -and -not [string]::IsNullOrWhiteSpace($InitialCheckRaw.Location)) {
            $locUrl = Resolve-AbsoluteUrl -BaseUrl $Config.DirectCheckUrl -TargetUrl $InitialCheckRaw.Location
            if (Test-IsPortalCandidateUrl -CandidateUrl $locUrl) {
                Write-Log "从 connecttest.txt 的 3xx Location 捕获到动态门户地址: $locUrl" 'OK'
                return $locUrl
            }
        }
        if ($InitialCheckRaw.StatusCode -eq 200 -and $InitialCheckRaw.Body.Trim() -ne $Config.DirectCheckExpectedBody.Trim()) {
            $parsed = Find-PortalUrlInBody -Body $InitialCheckRaw.Body -BaseUrl $Config.DirectCheckUrl
            if (-not [string]::IsNullOrWhiteSpace($parsed)) {
                Write-Log "从 connecttest.txt 劫持页面正文解析到动态门户地址: $parsed" 'OK'
                return $parsed
            }
        }
    }

    # 2. 再探测 http://www.msftconnecttest.com/redirect（不跟随重定向）
    Write-Log ("正在探测门户跳转地址: {0}" -f $Config.PortalProbeRedirectUrl) 'INFO'
    $redirectProbe = Invoke-DirectHttpRequest -Url $Config.PortalProbeRedirectUrl -TimeoutMs $Config.HttpTimeoutMs
    if ($redirectProbe.Reachable) {
        if ($redirectProbe.StatusCode -ge 300 -and $redirectProbe.StatusCode -lt 400 -and -not [string]::IsNullOrWhiteSpace($redirectProbe.Location)) {
            $locUrl = Resolve-AbsoluteUrl -BaseUrl $Config.PortalProbeRedirectUrl -TargetUrl $redirectProbe.Location
            if (Test-IsPortalCandidateUrl -CandidateUrl $locUrl) {
                Write-Log "从 redirect 的 3xx Location 捕获到动态门户地址: $locUrl" 'OK'
                return $locUrl
            }
        }
        if ($redirectProbe.StatusCode -eq 200) {
            $parsed = Find-PortalUrlInBody -Body $redirectProbe.Body -BaseUrl $Config.PortalProbeRedirectUrl
            if (-not [string]::IsNullOrWhiteSpace($parsed)) {
                Write-Log "从 redirect 响应正文解析到动态门户地址: $parsed" 'OK'
                return $parsed
            }
        }
    }

    # 3. 以上探测未果时，读取当前活动网卡 IPv4 拼接门户 URL
    $localIp = Get-ActiveLocalIPv4
    if (-not [string]::IsNullOrWhiteSpace($localIp)) {
        $builtUrl = $Config.PortalUrlTemplate -f $localIp
        Write-Log "未能从 HTTP 劫持中提取门户地址，已根据本机活动网卡 IPv4 ($localIp) 拼接门户 URL: $builtUrl" 'INFO'
        return $builtUrl
    }

    # 4. 最终兜底 URL
    Write-Log ("未能获取本机活动网卡 IPv4，使用兜底门户 URL: {0}" -f $Config.FallbackPortalUrl) 'WARN'
    return $Config.FallbackPortalUrl
}

# ==============================================================================
# Clash Verge Rev 路径自动发现（开始菜单 .lnk -> 默认/常见安装路径）
# ==============================================================================
function Resolve-ClashExecutable {
    # 0. 若用户在顶部显式填写且文件存在，直接采用
    if (-not [string]::IsNullOrWhiteSpace($Config.ClashExePath)) {
        if (Test-Path -LiteralPath $Config.ClashExePath -PathType Leaf) {
            Write-Log ("使用顶部配置指定的 Clash 路径: {0}" -f $Config.ClashExePath) 'INFO'
            return $Config.ClashExePath
        }
        Write-Log ("顶部配置的 ClashExePath 不存在，将尝试自动发现: {0}" -f $Config.ClashExePath) 'WARN'
    }

    # 1. 从开始菜单快捷方式目录解析 .lnk（优先 %APPDATA%，其次 %ProgramData%）
    $startMenuDirs = @(
        (Join-Path $env:APPDATA $Config.ClashStartMenuSubDir),
        (Join-Path $env:ProgramData $Config.ClashStartMenuSubDir)
    )

    $wsh = $null
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    try {
        $wsh = New-Object -ComObject WScript.Shell
        foreach ($dir in $startMenuDirs) {
            if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path -LiteralPath $dir)) { continue }
            $links = @(Get-ChildItem -LiteralPath $dir -Filter '*.lnk' -ErrorAction SilentlyContinue)
            foreach ($lnk in $links) {
                # 排除卸载快捷方式
                if ($lnk.BaseName -match 'uninstall|unins|卸载') { continue }
                try {
                    $sc = $wsh.CreateShortcut($lnk.FullName)
                    $target = [string]$sc.TargetPath
                    if ([string]::IsNullOrWhiteSpace($target)) { continue }
                    if ($target -notmatch '\.exe$') { continue }
                    if ($target -match 'uninstall|unins') { continue }
                    if (Test-Path -LiteralPath $target -PathType Leaf) {
                        $candidates.Add($target)
                    }
                } catch {
                    continue
                }
            }
        }
    } catch {
        Write-Log ("解析开始菜单快捷方式时发生异常，将回退常见安装路径: {0}" -f $_.Exception.Message) 'WARN'
    } finally {
        if ($null -ne $wsh) {
            try { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($wsh) } catch { }
        }
    }

    if ($candidates.Count -gt 0) {
        $preferred = $candidates | Where-Object { [System.IO.Path]::GetFileName($_) -ieq 'clash-verge.exe' } | Select-Object -First 1
        $chosen = if ($null -ne $preferred) { $preferred } else { $candidates[0] }
        Write-Log "已从开始菜单快捷方式解析到 Clash Verge Rev 路径: $chosen" 'OK'
        return $chosen
    }

    # 2. 回退到默认/常见安装路径
    $checked = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($p in $Config.ClashFallbackPaths) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        if (-not $checked.Add($p)) { continue }
        if (Test-Path -LiteralPath $p -PathType Leaf) {
            Write-Log "从常见安装路径发现 Clash Verge Rev: $p" 'OK'
            return $p
        }
    }

    return ''
}

function Get-ClashRunningProcess {
    param([string]$ResolvedExePath = '')
    $names = New-Object 'System.Collections.Generic.List[string]'
    if (-not [string]::IsNullOrWhiteSpace($ResolvedExePath)) {
        $baseName = [System.IO.Path]::GetFileNameWithoutExtension($ResolvedExePath)
        if (-not [string]::IsNullOrWhiteSpace($baseName)) { $names.Add($baseName) }
    }
    foreach ($n in $Config.ClashProcessNames) {
        if (-not [string]::IsNullOrWhiteSpace($n) -and -not ($names -contains $n)) {
            $names.Add($n)
        }
    }

    foreach ($procName in $names) {
        $p = @(Get-Process -Name $procName -ErrorAction SilentlyContinue)
        if ($p.Count -gt 0) { return $p[0] }
    }
    return $null
}

# ==============================================================================
# Clash Verge Rev 配置自动读取（无需第三方 YAML 模块）
# ==============================================================================
function Unquote-YamlScalar {
    param([string]$RawValue)
    if ($null -eq $RawValue) { return '' }
    $s = $RawValue.Trim()
    if ($s.Length -eq 0) { return '' }
    if ($s.StartsWith('#')) { return '' }

    # 双引号标量
    if ($s.StartsWith('"')) {
        $m = [regex]::Match($s, '^"((?:[^"\\]|\\.)*)"(?:\s*#.*)?$')
        if ($m.Success) {
            $inner = $m.Groups[1].Value
            $inner = $inner.Replace('\"', '"').Replace('\\', '\')
            return $inner
        }
    }

    # 单引号标量
    if ($s.StartsWith("'")) {
        $m = [regex]::Match($s, "^'((?:[^']|'')*)'(?:\s*#.*)?$")
        if ($m.Success) {
            return $m.Groups[1].Value.Replace("''", "'")
        }
    }

    # 未加引号的标量：剥离行尾注释
    $noComment = ($s -replace '\s+#.*$', '').Trim()
    if ($noComment -ieq 'null' -or $noComment -eq '~') { return '' }
    return $noComment
}

function Get-YamlTopLevelMap {
    param([string]$FilePath)
    $map = @{}
    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return $map }
    try {
        $lines = [System.IO.File]::ReadAllLines($FilePath, [System.Text.Encoding]::UTF8)
        foreach ($line in $lines) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            if ($line -match '^\s*#') { continue }
            # 仅解析顶层键（行首无缩进）
            $m = [regex]::Match($line, '^([A-Za-z0-9_-]+)\s*:\s*(.*)$')
            if ($m.Success) {
                $key = $m.Groups[1].Value
                $val = Unquote-YamlScalar -RawValue $m.Groups[2].Value
                $map[$key] = $val
            }
        }
    } catch {
        Write-Log ("读取 YAML 文件失败 ({0}): {1}" -f $FilePath, $_.Exception.Message) 'WARN'
    }
    return $map
}

function Format-ControllerUrl {
    param([string]$RawController)
    if ([string]::IsNullOrWhiteSpace($RawController)) { return '' }
    $val = $RawController.Trim()

    if ($val -match '^https?://') {
        return $val.TrimEnd('/')
    }
    if ($val -match '^:(\d+)$') {
        return ('http://127.0.0.1:' + $Matches[1])
    }
    if ($val -match '^(?:0\.0\.0\.0|\*|\[::\]|::):(\d+)$') {
        return ('http://127.0.0.1:' + $Matches[1])
    }
    return ('http://' + $val.TrimEnd('/'))
}

function Resolve-ClashControllerConfig {
    $cvrDir = Join-Path $env:APPDATA $Config.ClashVergeAppId
    $vergeYaml = Join-Path $cvrDir 'verge.yaml'
    $runtimeYaml = Join-Path $cvrDir 'clash-verge.yaml'
    $configYaml = Join-Path $cvrDir 'config.yaml'

    $enabledInVerge = $null
    $runtimeControllerEmpty = $false
    $resolvedControllerRaw = ''
    $resolvedSecret = ''
    $secretFound = $false
    $source = '默认配置'

    if (-not (Test-Path -LiteralPath $cvrDir)) {
        Write-Log "未找到 Clash Verge Rev 配置目录: $cvrDir，将使用默认控制器地址探测。" 'WARN'
        return @{
            ConfigDirFound         = $false
            EnabledInVerge         = $null
            RuntimeControllerEmpty = $false
            Url                    = $Config.DefaultExternalControllerUrl
            Secret                 = $Config.DefaultExternalControllerSecret
            Source                 = $source
        }
    }

    # 1. 读取 verge.yaml 中的 enable_external_controller
    $vergeMap = Get-YamlTopLevelMap -FilePath $vergeYaml
    if ($vergeMap.ContainsKey('enable_external_controller')) {
        $flag = $vergeMap['enable_external_controller']
        if ($flag -ieq 'false') { $enabledInVerge = $false }
        elseif ($flag -ieq 'true') { $enabledInVerge = $true }
    }

    # 2. 优先读取运行时配置 clash-verge.yaml
    $runtimeMap = Get-YamlTopLevelMap -FilePath $runtimeYaml
    if ($runtimeMap.ContainsKey('external-controller')) {
        if ([string]::IsNullOrWhiteSpace($runtimeMap['external-controller'])) {
            $runtimeControllerEmpty = $true
        } else {
            $resolvedControllerRaw = $runtimeMap['external-controller']
            $source = 'clash-verge.yaml'
        }
    }
    if ($runtimeMap.ContainsKey('secret')) {
        $resolvedSecret = $runtimeMap['secret']
        $secretFound = $true
    }

    # 3. 再读取 config.yaml 补充缺失项
    $cfgMap = Get-YamlTopLevelMap -FilePath $configYaml
    if ([string]::IsNullOrWhiteSpace($resolvedControllerRaw) -and $cfgMap.ContainsKey('external-controller')) {
        if (-not [string]::IsNullOrWhiteSpace($cfgMap['external-controller'])) {
            $resolvedControllerRaw = $cfgMap['external-controller']
            $source = 'config.yaml'
        }
    }
    if ((-not $secretFound -or [string]::IsNullOrWhiteSpace($resolvedSecret)) -and $cfgMap.ContainsKey('secret')) {
        if (-not [string]::IsNullOrWhiteSpace($cfgMap['secret'])) {
            $resolvedSecret = $cfgMap['secret']
            $secretFound = $true
        }
    }

    # 4. 补全默认值（Clash Verge Rev 中空 secret 会被渲染为 set-your-secret）
    $finalUrl = Format-ControllerUrl -RawController $resolvedControllerRaw
    if ([string]::IsNullOrWhiteSpace($finalUrl)) {
        $finalUrl = $Config.DefaultExternalControllerUrl
    }
    if (-not $secretFound -or [string]::IsNullOrWhiteSpace($resolvedSecret)) {
        $resolvedSecret = $Config.DefaultExternalControllerSecret
    }

    return @{
        ConfigDirFound         = $true
        EnabledInVerge         = $enabledInVerge
        RuntimeControllerEmpty = $runtimeControllerEmpty
        Url                    = $finalUrl
        Secret                 = $resolvedSecret
        Source                 = $source
    }
}

# ==============================================================================
# mihomo 外部控制器 API 与 TUN 校验
# ==============================================================================
function Invoke-MihomoApi {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('GET', 'PATCH')][string]$Method,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [string]$Secret = '',
        [string]$JsonBody = '',
        [int]$TimeoutMs = 5000
    )
    $fullUrl = $BaseUrl.TrimEnd('/') + $Path
    $response = $null
    $reader = $null
    $reqStream = $null

    try {
        [System.Net.HttpWebRequest]$req = [System.Net.WebRequest]::Create($fullUrl)
        $req.Method = $Method
        $req.Proxy = $null
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.Accept = 'application/json'

        if (-not [string]::IsNullOrWhiteSpace($Secret)) {
            $req.Headers.Add('Authorization', 'Bearer ' + $Secret)
        }

        if ($Method -eq 'PATCH' -and -not [string]::IsNullOrEmpty($JsonBody)) {
            $req.ContentType = 'application/json; charset=utf-8'
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($JsonBody)
            $req.ContentLength = $bytes.Length
            $reqStream = $req.GetRequestStream()
            $reqStream.Write($bytes, 0, $bytes.Length)
            $reqStream.Close()
            $reqStream = $null
        }

        $response = [System.Net.HttpWebResponse]$req.GetResponse()
        $statusCode = [int]$response.StatusCode
        $body = Read-HttpResponseText -WebResponse $response

        return @{
            Reachable  = $true
            StatusCode = $statusCode
            Body       = $body
            Error      = ''
        }
    } catch [System.Net.WebException] {
        $resp = $_.Exception.Response
        if ($resp -is [System.Net.HttpWebResponse]) {
            try {
                $code = [int]$resp.StatusCode
                $errBody = ''
                try { $errBody = Read-HttpResponseText -WebResponse $resp } catch { }
                return @{
                    Reachable  = $true
                    StatusCode = $code
                    Body       = $errBody
                    Error      = $_.Exception.Message
                }
            } finally {
                $resp.Close()
            }
        }
        return @{
            Reachable  = $false
            StatusCode = 0
            Body       = ''
            Error      = $_.Exception.Message
        }
    } catch {
        return @{
            Reachable  = $false
            StatusCode = 0
            Body       = ''
            Error      = $_.Exception.Message
        }
    } finally {
        if ($null -ne $reqStream) { $reqStream.Dispose() }
        if ($null -ne $reader) { $reader.Dispose() }
        if ($null -ne $response) { $response.Close() }
    }
}

function Wait-ControllerReady {
    param(
        [string]$BaseUrl,
        [string]$Secret,
        [int]$Seconds
    )
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ($true) {
        $probe = Invoke-MihomoApi -Method 'GET' -Path '/configs' -BaseUrl $BaseUrl -Secret $Secret -TimeoutMs 1500
        if ($probe.Reachable) { return $probe }
        if ((Get-Date) -ge $deadline) { return $probe }
        Start-Sleep -Seconds 1
    }
}

function Test-TunAdapterUp {
    param([string]$Name, [int]$WaitSeconds = 8)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $null }
    if (-not (Get-Command -Name Get-NetAdapter -ErrorAction SilentlyContinue)) { return $null }
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while ($true) {
        try {
            $ad = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
                $_.Status -eq 'Up' -and ($_.Name -like "*$Name*" -or $_.InterfaceDescription -like "*$Name*")
            })
            if ($ad.Count -gt 0) { return $true }
        } catch {
            return $null
        }
        if ((Get-Date) -ge $deadline) { return $false }
        Start-Sleep -Seconds 1
    }
}


# ==============================================================================
# v3：管理员权限相关辅助函数
# ==============================================================================
function Test-IsElevated {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $p = New-Object Security.Principal.WindowsPrincipal($id)
        return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

# 检查“当前进程的用户”是否就是“桌面登录用户”（explorer.exe 的所有者）。
# 若 UAC 弹窗中输入了另一个管理员账户的密码（跨账户提升），两者会不同，
# 此时 %APPDATA%、HKCU 都属于那个管理员账户，改动不会作用到登录用户。
# 返回 $true（一致）/ $false（不一致）/ $null（无法判断）
function Test-SameUserAsDesktop {
    try {
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $explorers = @(Get-Process -Name explorer -IncludeUserName -ErrorAction SilentlyContinue)
        if ($explorers.Count -eq 0) { return $null }
        $owners = @()
        foreach ($e in $explorers) {
            if ($e.UserName) { $owners += $e.UserName }
        }
        if ($owners.Count -eq 0) { return $null }
        $myName = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        foreach ($o in $owners) { if ($o -ieq $myName) { return $true } }
        return $false
    } catch { return $null }
}

# 判断某个进程是否以管理员身份运行。
# 普通权限下无法读取管理员进程的句柄，此时 OpenProcess 失败，视为“是管理员”（返回 $true）。
# 返回 $true / $false / $null（无法判断）
function Test-ProcessElevated {
    param([int]$ProcessId)
    if (-not ('CampusConnect.ProcApi' -as [type])) {
        try {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace CampusConnect {
    public static class ProcApi {
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
        [DllImport("advapi32.dll", SetLastError = true)]
        public static extern bool OpenProcessToken(IntPtr h, uint access, out IntPtr token);
        [DllImport("advapi32.dll", SetLastError = true)]
        public static extern bool GetTokenInformation(IntPtr token, int cls, out int info, int len, out int retLen);
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool CloseHandle(IntPtr h);
    }
}
'@
        } catch { return $null }
    }
    $PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
    $TOKEN_QUERY = 0x0008
    $TokenElevation = 20
    try {
    $h = [CampusConnect.ProcApi]::OpenProcess($PROCESS_QUERY_LIMITED_INFORMATION, $false, $ProcessId)
    if ($h -eq [IntPtr]::Zero) {
        $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        if ($err -eq 5) { return $true }   # ERROR_ACCESS_DENIED：目标权限比自己高，视为管理员
        return $null
    }
    $tok = [IntPtr]::Zero
    try {
        if (-not [CampusConnect.ProcApi]::OpenProcessToken($h, $TOKEN_QUERY, [ref]$tok)) { return $null }
        $info = 0; $ret = 0
        if (-not [CampusConnect.ProcApi]::GetTokenInformation($tok, $TokenElevation, [ref]$info, 4, [ref]$ret)) { return $null }
        return ($info -ne 0)
    } finally {
        if ($tok -ne [IntPtr]::Zero) { [void][CampusConnect.ProcApi]::CloseHandle($tok) }
        [void][CampusConnect.ProcApi]::CloseHandle($h)
    }
    } catch {
        return $null
    }
}

# 以管理员身份启动程序（会弹 UAC）。返回 $true 成功；$false 用户取消或失败。
function Start-ProcessElevated {
    param([Parameter(Mandatory = $true)][string]$FilePath, [string]$Arguments = '')
    try {
        $wd = Split-Path -Parent $FilePath
        if ([string]::IsNullOrWhiteSpace($Arguments)) {
            Start-Process -FilePath $FilePath -Verb RunAs -WorkingDirectory $wd -ErrorAction Stop
        } else {
            Start-Process -FilePath $FilePath -ArgumentList $Arguments -Verb RunAs -WorkingDirectory $wd -ErrorAction Stop
        }
        return $true
    } catch {
        Write-Log ("以管理员身份启动失败或被取消: {0}" -f $_.Exception.Message) 'WARN'
        return $false
    }
}

# 以普通（非管理员）方式打开 URL：通过 explorer.exe 交给桌面的资源管理器处理，
# 即使本脚本以管理员运行，浏览器也不会以管理员身份启动。
function Open-UrlNonElevated {
    param([Parameter(Mandatory = $true)][string]$Url)
    try {
        Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList ('"' + $Url + '"') -ErrorAction Stop
        return
    } catch {
        Write-Log ("通过 explorer.exe 打开浏览器失败，改用默认方式: {0}" -f $_.Exception.Message) 'WARN'
    }
    Start-Process -FilePath $Url -ErrorAction Stop
}

# Self 模式：本脚本不是管理员时，借 explorer.exe 以管理员身份重新启动自己，然后退出当前实例。
function Invoke-SelfElevationIfNeeded {
    if ($Config.ElevateMode -ne 'Self') { return }
    if (Test-IsElevated) { return }
    if ($ElevatedLaunch) {
        Write-Log '已经尝试过以管理员身份重新启动，但仍不是管理员，继续以普通权限运行。' 'WARN'
        return
    }
    $scriptPath = $PSCommandPath
    if ([string]::IsNullOrEmpty($scriptPath)) { $scriptPath = Join-Path $ScriptDir 'campus-connect.ps1' }
    $argList = '-NoProfile -ExecutionPolicy Bypass -File "' + $scriptPath + '" -ElevatedLaunch'
    if ($Restore) { $argList += ' -Restore' }
    if (-not [string]::IsNullOrWhiteSpace($BackupFile)) { $argList += ' -BackupFile "' + $BackupFile + '"' }
    if ($SetCredential) { $argList += ' -SetCredential' }
    if ($ForgetCredential) { $argList += ' -ForgetCredential' }
    # explorer.exe 本身是普通权限，由它启动的程序默认也是普通权限，所以这里用 ShellExecute 的 runas 动词：
    # 通过 COM Shell.Application.ShellExecute(file, args, dir, "runas", show) 触发 UAC。
    try {
        $shell = New-Object -ComObject Shell.Application
        $shell.ShellExecute('powershell.exe', $argList, $ScriptDir, 'runas', 1)
        Write-Host '已请求以管理员身份重新启动 CampusConnect，当前窗口将关闭。'
        exit 0
    } catch {
        Write-Host ('以管理员身份重新启动失败或被取消: ' + $_.Exception.Message)
        exit 5
    }
}

# ==============================================================================
# 主流程入口（参数分支处理）
# ==============================================================================
Invoke-SelfElevationIfNeeded

if ($Restore) { Invoke-RestoreMode }
if ($SetCredential) {
    $null = Save-CampusCredentialInteractive -PromptMessage '请输入要保存或更新的校园网账号与密码（DPAPI 加密存储）'
    exit 0
}
if ($ForgetCredential) { Invoke-ForgetCredentialMode }

Write-Log '========== 开始执行校园网连接与 Clash Verge Rev 启动流程 (v3) ==========' 'INFO'
$script:IsElevated = Test-IsElevated
Write-Log ("当前脚本管理员权限: {0}；提升模式 ElevateMode={1}" -f $script:IsElevated, $Config.ElevateMode) 'INFO'
if ($script:IsElevated) {
    $same = Test-SameUserAsDesktop
    if ($same -eq $false) {
        Write-Log '警告：当前管理员进程所属用户与桌面登录用户不一致（可能在 UAC 中输入了其他管理员账户）。' 'ERROR'
        Write-Log '此时修改的代理设置和读取的 Clash 配置属于另一个账户，已停止，避免改错用户。请用登录用户自己的管理员确认 UAC。' 'ERROR'
        exit 6
    } elseif ($same -eq $null) {
        Write-Log '无法确认当前进程用户是否为桌面登录用户，请留意后续结果。' 'WARN'
    }
}

# 0. 首次运行按需弹窗保存校园网凭据（仅在凭据文件不存在且配置允许时弹出，允许取消）
if ($Config.PromptCredentialOnFirstRun -eq $true -and -not (Test-Path -LiteralPath $CredentialFile)) {
    Write-Log '首次运行且尚未保存校园网凭据，弹出凭据输入框（可点击取消跳过）...' 'INFO'
    $saved = Save-CampusCredentialInteractive
    if (-not $saved) {
        Write-Log '已跳过首次凭据保存（日后可随时运行 -SetCredential 设置）。' 'INFO'
    }
}

# 1. 备份当前系统代理设置（并在 ProxyEnable=1 时更新 desired-proxy.json）
$backup = Save-ProxyBackup

if ($backup.Snapshot.Values['AutoConfigURL'].Existed -and -not [string]::IsNullOrWhiteSpace([string]$backup.Snapshot.Values['AutoConfigURL'].Value)) {
    Write-Log ("注意：检测到自动配置脚本 AutoConfigURL = {0}。若浏览器仍走 PAC，请在「设置 -> 网络和 Internet -> 代理」中关闭「使用设置脚本」。" -f $backup.Snapshot.Values['AutoConfigURL'].Value) 'WARN'
}

# 2. 临时关闭系统代理并通知 WinINet（确保后续 HTTP 检测和浏览器直连门户不被旧代理拦截）
$disabled = Disable-SystemProxy
if (-not $disabled) {
    Write-Log '无法操作代理注册表，流程终止。' 'ERROR'
    exit 1
}

# 3. 直连检测是否已经联网
Write-Log ("正在直连检测网络连通性: {0}" -f $Config.DirectCheckUrl) 'INFO'
$check = Invoke-DirectHttpCheck -Url $Config.DirectCheckUrl `
    -ExpectedStatus $Config.DirectCheckExpectedStatus `
    -ExpectedBody $Config.DirectCheckExpectedBody `
    -TimeoutMs $Config.HttpTimeoutMs

if (-not $check.Success) {
    Write-Log ("当前未联网 ({0})，正在动态探测校园网门户地址..." -f $check.Reason) 'WARN'
    $portalUrl = Resolve-PortalUrl -InitialCheckRaw $check.Raw

    # 当前版本未启用自动登录提交（58.240.51.118 接口未核实），提示用户手动在门户页登录
    if (Test-Path -LiteralPath $CredentialFile) {
        Write-Log '如已保存账号，请在打开的门户页中手动输入账号密码完成登录（当前版本未启用自动提交接口）。' 'INFO'
    } else {
        Write-Log '请在打开的校园网门户页面中完成认证（如需预存凭据供后续版本使用，可运行 -SetCredential）。' 'INFO'
    }

    try {
        # 用 explorer.exe 打开，保证浏览器不以管理员身份运行
        Open-UrlNonElevated -Url $portalUrl
    } catch {
        Write-Log ("打开浏览器失败: {0}。请手动打开 {1}" -f $_.Exception.Message, $portalUrl) 'ERROR'
    }

    # 轮询等待用户完成浏览器认证
    $deadline = (Get-Date).AddSeconds($Config.AuthTimeoutSeconds)
    $authed = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds $Config.AuthPollIntervalSeconds
        $poll = Invoke-DirectHttpCheck -Url $Config.DirectCheckUrl `
            -ExpectedStatus $Config.DirectCheckExpectedStatus `
            -ExpectedBody $Config.DirectCheckExpectedBody `
            -TimeoutMs $Config.HttpTimeoutMs
        if ($poll.Success) {
            $authed = $true
            Write-Log ("校园网认证通过！({0})" -f $poll.Reason) 'OK'
            break
        }
        $remain = [int][Math]::Max(0, ($deadline - (Get-Date)).TotalSeconds)
        Write-Log ("等待门户认证中（{0}），剩余超时 {1} 秒..." -f $poll.Reason, $remain) 'INFO'
    }

    if (-not $authed) {
        Write-Log ("在 {0} 秒内未检测到联网，脚本退出。请先完成校园网认证后重试（如需恢复原代理可加 -Restore）。" -f $Config.AuthTimeoutSeconds) 'ERROR'
        exit 2
    }
} else {
    Write-Log ("直连网络已连通 ({0})，跳过门户认证。" -f $check.Reason) 'OK'
}

# 4. 认证成功后：启动 Clash Verge Rev -> 尝试开启 TUN -> 恢复系统代理
# 说明：将恢复系统代理置于启动 Clash 之后，是为了避免 Clash 尚未监听本地端口时系统代理指向空端口；
#       若 Clash 启动失败，下面的逻辑仍会按配置恢复系统代理并提示。
$resolvedClashExe = Resolve-ClashExecutable
$clashProc = Get-ClashRunningProcess -ResolvedExePath $resolvedClashExe
$clashStartedOrRunning = $false

if ($null -eq $clashProc) {
    if ([string]::IsNullOrWhiteSpace($resolvedClashExe) -or -not (Test-Path -LiteralPath $resolvedClashExe -PathType Leaf)) {
        Write-Log '未能自动找到 Clash Verge Rev 可执行文件（已检查开始菜单快捷方式与常见安装路径）。' 'ERROR'
        Restore-SystemProxyAfterAuth -CurrentBackupSnapshot $backup.Snapshot -ClashFailed
        exit 3
    }

    $needAdmin = ($Config.ElevateMode -ne 'None') -and (-not $script:IsElevated)
    if ($script:IsElevated) {
        Write-Log ("未检测到运行中的 Clash 进程，脚本本身是管理员，直接启动（Clash 将继承管理员权限）: {0}" -f $resolvedClashExe) 'INFO'
    } elseif ($needAdmin) {
        Write-Log ("未检测到运行中的 Clash 进程，将以管理员身份启动（请在 UAC 提示中点「是」）: {0}" -f $resolvedClashExe) 'INFO'
    } else {
        Write-Log ("未检测到运行中的 Clash 进程，正在启动: {0}" -f $resolvedClashExe) 'INFO'
    }
    $started = $false
    if ($needAdmin) {
        $started = Start-ProcessElevated -FilePath $resolvedClashExe
        if (-not $started) {
            Write-Log '未能以管理员身份启动 Clash。可手动右键 Clash Verge Rev 选择「以管理员身份运行」，或安装「服务模式」。' 'WARN'
        }
    } else {
        try {
            Start-Process -FilePath $resolvedClashExe -WorkingDirectory (Split-Path -Parent $resolvedClashExe)
            $started = $true
        } catch {
            # 若 Clash 的程序清单要求管理员（ERROR_ELEVATION_REQUIRED = 740），改用 RunAs 再试一次
            $msg = $_.Exception.Message
            $native = 0
            if ($_.Exception.InnerException) { $native = $_.Exception.InnerException.NativeErrorCode }
            if ($native -eq 740 -or $msg -match '740|elevation|提升') {
                Write-Log 'Clash 要求管理员权限，改用以管理员身份启动（会弹 UAC）。' 'WARN'
                $started = Start-ProcessElevated -FilePath $resolvedClashExe
            } else {
                Write-Log ("启动 Clash Verge Rev 失败: {0}" -f $msg) 'ERROR'
            }
        }
    }
    if ($started) {
        $clashStartedOrRunning = $true
    } else {
        Restore-SystemProxyAfterAuth -CurrentBackupSnapshot $backup.Snapshot -ClashFailed
        exit 3
    }
} else {
    Write-Log ("检测到 Clash 进程已在运行: {0} (PID={1})" -f $clashProc.ProcessName, $clashProc.Id) 'OK'
    $clashStartedOrRunning = $true
    if ($Config.ElevateMode -ne 'None') {
        $pe = Test-ProcessElevated -ProcessId $clashProc.Id
        if ($pe -eq $true) {
            Write-Log '正在运行的 Clash 是管理员身份。' 'OK'
        } elseif ($pe -eq $false) {
            Write-Log '正在运行的 Clash 不是管理员身份，TUN 可能无法开启。' 'WARN'
            if ($Config.RestartClashIfNotElevated -eq $true) {
                Write-Log 'RestartClashIfNotElevated=true：结束 Clash 并以管理员身份重新启动。' 'WARN'
                try {
                    Stop-Process -Id $clashProc.Id -ErrorAction Stop
                    Start-Sleep -Seconds 3
                    if (Start-ProcessElevated -FilePath $clashProc.Path) { $clashProc = $null }
                } catch {
                    Write-Log ("重启 Clash 失败: {0}" -f $_.Exception.Message) 'WARN'
                }
            } else {
                Write-Log '请在托盘图标右键退出 Clash Verge Rev，然后重新运行本脚本，脚本会以管理员身份启动它。' 'WARN'
            }
        } else {
            Write-Log '无法判断正在运行的 Clash 是否为管理员身份。' 'INFO'
        }
    }
}

# 5. 读取 Clash Verge Rev 外部控制器配置并尝试开启 TUN
$ctrlCfg = Resolve-ClashControllerConfig
Write-Log ("读取到外部控制器配置 [{0}]: {1} (enable_external_controller={2}, runtimeEmpty={3})" -f `
    $ctrlCfg.Source, $ctrlCfg.Url, $ctrlCfg.EnabledInVerge, $ctrlCfg.RuntimeControllerEmpty) 'INFO'

if ($null -eq $clashProc) {
    # 新启动的 Clash：等待外部控制器就绪（最多 ClashStartupWaitSeconds 秒）
    if ($ctrlCfg.EnabledInVerge -ne $false) {
        $null = Wait-ControllerReady -BaseUrl $ctrlCfg.Url -Secret $ctrlCfg.Secret -Seconds $Config.ClashStartupWaitSeconds
    } else {
        Start-Sleep -Seconds ([Math]::Min(4, $Config.ClashStartupWaitSeconds))
    }
}
# 启动后（或 Clash 原本已在运行时）重新读取一次配置，clash-verge.yaml 可能在启动时才刷新
$ctrlCfg = Resolve-ClashControllerConfig
Write-Log ("重新读取外部控制器配置 [{0}]: {1} (enable_external_controller={2}, runtimeEmpty={3})" -f $ctrlCfg.Source, $ctrlCfg.Url, $ctrlCfg.EnabledInVerge, $ctrlCfg.RuntimeControllerEmpty) 'INFO'

$tunSuccess = $false
if ($ctrlCfg.EnabledInVerge -eq $false -or $ctrlCfg.RuntimeControllerEmpty) {
    Write-Log '检测到 Clash Verge Rev 未启用 TCP 外部控制器（verge.yaml 中 enable_external_controller 为 false 或 clash-verge.yaml 中 external-controller 为空）。' 'WARN'
    Write-Log '请在 Clash Verge Rev 中手动打开「虚拟网卡模式」(TUN)；或到「设置 -> Clash 设置」开启「启用外部控制器」以便脚本自动切换 TUN。' 'WARN'
} else {
    for ($attempt = 1; $attempt -le $Config.TunEnableMaxRetries; $attempt++) {
        Write-Log ("尝试开启 TUN 并校验（第 {0}/{1} 次）..." -f $attempt, $Config.TunEnableMaxRetries) 'INFO'

        # 若 Clash 启动时已按自身设置打开了 TUN，则跳过 PATCH，直接进入校验
        $already = Invoke-MihomoApi -Method 'GET' -Path '/configs' -BaseUrl $ctrlCfg.Url -Secret $ctrlCfg.Secret -TimeoutMs $Config.HttpTimeoutMs
        $tunAlreadyOn = $false
        if ($already.Reachable -and $already.StatusCode -eq 200) {
            try {
                $o = $already.Body | ConvertFrom-Json
                if ($null -ne $o -and ($o.PSObject.Properties.Name -contains 'tun') -and $null -ne $o.tun -and ($o.tun.PSObject.Properties.Name -contains 'enable') -and $o.tun.enable -eq $true) { $tunAlreadyOn = $true }
            } catch { }
        }
        if ($tunAlreadyOn) { Write-Log '检测到 TUN 已经处于开启状态，跳过 PATCH。' 'INFO' }

        if ($tunAlreadyOn) {
            $patchResp = @{ Reachable = $true; StatusCode = 204; Body = ''; Error = '' }
        } else {
            $patchResp = Invoke-MihomoApi -Method 'PATCH' -Path '/configs' -BaseUrl $ctrlCfg.Url -Secret $ctrlCfg.Secret `
                -JsonBody '{"tun":{"enable":true}}' -TimeoutMs $Config.HttpTimeoutMs
        }

        if (-not $patchResp.Reachable) {
            Write-Log ("无法连接 mihomo 外部控制器 ({0})：{1}" -f $ctrlCfg.Url, $patchResp.Error) 'WARN'
            if ($attempt -lt $Config.TunEnableMaxRetries) {
                Start-Sleep -Seconds $Config.TunRetryIntervalSeconds
                continue
            }
            Write-Log '提示：外部控制器不可达，请在 Clash Verge Rev 中手动打开「虚拟网卡模式」(TUN)。' 'WARN'
            break
        }

        if ($patchResp.StatusCode -eq 401 -or $patchResp.StatusCode -eq 403) {
            Write-Log ("外部控制器鉴权失败 (HTTP {0})，请检查 Clash Verge Rev 的 secret 配置或手动打开「虚拟网卡模式」(TUN)。" -f $patchResp.StatusCode) 'WARN'
            break
        }

        if ($patchResp.StatusCode -ne 204 -and $patchResp.StatusCode -ne 200) {
            Write-Log ("PATCH /configs 返回异常状态码 HTTP {0}：{1}" -f $patchResp.StatusCode, $patchResp.Body) 'WARN'
            Start-Sleep -Seconds $Config.TunRetryIntervalSeconds
            continue
        }

        Write-Log ("PATCH /configs 成功 (HTTP {0})，等待 {1} 秒待虚拟网卡生效..." -f $patchResp.StatusCode, $Config.TunSettleSeconds) 'INFO'
        Start-Sleep -Seconds $Config.TunSettleSeconds

        # 校验 1：GET /configs 检查 tun.enable
        $getResp = Invoke-MihomoApi -Method 'GET' -Path '/configs' -BaseUrl $ctrlCfg.Url -Secret $ctrlCfg.Secret -TimeoutMs $Config.HttpTimeoutMs
        if (-not $getResp.Reachable -or $getResp.StatusCode -ne 200) {
            Write-Log ("GET /configs 校验失败 (Reachable={0}, Status={1})" -f $getResp.Reachable, $getResp.StatusCode) 'WARN'
            Start-Sleep -Seconds $Config.TunRetryIntervalSeconds
            continue
        }

        $tunEnabled = $false
        try {
            $cfgObj = $getResp.Body | ConvertFrom-Json
            if ($null -ne $cfgObj -and ($cfgObj.PSObject.Properties.Name -contains 'tun') -and $null -ne $cfgObj.tun -and ($cfgObj.tun.PSObject.Properties.Name -contains 'enable') -and $cfgObj.tun.enable -eq $true) {
                $tunEnabled = $true
            }
        } catch {
            Write-Log ("解析 GET /configs JSON 失败: {0}" -f $_.Exception.Message) 'WARN'
        }

        if (-not $tunEnabled) {
            Write-Log 'GET /configs 显示 tun.enable 仍为 false（提示：Clash Verge Rev 中 TUN 需要服务模式或管理员权限）。' 'WARN'
            Start-Sleep -Seconds $Config.TunRetryIntervalSeconds
            continue
        }
        Write-Log 'GET /configs 校验通过：tun.enable = true。' 'OK'

        # 校验 1b：检查 TUN 虚拟网卡是否 Up
        $adapterState = Test-TunAdapterUp -Name $Config.TunAdapterName -WaitSeconds $Config.TunAdapterCheckWaitSeconds
        if ($adapterState -eq $true) {
            Write-Log ("检测到 TUN 虚拟网卡（{0}）状态为 Up。" -f $Config.TunAdapterName) 'OK'
        } elseif ($adapterState -eq $false) {
            Write-Log ("未检测到名为 {0} 的 Up 状态虚拟网卡；若您的 TUN 网卡名不同，请修改 TunAdapterName 或留空跳过。" -f $Config.TunAdapterName) 'WARN'
            Start-Sleep -Seconds $Config.TunRetryIntervalSeconds
            continue
        } else {
            Write-Log '无法检查虚拟网卡状态（命令不可用或已跳过），仅依据 API 与连通性判断。' 'INFO'
        }

        # 校验 2：经系统路由（TUN 虚拟网卡）的连通性测试
        $tunNetCheck = Invoke-DirectHttpCheck -Url $Config.TunCheckUrl `
            -ExpectedStatus $Config.TunCheckExpectedStatus `
            -ExpectedBody $Config.TunCheckExpectedBody `
            -TimeoutMs $Config.HttpTimeoutMs

        if ($tunNetCheck.Success) {
            Write-Log ("经 TUN 连通性测试通过 ({0} -> {1})。" -f $Config.TunCheckUrl, $tunNetCheck.Reason) 'OK'
            $tunSuccess = $true
            break
        } else {
            Write-Log ("经 TUN 连通性测试未通过 ({0}): {1}" -f $Config.TunCheckUrl, $tunNetCheck.Reason) 'WARN'
            Start-Sleep -Seconds $Config.TunRetryIntervalSeconds
        }
    }
}

# 6. 恢复系统代理（无论 TUN API 是否成功，按主人要求默认恢复系统代理）
Restore-SystemProxyAfterAuth -CurrentBackupSnapshot $backup.Snapshot

if ($tunSuccess) {
    Write-Log '========== 全部流程完成：校园网已连接，Clash TUN 已启用，系统代理已恢复 ==========' 'OK'
    exit 0
} else {
    Write-Log '========== 校园网已连接并已恢复系统代理，但未能通过外部控制器确认 TUN 状态 ==========' 'WARN'
    Write-Log '如需同时使用 TUN，请在 Clash Verge Rev 中手动打开「虚拟网卡模式」(TUN)。' 'WARN'
    exit 4
}
