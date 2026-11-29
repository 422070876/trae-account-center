# 在桌面创建「Trae CN 账号中心」快捷方式
# 用法：右键本文件 → 使用 PowerShell 运行；或在终端执行
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\install-shortcut.ps1

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

$vbs = Join-Path $here 'run.vbs'
if (-not (Test-Path $vbs)) { throw "找不到 run.vbs：$vbs" }

$wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
$traeExe = Join-Path $env:LOCALAPPDATA 'Programs\Trae CN\Trae CN.exe'
$icon = if (Test-Path $traeExe) { "$traeExe,0" } else { "$env:SystemRoot\System32\shell32.dll,13" }

$desktop = [Environment]::GetFolderPath('Desktop')
$lnkPath = Join-Path $desktop 'Trae CN 账号中心.lnk'

# 指向 wscript 而不是 python，这样双击不会闪黑框
$shell = New-Object -ComObject WScript.Shell
$lnk = $shell.CreateShortcut($lnkPath)
$lnk.TargetPath       = $wscript
$lnk.Arguments        = '"{0}"' -f $vbs
$lnk.WorkingDirectory = $here
$lnk.IconLocation     = $icon
$lnk.Description      = 'Trae CN 多账号登录器（可同时启动多个账号）'
$lnk.Save()

Write-Host "已创建快捷方式：$lnkPath" -ForegroundColor Green
Write-Host "双击桌面图标即可打开账号中心。"
