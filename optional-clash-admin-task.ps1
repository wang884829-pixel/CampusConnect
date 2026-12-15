<#
.SYNOPSIS
    【可选方案，需要主人同意】创建/删除一个“以最高权限运行 Clash Verge Rev”的计划任务。
.DESCRIPTION
    创建计划任务属于系统级改动，只有在主人明确同意后才运行。
    -Install   ：创建计划任务「CampusConnect-ClashAdmin」，以当前用户的最高权限启动 Clash Verge Rev。
                 需要在管理员 PowerShell 中运行（会弹一次 UAC）。任务没有任何触发器，不会开机或登录时自动运行。
    -Uninstall ：删除该计划任务（同样需要管理员）。
    创建后，普通权限下执行  schtasks /run /tn "CampusConnect-ClashAdmin"  即可启动管理员身份的 Clash，不再弹 UAC。
    注意：任何能以当前用户身份运行命令的程序都能触发该任务，相当于给 Clash Verge Rev 开了一个免 UAC 的管理员启动入口。
#>
param(
    [switch]$Install,
    [switch]$Uninstall,
    [string]$ClashExePath = ''
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$TaskName = 'CampusConnect-ClashAdmin'

function Test-IsElevated {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Find-ClashExe {
    if ($ClashExePath -and (Test-Path -LiteralPath $ClashExePath)) { return $ClashExePath }
    $dirs = @(
        (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Clash Verge'),
        (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Clash Verge')
    )
    $wsh = New-Object -ComObject WScript.Shell
    foreach ($d in $dirs) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        foreach ($lnk in @(Get-ChildItem -LiteralPath $d -Filter '*.lnk' -ErrorAction SilentlyContinue)) {
            if ($lnk.BaseName -match 'uninstall|卸载') { continue }
            $t = [string]$wsh.CreateShortcut($lnk.FullName).TargetPath
            if ($t -and $t -match '\.exe$' -and (Test-Path -LiteralPath $t)) { return $t }
        }
    }
    foreach ($c in @(
        (Join-Path $env:ProgramFiles 'Clash Verge\clash-verge.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Clash Verge\clash-verge.exe'),
        (Join-Path $env:LOCALAPPDATA 'Clash Verge\clash-verge.exe')
    )) { if (Test-Path -LiteralPath $c) { return $c } }
    return ''
}

if (-not ($Install -or $Uninstall)) {
    Write-Host '用法：optional-clash-admin-task.ps1 -Install   或   -Uninstall'
    exit 1
}
if (-not (Test-IsElevated)) {
    Write-Host '需要管理员权限：请右键 PowerShell 选择「以管理员身份运行」后再执行。' -ForegroundColor Yellow
    exit 1
}

if ($Uninstall) {
    schtasks.exe /delete /tn $TaskName /f
    exit $LASTEXITCODE
}

$exe = Find-ClashExe
if (-not $exe) { Write-Host '未找到 Clash Verge Rev 可执行文件，请用 -ClashExePath 指定。' -ForegroundColor Red; exit 1 }
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
Write-Host "将创建计划任务 $TaskName"
Write-Host "  运行程序: $exe"
Write-Host "  运行身份: $user（最高权限）"
$ans = Read-Host '确认创建吗？输入 Y 继续'
if ($ans -notmatch '^(y|yes)$') { Write-Host '已取消。'; exit 0 }

$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$exeXml = [Security.SecurityElement]::Escape($exe)
$wdXml = [Security.SecurityElement]::Escape((Split-Path -Parent $exe))
$xml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <Principals>
    <Principal id="Author">
      <UserId>$sid</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>false</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>false</Hidden>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$exeXml</Command>
      <WorkingDirectory>$wdXml</WorkingDirectory>
    </Exec>
  </Actions>
</Task>
"@
$xmlPath = Join-Path $env:TEMP 'CampusConnect-ClashAdmin.xml'
[IO.File]::WriteAllText($xmlPath, $xml, [Text.Encoding]::Unicode)
schtasks.exe /create /tn $TaskName /xml $xmlPath /f
if ($LASTEXITCODE -eq 0) {
    Write-Host '创建成功。之后普通权限执行：schtasks /run /tn "CampusConnect-ClashAdmin"' -ForegroundColor Green
}
exit $LASTEXITCODE
