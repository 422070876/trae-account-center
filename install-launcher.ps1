#requires -Version 5.1
<#
在桌面创建「Trae 账号中心」快捷方式。

快捷方式不直接指向 powershell.exe，而是走 launch-hidden.vbs，
由 wscript 以「无控制台」方式拉起，双击不会闪黑框、任务栏也不会多一个终端窗口。

用法：
  powershell -NoProfile -ExecutionPolicy Bypass -File .\install-launcher.ps1
#>
param(
    [string]$Desktop = [Environment]::GetFolderPath('Desktop')
)

$launcher = Join-Path $PSScriptRoot 'trae-launcher.ps1'
$vbs      = Join-Path $PSScriptRoot 'launch-hidden.vbs'
$wscript  = Join-Path $env:SystemRoot 'System32\wscript.exe'
$icon     = Join-Path $env:LOCALAPPDATA 'Programs\Trae CN\Trae CN.exe'

if (-not (Test-Path $launcher)) { Write-Error "未找到 $launcher"; exit 1 }
if (-not (Test-Path $vbs)) { Write-Error "未找到 $vbs（无窗口启动器）"; exit 1 }

$shell = New-Object -ComObject WScript.Shell
$lnk = Join-Path $Desktop 'Trae 账号中心.lnk'
$sc = $shell.CreateShortcut($lnk)
$sc.TargetPath = $wscript
$sc.Arguments = '"' + $vbs + '" "' + $launcher + '"'
$sc.WorkingDirectory = $PSScriptRoot
$sc.WindowStyle = 1
if (Test-Path $icon) { $sc.IconLocation = "$icon,0" }
$sc.Save()
"已创建: $lnk"
"双击即可打开，不会出现控制台窗口。"
