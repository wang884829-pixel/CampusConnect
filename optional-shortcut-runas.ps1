<#
.SYNOPSIS
    【可选方案】给某个快捷方式设置/取消「以管理员身份运行」标志（.lnk 文件头 0x15 字节的 0x20 位）。
.DESCRIPTION
    例如：
      optional-shortcut-runas.ps1 -Path "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Clash Verge\Clash Verge.lnk"
      optional-shortcut-runas.ps1 -Path "...\Clash Verge.lnk" -Disable
    设置后，从这个快捷方式打开 Clash 会弹 UAC，确认后以管理员身份运行。
    只修改指定的 .lnk 文件；修改前会在同目录保存一份 .bak 备份。不改注册表。
    注意：软件升级或重装可能重建快捷方式，导致该标志丢失。
#>
param(
    [Parameter(Mandatory = $true)][string]$Path,
    [switch]$Disable
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { Write-Host "找不到文件: $Path"; exit 1 }
$bytes = [IO.File]::ReadAllBytes($Path)
if ($bytes.Length -lt 0x16) { Write-Host '文件太短，不是有效的 .lnk'; exit 1 }
$bak = $Path + '.bak'
if (-not (Test-Path -LiteralPath $bak)) { [IO.File]::WriteAllBytes($bak, $bytes); Write-Host "已备份到 $bak" }
if ($Disable) { $bytes[0x15] = $bytes[0x15] -band (-bnot 0x20) } else { $bytes[0x15] = $bytes[0x15] -bor 0x20 }
[IO.File]::WriteAllBytes($Path, $bytes)
$state = if (($bytes[0x15] -band 0x20) -ne 0) { '已开启' } else { '已关闭' }
Write-Host "「以管理员身份运行」标志：$state"
