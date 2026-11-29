#requires -Version 5.1
<#
Trae 账号中心 —— 本机双账号并行启动器（桌面窗口版）

和 WorkBuddy 账号中心最大的不同：Trae 每个账号跑在独立的 --user-data-dir 下，
所以这里不做"切换"，而是让它们同时开着；窗口只负责把状态摆清楚、一键起停。

- 列出所有已配置账号：登录态、积分余额、最早会作废的那笔积分、会话库大小
- 底部「添加账号」：填个名字 + 选个空目录就多一个号，id 自动往后排（a/b/c…）
- 一键全部启动（单个关闭走右键菜单，WM_CLOSE 等价于点 ×，不会丢未保存内容）
- 卡片右侧「积分」+「打开」：打开没开就拉起来、已开就切到前台（已在前台则不动）
- 卡片上的「积分」按钮 / 双击卡片，都能打开逐笔积分明细
- 积分与到期日直接读官方接口，不需要先签到

用法：双击桌面「Trae 账号中心」，或
  powershell -NoProfile -ExecutionPolicy Bypass -File .\trae-launcher.ps1
#>
param(
    [switch]$SelfTest,
    [string]$ShotPath,
    [string]$DetailId,
    [switch]$AddShot,
    [switch]$Mask
)

# -Mask：把真实 uid / 余额 / 到期时间换成示意值，只用来生成 README 里的截图
$script:maskMode = [bool]$Mask

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# ———————————————————— 藏掉自己的控制台 ————————————————————
function Hide-OwnConsole {
    try {
        if (-not ('TacNative' -as [type])) {
            Add-Type -Namespace TacNative -Name ConsoleApi -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@
        }
        $h = [TacNative.ConsoleApi]::GetConsoleWindow()
        if ($h -eq [IntPtr]::Zero) { return }
        $parentId = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction SilentlyContinue).ParentProcessId
        $parentName = ''
        if ($parentId) { $parentName = (Get-Process -Id $parentId -ErrorAction SilentlyContinue).ProcessName }
        if ($parentName -in @('explorer', 'wscript', 'cscript')) {
            [void][TacNative.ConsoleApi]::ShowWindow($h, 0)
        }
    } catch { }
}

if (-not $SelfTest -and -not $ShotPath) { Hide-OwnConsole }

# ———————————————————— 无窗口跑子进程 ————————————————————
function Invoke-Hidden([string]$exe, [string[]]$arguments) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $quoted = @()
    foreach ($a in $arguments) {
        if ($a -match '[\s"]') { $quoted += ('"' + ($a -replace '"', '\"') + '"') } else { $quoted += $a }
    }
    $psi.Arguments = ($quoted -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try {
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    } catch { }
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        $p.WaitForExit()
        return [pscustomobject]@{ Output = [string]$outTask.Result; Error = [string]$errTask.Result; ExitCode = $p.ExitCode }
    } catch {
        return [pscustomobject]@{ Output = ''; Error = $_.Exception.Message; ExitCode = -1 }
    }
}

# ———————————————————— 路径 & 常量 ————————————————————
$script:root   = Split-Path -Parent $MyInvocation.MyCommand.Path
$backend       = Join-Path $script:root 'trae-backend.py'
$storeDir      = Join-Path $env:LOCALAPPDATA 'TraeAccountCenter'
$configFile    = Join-Path $storeDir 'accounts.json'
$logFile       = Join-Path $storeDir 'center.log'
$traeExe       = Join-Path $env:LOCALAPPDATA 'Programs\Trae CN\Trae CN.exe'
New-Item -ItemType Directory -Path $storeDir -Force | Out-Null

# ——配色：与 WorkBuddy 账号中心同款深色——
$cBg      = [System.Drawing.Color]::FromArgb(22, 23, 27)
$cCard    = [System.Drawing.Color]::FromArgb(34, 36, 42)
$cCardCur = [System.Drawing.Color]::FromArgb(38, 44, 58)
$cText    = [System.Drawing.Color]::FromArgb(236, 237, 239)
$cMuted   = [System.Drawing.Color]::FromArgb(138, 143, 154)
$cAccent  = [System.Drawing.Color]::FromArgb(63, 123, 255)
$cGreen   = [System.Drawing.Color]::FromArgb(47, 191, 113)
$cDanger  = [System.Drawing.Color]::FromArgb(224, 108, 96)
$cBorder  = [System.Drawing.Color]::FromArgb(48, 51, 60)
$cWarn    = [System.Drawing.Color]::FromArgb(230, 176, 80)

$fontBase  = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 9
$fontSmall = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 8
$fontName  = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 10.5, ([System.Drawing.FontStyle]::Bold)
$fontTitle = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 13.5, ([System.Drawing.FontStyle]::Bold)

# ———————————————————— 找 Python ————————————————————
function Find-Python {
    $cands = @('C:\python\anaconda3\python.exe')
    $cmd = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($cmd) { $cands += $cmd.Source }
    try {
        $cands += Get-ChildItem "$env:USERPROFILE\.workbuddy\binaries\python\versions\*\python.exe" -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending | Select-Object -ExpandProperty FullName
    } catch { }
    foreach ($c in $cands) { if ($c -and (Test-Path $c)) { return $c } }
    return $null
}
$script:py = Find-Python

function Add-Log([string]$text) {
    try {
        $line = ('[{0}] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $text)
        Add-Content -Path $logFile -Value $line -Encoding UTF8
    } catch { }
}

function Invoke-Backend([string]$action, [string[]]$extra) {
    if (-not $script:py) { return [pscustomobject]@{ ok = $false; msg = '找不到 python.exe，无法读取账号数据' } }
    if (-not (Test-Path $backend)) { return [pscustomobject]@{ ok = $false; msg = "找不到 $backend" } }
    $args = @($backend, $action) + $extra
    $r = Invoke-Hidden $script:py $args
    $txt = ($r.Output).Trim()
    if (-not $txt) {
        Add-Log ("$action 无输出；stderr=" + $r.Error)
        return [pscustomobject]@{ ok = $false; msg = '后端没有返回数据' }
    }
    try { return ($txt | ConvertFrom-Json) }
    catch {
        Add-Log ("$action 解析失败：" + $txt.Substring(0, [Math]::Min(300, $txt.Length)))
        return [pscustomobject]@{ ok = $false; msg = '后端返回的不是 JSON' }
    }
}

# ———————————————————— 绘图工具 ————————————————————
function New-RoundedPath([System.Drawing.RectangleF]$rect, [float]$radius) {
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $radius * 2
    $path.AddArc($rect.X, $rect.Y, $d, $d, 180, 90)
    $path.AddArc($rect.Right - $d, $rect.Y, $d, $d, 270, 90)
    $path.AddArc($rect.Right - $d, $rect.Bottom - $d, $d, $d, 0, 90)
    $path.AddArc($rect.X, $rect.Bottom - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    return $path
}

function New-AvatarColor([string]$seed) {
    $palette = @(
        [System.Drawing.Color]::FromArgb(63, 123, 255),
        [System.Drawing.Color]::FromArgb(155, 108, 255),
        [System.Drawing.Color]::FromArgb(47, 175, 155),
        [System.Drawing.Color]::FromArgb(224, 150, 70),
        [System.Drawing.Color]::FromArgb(214, 92, 128)
    )
    $h = 0
    foreach ($ch in $seed.ToCharArray()) { $h = ($h * 31 + [int]$ch) % 100000 }
    return $palette[$h % $palette.Count]
}

function Format-Ts($epoch) {
    if (-not $epoch) { return '' }
    try {
        $base = ([datetime]'1970-01-01 00:00:00Z').ToLocalTime()
        return $base.AddSeconds([double]$epoch)
    } catch { return $null }
}

function Format-Num($v) {
    if ($null -eq $v) { return '—' }
    return ([double]$v).ToString('N2')
}

# 临期窗口天数（由后端给出，默认 7）
function Get-NearDays {
    if ($script:data -and $null -ne $script:data.nearDays) { return [int]$script:data.nearDays }
    return 7
}

# ———————————————————— 主窗体 ————————————————————
$form = New-Object System.Windows.Forms.Form
$form.Text = 'Trae 账号中心'
$form.ClientSize = New-Object System.Drawing.Size -ArgumentList 464, 690
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
$form.MaximizeBox = $false
$form.BackColor = $cBg
$form.ForeColor = $cText
$form.Font = $fontBase
try {
    if (Test-Path $traeExe) { $form.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon($traeExe) }
} catch { }

$title = New-Object System.Windows.Forms.Label
$title.Text = 'Trae 账号中心'
$title.Font = $fontTitle
$title.ForeColor = $cText
$title.Location = New-Object System.Drawing.Point -ArgumentList 18, 14
$title.Size = New-Object System.Drawing.Size -ArgumentList 260, 30
$form.Controls.Add($title)

$subtitle = New-Object System.Windows.Forms.Label
$subtitle.Text = '多账号并行 · 独立数据目录 · 积分到期提醒'
$subtitle.Font = $fontSmall
$subtitle.ForeColor = $cMuted
$subtitle.Location = New-Object System.Drawing.Point -ArgumentList 20, 44
$subtitle.Size = New-Object System.Drawing.Size -ArgumentList 320, 20
$form.Controls.Add($subtitle)

# ——顶部横幅：实例状态 + 合计——
$banner = New-Object System.Windows.Forms.Panel
$banner.Location = New-Object System.Drawing.Point -ArgumentList 16, 72
$banner.Size = New-Object System.Drawing.Size -ArgumentList 432, 84
$banner.BackColor = $cBg
$banner.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $rect = New-Object System.Drawing.RectangleF -ArgumentList 0, 0, ($s.Width - 1), ($s.Height - 1)
    $path = New-RoundedPath $rect 10
    $brush = New-Object System.Drawing.SolidBrush $cCardCur
    $g.FillPath($brush, $path)
    $pen = New-Object System.Drawing.Pen $cAccent, 1
    $g.DrawPath($pen, $path)
    $brush.Dispose(); $pen.Dispose(); $path.Dispose()
})
$form.Controls.Add($banner)

$bannerTag = New-Object System.Windows.Forms.Label
$bannerTag.Text = '实例状态'
$bannerTag.Font = $fontSmall
$bannerTag.ForeColor = $cAccent
$bannerTag.Location = New-Object System.Drawing.Point -ArgumentList 16, 12
$bannerTag.Size = New-Object System.Drawing.Size -ArgumentList 280, 18
$bannerTag.BackColor = $cCardCur
$banner.Controls.Add($bannerTag)

$bannerName = New-Object System.Windows.Forms.Label
$bannerName.Text = '读取中…'
$bannerName.Font = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 12, ([System.Drawing.FontStyle]::Bold)
$bannerName.ForeColor = $cText
$bannerName.Location = New-Object System.Drawing.Point -ArgumentList 16, 30
$bannerName.Size = New-Object System.Drawing.Size -ArgumentList 286, 26
$bannerName.BackColor = $cCardCur
$banner.Controls.Add($bannerName)

$bannerDetail = New-Object System.Windows.Forms.Label
$bannerDetail.Text = ''
$bannerDetail.Font = $fontSmall
$bannerDetail.ForeColor = $cMuted
$bannerDetail.Location = New-Object System.Drawing.Point -ArgumentList 16, 57
$bannerDetail.Size = New-Object System.Drawing.Size -ArgumentList 396, 18
$bannerDetail.BackColor = $cCardCur
$banner.Controls.Add($bannerDetail)

$listPanel = New-Object System.Windows.Forms.FlowLayoutPanel
$listPanel.Location = New-Object System.Drawing.Point -ArgumentList 16, 164
$listPanel.Size = New-Object System.Drawing.Size -ArgumentList 432, 428
$listPanel.BackColor = $cBg
$listPanel.FlowDirection = [System.Windows.Forms.FlowDirection]::TopDown
$listPanel.WrapContents = $false
$listPanel.AutoScroll = $true
$listPanel.Padding = New-Object System.Windows.Forms.Padding -ArgumentList 0, 0, 4, 0
$form.Controls.Add($listPanel)

$emptyLabel = New-Object System.Windows.Forms.Label
$emptyLabel.Text = '还没有配置账号。点「添加账号」加一个。'
$emptyLabel.ForeColor = $cMuted
$emptyLabel.Font = $fontBase
$emptyLabel.Size = New-Object System.Drawing.Size -ArgumentList 400, 40
$emptyLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft

function New-FlatButton([string]$text, [int]$x, [int]$y, [int]$w, [int]$h, [bool]$primary) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point -ArgumentList $x, $y
    $b.Size = New-Object System.Drawing.Size -ArgumentList $w, $h
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.FlatAppearance.BorderSize = if ($primary) { 0 } else { 1 }
    $b.FlatAppearance.BorderColor = $cBorder
    $b.BackColor = if ($primary) { $cAccent } else { $cCard }
    $b.ForeColor = if ($primary) { [System.Drawing.Color]::White } else { $cText }
    $b.Font = $fontBase
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.TabStop = $false
    return $b
}

$btnAdd = New-FlatButton '添加账号' 16 604 92 36 $false
$form.Controls.Add($btnAdd)

$btnStartAll = New-FlatButton '全部启动' 116 604 92 36 $true
$form.Controls.Add($btnStartAll)

$btnRefresh = New-FlatButton '刷新' 216 604 68 36 $false
$form.Controls.Add($btnRefresh)

$btnLog = New-FlatButton '日志' 292 604 68 36 $false
$form.Controls.Add($btnLog)

$btnCfg = New-FlatButton '配置' 368 604 80 36 $false
$form.Controls.Add($btnCfg)

$tip = New-Object System.Windows.Forms.ToolTip
$tip.InitialDelay = 350
$tip.ReshowDelay = 120
$tip.AutoPopDelay = 20000
$tip.ShowAlways = $true

function Add-Hint($control, [string[]]$lines) {
    if (-not $control) { return }
    $tip.SetToolTip($control, ($lines -join [Environment]::NewLine))
}

Add-Hint $btnAdd @(
    '添加一个新账号',
    '每个账号一个独立的 user-data-dir，可以同时开着、互不干扰',
    '目录不存在会自动创建；第一次打开后在客户端里登录一次即可'
)
Add-Hint $btnStartAll @(
    '把所有未运行的账号一起拉起来',
    '每个账号用各自的 --user-data-dir，两个窗口可以同时开着、互不干扰',
    '已经在跑的不会重复启动'
)
Add-Hint $btnRefresh @(
    '重新扫描进程、登录态、积分余额与临期批次',
    '只读操作：不签到、不改任何数据'
)
Add-Hint $btnLog @(
    '查看操作日志',
    '每次启动/关闭的结果、后端报错都记在这里'
)
Add-Hint $btnCfg @(
    '用记事本打开账号配置',
    '一般不用手改：加账号点「添加账号」，改备注名点卡片上的名字',
    '只有要改 dataDir 或者删账号时才需要动它'
)

$status = New-Object System.Windows.Forms.Label
$status.Text = ''
$status.Font = $fontSmall
$status.ForeColor = $cMuted
$status.Location = New-Object System.Drawing.Point -ArgumentList 18, 650
$status.Size = New-Object System.Drawing.Size -ArgumentList 430, 20
$form.Controls.Add($status)

# ———————————————————— 状态 ————————————————————
$script:busy = $false
$script:data = $null
$script:accounts = @()

function Set-Status([string]$text, [System.Drawing.Color]$color) {
    $status.Text = $text
    $status.ForeColor = if ($color) { $color } else { $cMuted }
    [System.Windows.Forms.Application]::DoEvents()
}

function Set-Busy([bool]$busy, [string]$msg) {
    $script:busy = $busy
    foreach ($b in @($btnAdd, $btnStartAll, $btnRefresh, $btnCfg)) { $b.Enabled = -not $busy }
    if ($busy -and $msg) { Set-Status $msg $cAccent }
    $form.Cursor = if ($busy) { [System.Windows.Forms.Cursors]::WaitCursor } else { [System.Windows.Forms.Cursors]::Default }
}

# ——改名：写回 accounts.json——
# ——读写 accounts.json（用无 BOM 的 UTF-8，python 那边 json.load 才不会炸）——
function Read-ConfigRaw {
    if (-not (Test-Path $configFile)) { return $null }
    try { return (Get-Content $configFile -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Write-ConfigFile($cfg) {
    try {
        $json = $cfg | ConvertTo-Json -Depth 6
        $enc = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($configFile, $json, $enc)
        return $true
    } catch {
        Add-Log ('写配置失败：' + $_.Exception.Message)
        return $false
    }
}

function Get-ConfigAccountList {
    $cfg = Read-ConfigRaw
    $list = New-Object System.Collections.ArrayList
    if ($cfg -and $cfg.accounts) {
        foreach ($a in @($cfg.accounts)) { [void]$list.Add($a) }
    } elseif ($script:accounts) {
        foreach ($a in $script:accounts) {
            [void]$list.Add([pscustomobject]@{ id = $a.id; name = $a.name; dataDir = $a.dataDir; note = '' })
        }
    }
    return , $list
}

function Save-Label([string]$id, [string]$label) {
    if (-not (Test-Path $configFile)) { return $false }
    $cfg = Read-ConfigRaw
    if (-not $cfg) { return $false }
    foreach ($a in @($cfg.accounts)) { if ($a.id -eq $id) { $a.name = $label } }
    if (Write-ConfigFile $cfg) {
        Add-Log "改名 $id -> $label"
        return $true
    }
    return $false
}

function Get-NextAccountId {
    $used = @()
    foreach ($a in $script:accounts) { $used += ([string]$a.id).ToLower() }
    foreach ($ch in [char[]]'abcdefghijklmnopqrstuvwxyz') {
        if ($used -notcontains [string]$ch) { return [string]$ch }
    }
    $n = $used.Count + 1
    while ($used -contains ('acc' + $n)) { $n++ }
    return ('acc' + $n)
}

function Get-NextDataDir {
    $base = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { $env:USERPROFILE }
    $used = @{}
    foreach ($a in $script:accounts) {
        if ($a.dataDir) { $used[([string]$a.dataDir).TrimEnd('\').ToLower()] = $true }
    }
    $n = @($script:accounts).Count + 1
    while ($true) {
        $p = Join-Path $base ('TraeCN-Account' + $n)
        if (-not $used.ContainsKey($p.TrimEnd('\').ToLower()) -and -not (Test-Path $p)) { return $p }
        $n++
    }
}

function Save-NewAccount([string]$id, [string]$name, [string]$dir) {
    $list = Get-ConfigAccountList
    foreach ($a in $list) {
        if (([string]$a.dataDir).TrimEnd('\').ToLower() -eq $dir.TrimEnd('\').ToLower()) {
            Add-Log ('add ' + $id + ' 失败：目录已被 ' + [string]$a.id + ' 占用')
            return $false
        }
        if ([string]$a.id -eq $id) {
            Add-Log ('add ' + $id + ' 失败：id 已存在')
            return $false
        }
    }
    [void]$list.Add([pscustomobject]@{ id = $id; name = $name; dataDir = $dir; note = '' })
    return (Write-ConfigFile ([pscustomobject]@{ accounts = $list.ToArray() }))
}

function Add-Account([switch]$NoModal) {
    if ($script:busy) { return }
    $newId = Get-NextAccountId
    $defName = '账号 ' + $newId.ToUpper()
    $defDir = Get-NextDataDir

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = '添加账号'
    $dlg.ClientSize = New-Object System.Drawing.Size -ArgumentList 460, 252
    $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.BackColor = $cBg; $dlg.ForeColor = $cText; $dlg.Font = $fontBase
    $dlg.ShowInTaskbar = $false

    $l1 = New-Object System.Windows.Forms.Label
    $l1.Text = '备注名（只影响这里显示，可以随时改）'
    $l1.Font = $fontSmall
    $l1.ForeColor = $cMuted
    $l1.Location = New-Object System.Drawing.Point -ArgumentList 18, 12
    $l1.Size = New-Object System.Drawing.Size -ArgumentList 420, 18
    $dlg.Controls.Add($l1)

    $tbName = New-Object System.Windows.Forms.TextBox
    $tbName.Text = $defName
    $tbName.Location = New-Object System.Drawing.Point -ArgumentList 18, 32
    $tbName.Size = New-Object System.Drawing.Size -ArgumentList 424, 26
    $tbName.BackColor = $cCard
    $tbName.ForeColor = $cText
    $tbName.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $dlg.Controls.Add($tbName)

    $l2 = New-Object System.Windows.Forms.Label
    $l2.Text = '数据目录（这个账号自己的 user-data-dir，不存在会自动创建）'
    $l2.Font = $fontSmall
    $l2.ForeColor = $cMuted
    $l2.Location = New-Object System.Drawing.Point -ArgumentList 18, 70
    $l2.Size = New-Object System.Drawing.Size -ArgumentList 420, 18
    $dlg.Controls.Add($l2)

    $tbDir = New-Object System.Windows.Forms.TextBox
    $tbDir.Text = $defDir
    $tbDir.Location = New-Object System.Drawing.Point -ArgumentList 18, 90
    $tbDir.Size = New-Object System.Drawing.Size -ArgumentList 348, 26
    $tbDir.BackColor = $cCard
    $tbDir.ForeColor = $cText
    $tbDir.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $dlg.Controls.Add($tbDir)

    $btnBrowse = New-FlatButton '浏览…' 372 90 70 26 $false
    $btnBrowse.Font = $fontSmall
    $btnBrowse.Add_Click({
        param($s, $e)
        $fb = New-Object System.Windows.Forms.FolderBrowserDialog
        $fb.Description = '选择或新建这个账号的数据目录'
        $fb.ShowNewFolderButton = $true
        $fb.SelectedPath = [Environment]::ExpandEnvironmentVariables($tbDir.Text)
        if ($fb.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $tbDir.Text = $fb.SelectedPath }
    }.GetNewClosure())
    $dlg.Controls.Add($btnBrowse)

    $tipLbl = New-Object System.Windows.Forms.Label
    $tipLbl.Text = ('新目录是空的：第一次点「打开」会像全新安装一样弹登录页，' + [Environment]::NewLine +
        '在那个客户端里登录这个账号；登录完点「刷新」，积分和登录态就能读出来了。' + [Environment]::NewLine +
        '登录态存在这个目录里，和别的账号完全隔离。')
    $tipLbl.Font = $fontSmall
    $tipLbl.ForeColor = $cMuted
    $tipLbl.Location = New-Object System.Drawing.Point -ArgumentList 18, 128
    $tipLbl.Size = New-Object System.Drawing.Size -ArgumentList 424, 56
    $dlg.Controls.Add($tipLbl)

    $ok = New-FlatButton '添加' 268 208 82 30 $true
    $ok.Add_Click({
        param($s, $e)
        $nm = $tbName.Text.Trim()
        $dr = $tbDir.Text.Trim()
        if (-not $dr) {
            [System.Windows.Forms.MessageBox]::Show('数据目录不能为空。', '添加账号', 'OK', 'Warning') | Out-Null
            return
        }
        $dr = [Environment]::ExpandEnvironmentVariables($dr)
        if (-not [System.IO.Path]::IsPathRooted($dr)) {
            [System.Windows.Forms.MessageBox]::Show('请填绝对路径，例如 D:\TraeCN-Account3。', '添加账号', 'OK', 'Warning') | Out-Null
            return
        }
        foreach ($a in $script:accounts) {
            if (-not $a.dataDir) { continue }
            if (([string]$a.dataDir).TrimEnd('\').ToLower() -eq $dr.TrimEnd('\').ToLower()) {
                [System.Windows.Forms.MessageBox]::Show(
                    ('这个目录已经被「{0}」用了。每个账号必须是独立目录，否则两个窗口会抢同一份登录态。' -f $a.name),
                    '添加账号', 'OK', 'Warning') | Out-Null
                return
            }
        }
        if (-not $nm) { $nm = '账号 ' + $newId.ToUpper() }
        $dlg.Tag = [pscustomobject]@{ Id = $newId; Name = $nm; Dir = $dr }
        $dlg.Close()
    }.GetNewClosure())
    $dlg.Controls.Add($ok)

    $cancel = New-FlatButton '取消' 358 208 82 30 $false
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.Controls.Add($cancel)
    $dlg.CancelButton = $cancel

    if ($NoModal) { $dlg.Show(); return $dlg }
    $dlg.ShowDialog() | Out-Null
    $res = $dlg.Tag
    $dlg.Dispose()
    if (-not $res) { return }

    if (-not (Save-NewAccount $res.Id $res.Name $res.Dir)) {
        Set-Status '没写进 accounts.json：目录或 id 可能被占了，点「日志」看原因' $cDanger
        return
    }
    Add-Log ('add ' + $res.Id + ' → ' + $res.Dir)
    Refresh-Data -Fast $false
    Set-Status ('已添加「{0}」。点它的「打开」启动，在客户端里登录一次再点「刷新」' -f $res.Name) $cGreen
}

function Request-Rename([string]$id) {
    if ($script:busy) { return }
    $acc = $script:accounts | Where-Object { $_.id -eq $id } | Select-Object -First 1
    if (-not $acc) { return }

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = '账号备注名'
    $dlg.ClientSize = New-Object System.Drawing.Size -ArgumentList 340, 132
    $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.BackColor = $cBg; $dlg.ForeColor = $cText; $dlg.Font = $fontBase

    $lb = New-Object System.Windows.Forms.Label
    $lb.Text = '显示名称（留空恢复默认）'
    $lb.ForeColor = $cMuted
    $lb.Location = New-Object System.Drawing.Point -ArgumentList 18, 14
    $lb.Size = New-Object System.Drawing.Size -ArgumentList 300, 18
    $dlg.Controls.Add($lb)

    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Text = [string]$acc.name
    $tb.Location = New-Object System.Drawing.Point -ArgumentList 18, 36
    $tb.Size = New-Object System.Drawing.Size -ArgumentList 304, 26
    $tb.BackColor = $cCard
    $tb.ForeColor = $cText
    $tb.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $dlg.Controls.Add($tb)

    $ok = New-FlatButton '确定' 146 76 84 30 $true
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $dlg.Controls.Add($ok)

    $cancel = New-FlatButton '取消' 238 76 84 30 $false
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.Controls.Add($cancel)
    $dlg.AcceptButton = $ok
    $dlg.CancelButton = $cancel

    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $name = $tb.Text.Trim()
        if (-not $name) { $name = '账号 ' + $id.ToUpper() }
        if (Save-Label $id $name) { Refresh-Data -Fast $true }
    }
    $dlg.Dispose()
}

# ———————————————————— 渲染 ————————————————————
function Render-Banner {
    $accs = $script:accounts
    if (-not $accs -or $accs.Count -eq 0) {
        $bannerTag.Text = '实例状态'
        $bannerName.Text = '未配置账号'
        $bannerDetail.Text = '点「添加账号」加一个，再点「打开」启动'
        return
    }
    $running = @($accs | Where-Object { $_.running }).Count
    $total = $accs.Count
    if ($running -eq 0) {
        $bannerName.Text = ('{0} 个账号都还没打开' -f $total)
        $bannerName.ForeColor = $cMuted
    } elseif ($running -eq $total) {
        $bannerName.Text = ('{0} 个账号全部运行中' -f $running)
        $bannerName.ForeColor = $cGreen
    } else {
        $bannerName.Text = ('{0} / {1} 个账号运行中' -f $running, $total)
        $bannerName.ForeColor = $cText
    }

    $bal = 0.0; $hasBal = $false
    $nearAll = 0; $nearCred = 0.0
    $riskAt = $null; $riskCred = 0.0
    $earliest = $null
    foreach ($a in $accs) {
        $c = $a.credits
        if ($c -and -not $c.error -and $null -ne $c.balance) {
            $bal += [double]$c.balance; $hasBal = $true
            $nearAll += [int]$c.nearCount
            $nearCred += [double]$c.nearCredits
            if ($c.firstAtRiskExpiry) {
                $rdt = Format-Ts $c.firstAtRiskExpiry
                if ($rdt -and (-not $riskAt -or $rdt -lt $riskAt)) {
                    $riskAt = $rdt
                    $riskCred = [double]$c.firstAtRiskCredits
                }
            }
        }
        if ($a.tokenExp) {
            $dt = Format-Ts $a.tokenExp
            if ($dt -and -not $earliest) { $earliest = $dt }
            elseif ($dt -and $dt -lt $earliest) { $earliest = $dt }
        }
    }
    $parts = @()
    if ($hasBal) { $parts += ('合计 {0} 分' -f (Format-Num $bal)) }
    if ($riskAt) {
        $parts += ('最近 {0} 到期 {1} 分' -f $riskAt.ToString('MM-dd HH:mm'), (Format-Num $riskCred))
    } else {
        $parts += '没有会过期的积分'
    }
    if ($earliest) { $parts += ('登录态最早到 ' + $earliest.ToString('MM-dd')) }
    $bannerDetail.Text = ($parts -join ' · ')
}

function New-AccountCard($acc) {
    $card = New-Object System.Windows.Forms.Panel
    $card.Size = New-Object System.Drawing.Size -ArgumentList 410, 112
    $card.Margin = New-Object System.Windows.Forms.Padding -ArgumentList 0, 0, 0, 10
    $card.BackColor = $cBg
    $running = [bool]$acc.running
    $seed = if ($acc.userId) { $acc.userId } else { [string]$acc.id }
    $avatarColor = New-AvatarColor $seed
    $name = if ($acc.name) { [string]$acc.name } else { '账号 ' + $acc.id }
    $initial = ([string]$acc.id).ToUpper()

    $card.Tag = [pscustomobject]@{
        Running = $running
        Avatar  = $avatarColor
        Initial = $initial
        Accent  = $cAccent
        Border  = $cBorder
        CardBg  = $cCard
    }

    $card.Add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
        $t = $s.Tag
        $rect = New-Object System.Drawing.RectangleF -ArgumentList 0, 0, ($s.Width - 1), ($s.Height - 1)
        $path = New-RoundedPath $rect 10
        $brush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]$t.CardBg)
        $g.FillPath($brush, $path)
        $brush.Dispose()
        $lineColor = if ($t.Running) { [System.Drawing.Color]$t.Accent } else { [System.Drawing.Color]$t.Border }
        $pen = New-Object System.Drawing.Pen -ArgumentList $lineColor, 1
        $g.DrawPath($pen, $path)
        $pen.Dispose(); $path.Dispose()

        $av = New-Object System.Drawing.RectangleF -ArgumentList 16, 34, 44, 44
        $ab = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]$t.Avatar)
        $g.FillEllipse($ab, $av)
        $ab.Dispose()
        $tf = New-Object System.Drawing.StringFormat
        $tf.Alignment = [System.Drawing.StringAlignment]::Center
        $tf.LineAlignment = [System.Drawing.StringAlignment]::Center
        $af = New-Object System.Drawing.Font -ArgumentList 'Microsoft YaHei UI', 13, ([System.Drawing.FontStyle]::Bold)
        $g.DrawString($t.Initial, $af, [System.Drawing.Brushes]::White, $av, $tf)
        $af.Dispose(); $tf.Dispose()
    })

    $nameLbl = New-Object System.Windows.Forms.Label
    $nameLbl.Text = $name
    $nameLbl.Font = $fontName
    $nameLbl.ForeColor = $cText
    $nameLbl.BackColor = $cCard
    $nameLbl.Location = New-Object System.Drawing.Point -ArgumentList 72, 14
    $nameLbl.Size = New-Object System.Drawing.Size -ArgumentList 160, 24
    $nameLbl.Cursor = [System.Windows.Forms.Cursors]::Hand
    $nameLbl.Tag = $acc.id
    $nameLbl.Add_Click({ param($s, $e) Request-Rename $s.Tag })
    Add-Hint $nameLbl @('点一下可改备注名', '只改这里的显示名，不动任何 Trae 数据')
    $card.Controls.Add($nameLbl)

    $stateLbl = New-Object System.Windows.Forms.Label
    if ($running) {
        $pidTxt = ($acc.pids -join ',')
        $stateLbl.Text = ('● 运行中 · PID {0}' -f $pidTxt)
        $stateLbl.ForeColor = $cGreen
    } else {
        # 不显示"未启动"这类状态词：按钮本身就是入口，点一下窗口就出来
        $stateLbl.Text = ''
        $stateLbl.ForeColor = $cMuted
    }
    $stateLbl.Font = $fontSmall
    $stateLbl.BackColor = $cCard
    $stateLbl.Location = New-Object System.Drawing.Point -ArgumentList 234, 18
    $stateLbl.Size = New-Object System.Drawing.Size -ArgumentList 164, 18
    $stateLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $card.Controls.Add($stateLbl)

    # 余额
    $c = $acc.credits
    $creditText = '积分待读取'
    $creditColor = $cMuted
    if ($c -and $c.error) {
        $creditText = '积分读取失败（' + [string]$c.error + '）'
        $creditColor = $cDanger
    } elseif ($c -and $null -ne $c.balance) {
        $creditText = ('余额 {0} 分' -f (Format-Num $c.balance))
        if ($null -ne $c.used -and $null -ne $c.total -and [double]$c.total -gt 0) {
            $pct = [double]$c.used / [double]$c.total * 100
            $creditText += (' · 已用 {0:N0}%' -f $pct)
        }
        $creditColor = $cText
    } elseif ($acc.loggedIn -eq $false -or ($null -eq $acc.loggedIn -and -not $acc.tokenExp)) {
        if (-not $acc.tokenExp) {
            # 全新目录、还没登录过：别写成"过期"，那是误导
            $creditText = '新账号 · 还没登录，点「打开」进客户端登录'
            $creditColor = $cMuted
        } else {
            $creditText = '登录态已过期，点「打开」重新登录'
            $creditColor = $cDanger
        }
    }

    $creditLbl = New-Object System.Windows.Forms.Label
    $creditLbl.Text = $creditText
    $creditLbl.Font = $fontSmall
    $creditLbl.ForeColor = $creditColor
    $creditLbl.BackColor = $cCard
    $creditLbl.Location = New-Object System.Drawing.Point -ArgumentList 72, 38
    $creditLbl.Size = New-Object System.Drawing.Size -ArgumentList 244, 18
    $card.Controls.Add($creditLbl)

    # 临期
    $nearText = ''
    $nearColor = $cMuted
    $nearHint = @()
    if ($c -and -not $c.error -and $null -ne $c.nearCount) {
        $nAll = [int]$c.nearCount                      # 窗口内、且还剩有余量的批次数
        $nCred = [double]$c.nearCredits                # 这些批次真会作废的积分
        $nZero = [int]$c.nearZeroLeft                  # 窗口内到期但已经用光的批次
        $nd = Get-NearDays
        $first = $null
        if ($c.firstAtRiskExpiry) { $first = Format-Ts $c.firstAtRiskExpiry }
        $firstCred = [double]$c.firstAtRiskCredits
        $firstDays = ''
        if ($first) { $firstDays = [Math]::Round((($first - (Get-Date)).TotalDays), 1) }

        if ($first) {
            # 主语永远是"最早一笔还有剩余的批次"，直接给具体时间
            $timeTxt = $first.ToString('MM-dd HH:mm')
            if ($nAll -gt 0) {
                $nearColor = $cDanger
                $nearText = ('⚠ {0} 到期 · {1} 分' -f $timeTxt, (Format-Num $firstCred))
                $nearHint = @(
                    ('最快要过期、且还有剩余的：{0} 到期，剩 {1} 分（还有 {2} 天）' -f $timeTxt, (Format-Num $firstCred), $firstDays),
                    ('{0} 天内共 {1} 笔会作废，合计 {2} 分' -f $nd, $nAll, (Format-Num $nCred)),
                    '到期即清零，用不掉就没了',
                    '剩余为 0 的批次过期不影响余额；双击卡片可逐笔核对'
                )
            } else {
                $nearColor = $cMuted
                $nearText = ('下笔 {0} · {1} 分' -f $timeTxt, (Format-Num $firstCred))
                $nearHint = @(
                    ('{0} 天内不会作废任何积分' -f $nd),
                    ('最早还有剩余的一笔：{0} 到期，剩 {1} 分（还有 {2} 天）' -f $timeTxt, (Format-Num $firstCred), $firstDays),
                    ('窗口内到期但已用光的批次：{0} 笔，剩余为 0，无损失' -f $nZero),
                    '扣减按过期时间从早到晚（FIFO），先到期的先被吃掉'
                )
            }
        } else {
            $nearText = '没有会过期的积分'
            $nearHint = @('所有批次的剩余都是 0，或没有可用的积分批次')
        }
    }
    $nearLbl = New-Object System.Windows.Forms.Label
    $nearLbl.Text = $nearText
    $nearLbl.Font = $fontSmall
    $nearLbl.ForeColor = $nearColor
    $nearLbl.BackColor = $cCard
    $nearLbl.Location = New-Object System.Drawing.Point -ArgumentList 72, 57
    $nearLbl.Size = New-Object System.Drawing.Size -ArgumentList 244, 18
    if ($nearHint.Count -gt 0) { Add-Hint $nearLbl $nearHint }
    $card.Controls.Add($nearLbl)

    # 元信息
    $uid = if ($acc.userId) { [string]$acc.userId } else { '未登录' }
    if ($uid.Length -gt 8) { $uid = $uid.Substring(0, 8) }
    $dbMb = 0
    if ($acc.dbSize) { $dbMb = [Math]::Round([double]$acc.dbSize / 1MB, 1) }
    $expTxt = if ($acc.userId) { '登录态未知' } else { '待首次登录' }
    if ($acc.tokenExp) {
        $dt = Format-Ts $acc.tokenExp
        if ($dt) {
            if ($dt -lt (Get-Date)) { $expTxt = '登录态已过期' }
            else { $expTxt = '有效至 ' + $dt.ToString('MM-dd') }
        }
    }
    $metaLbl = New-Object System.Windows.Forms.Label
    $metaLbl.Text = ('uid {0} · 会话库 {1} MB · {2}' -f $uid, $dbMb, $expTxt)
    $metaLbl.Font = $fontSmall
    $metaLbl.ForeColor = $cMuted
    $metaLbl.BackColor = $cCard
    $metaLbl.Location = New-Object System.Drawing.Point -ArgumentList 72, 76
    $metaLbl.Size = New-Object System.Drawing.Size -ArgumentList 244, 16
    $card.Controls.Add($metaLbl)

    # 右侧动作：上「积分」看明细，下「启动/打开」
    $creditBtn = New-FlatButton '积分' 322 42 76 26 $false
    $creditBtn.Font = $fontSmall
    $creditBtn.Tag = [pscustomobject]@{ Id = $acc.id; Name = $name }
    Add-Hint $creditBtn @(
        ('查看「{0}」的积分明细' -f $name),
        '每笔批次：到期时间、剩余量、总额、状态',
        '剩余 = 总额 − 已用，扣减按到期日从早到晚'
    )
    $creditBtn.Add_Click({
        param($s, $e)
        if ($script:busy) { return }
        $acc2 = $script:accounts | Where-Object { $_.id -eq $s.Tag.Id } | Select-Object -First 1
        if (-not $acc2) { return }
        Show-CreditsDetail $acc2
    })
    $card.Controls.Add($creditBtn)

    # 一颗按钮搞定：没开就拉起来，已开就切到前台
    $btn = New-FlatButton '打开' 322 72 76 32 $true
    $btn.Tag = [pscustomobject]@{ Id = $acc.id; Name = $name }
    Add-Hint $btn @(
        ('打开「{0}」的窗口' -f $name),
        '还没启动 → 用该账号自己的数据目录拉起一个独立实例',
        '已经开着 → 直接切到前台；被挡住或最小化了会先还原'
    )
    $btn.Add_Click({
        param($s, $e)
        $t = $s.Tag
        if ($script:busy) { return }
        Open-Account $t.Id $t.Name
    })
    $card.Controls.Add($btn)

    # 右键 → 关闭（唯一关掉单个账号的入口，避免误点）
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $mi = New-Object System.Windows.Forms.ToolStripMenuItem
    $mi.Text = $(if ($running) { '关闭这个账号' } else { '启动这个账号' })
    $mi.Add_Click({
        param($s, $e)
        if ($script:busy) { return }
        if ($running) { Stop-Account $acc.id $name } else { Start-Account $acc.id $name }
    }.GetNewClosure())
    $mi.Enabled = $true
    [void]$menu.Items.Add($mi)
    $card.ContextMenuStrip = $menu
    foreach ($child in $card.Controls) {
        if ($child -is [System.Windows.Forms.Label]) { $child.ContextMenuStrip = $menu }
    }

    # 双击卡片任意空白处 → 查看每笔积分明细
    $openDetail = {
        param($s, $e)
        Show-CreditsDetail $acc
    }.GetNewClosure()
    $card.Add_DoubleClick($openDetail)
    foreach ($child in $card.Controls) {
        if ($child -is [System.Windows.Forms.Label]) { $child.Add_DoubleClick($openDetail) }
    }
    Add-Hint $card @('双击查看每笔积分明细', '列出每笔批次的到期时间、剩余量、总额与状态')

    return $card
}

# ———————————————————— 积分明细窗口 ————————————————————
function Show-CreditsDetail($acc, [switch]$NoModal) {
    $name = if ($acc.name) { [string]$acc.name } else { '账号 ' + $acc.id }
    $d = Invoke-Backend 'credits' @('--id', [string]$acc.id)
    if (-not $d.ok) {
        $msg = if ($d.msg) { [string]$d.msg } elseif ($d.error) { [string]$d.error } else { '读取失败' }
        [System.Windows.Forms.MessageBox]::Show($msg, $name, 'OK', 'Warning') | Out-Null
        return
    }

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = ('{0} · 积分明细' -f $name)
    $dlg.ClientSize = New-Object System.Drawing.Size -ArgumentList 470, 540
    $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.BackColor = $cBg
    $dlg.ForeColor = $cText
    $dlg.Font = $fontBase

    $rows = @($d.rows)
    $nd = 7
    if ($null -ne $d.nearDays) { $nd = [int]$d.nearDays }
    $liveRows = @($rows | Where-Object { -not $_.expired })
    $leftRows = @($liveRows | Where-Object { [double]$_.left -gt 0 })
    $riskRows = @($leftRows | Where-Object { [double]$_.days -le $nd })

    $t1 = New-Object System.Windows.Forms.Label
    $t1.Text = ('余额 {0} 分' -f (Format-Num $d.balance))
    $t1.Font = $fontTitle
    $t1.ForeColor = $cText
    $t1.BackColor = $cBg
    $t1.Location = New-Object System.Drawing.Point -ArgumentList 18, 14
    $t1.Size = New-Object System.Drawing.Size -ArgumentList 220, 30
    $dlg.Controls.Add($t1)

    $firstLive = $leftRows | Select-Object -First 1
    $sumTxt = ''
    if ($firstLive) {
        $fdt = Format-Ts $firstLive.end
        if ($fdt) {
            $fd = [Math]::Round((($fdt - (Get-Date)).TotalDays), 1)
            $sumTxt = ('最近 {0} 到期 · 剩 {1} 分（还有 {2} 天）' -f $fdt.ToString('MM-dd HH:mm'), (Format-Num $firstLive.left), $fd)
        }
    }
    if (-not $sumTxt) { $sumTxt = '没有会过期的积分' }
    $t2 = New-Object System.Windows.Forms.Label
    $t2.Text = $sumTxt
    $t2.Font = $fontBase
    $t2.ForeColor = $(if ($riskRows.Count -gt 0) { $cDanger } else { $cMuted })
    $t2.BackColor = $cBg
    $t2.Location = New-Object System.Drawing.Point -ArgumentList 18, 44
    $t2.Size = New-Object System.Drawing.Size -ArgumentList 434, 20
    $dlg.Controls.Add($t2)

    $t3 = New-Object System.Windows.Forms.Label
    $t3.Text = ('共 {0} 笔：{1} 笔还有剩余（合计 {2} 分），{3} 笔已用光' -f `
        $rows.Count, $leftRows.Count, (Format-Num $d.liveLeft), ($rows.Count - $leftRows.Count))
    $t3.Font = $fontSmall
    $t3.ForeColor = $cMuted
    $t3.BackColor = $cBg
    $t3.Location = New-Object System.Drawing.Point -ArgumentList 18, 64
    $t3.Size = New-Object System.Drawing.Size -ArgumentList 434, 18
    $dlg.Controls.Add($t3)

    # 按来源汇总：会员积分 / 每月登录 / 每日签到 / 平台活动，没这个来源就不出现
    $grpParts = @()
    foreach ($g in @($d.groups)) {
        if ($null -eq $g) { continue }
        $gl = [double]$g.left
        $gt = [double]$g.limit
        $grpParts += ('{0} {1:N0}/{2:N0}' -f [string]$g.short, $gl, $gt)
    }
    $t4 = New-Object System.Windows.Forms.Label
    $t4.Text = $(if ($grpParts.Count -gt 0) { $grpParts -join ' · ' } else { '' })
    $t4.Font = $fontSmall
    $t4.ForeColor = $cText
    $t4.BackColor = $cBg
    $t4.Location = New-Object System.Drawing.Point -ArgumentList 18, 84
    $t4.Size = New-Object System.Drawing.Size -ArgumentList 434, 18
    $dlg.Controls.Add($t4)

    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Location = New-Object System.Drawing.Point -ArgumentList 18, 108
    $grid.Size = New-Object System.Drawing.Size -ArgumentList 434, 340
    $grid.BackgroundColor = $cCard
    $grid.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $grid.GridColor = $cBorder
    $grid.CellBorderStyle = [System.Windows.Forms.DataGridViewCellBorderStyle]::SingleHorizontal
    $grid.RowHeadersVisible = $false
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.AllowUserToResizeRows = $false
    $grid.ReadOnly = $true
    $grid.MultiSelect = $false
    $grid.SelectionMode = [System.Windows.Forms.DataGridViewSelectionMode]::FullRowSelect
    $grid.AutoSizeColumnsMode = [System.Windows.Forms.DataGridViewAutoSizeColumnsMode]::Fill
    $grid.EnableHeadersVisualStyles = $false
    $grid.ColumnHeadersHeight = 28
    $grid.RowTemplate.Height = 24
    $grid.DefaultCellStyle.BackColor = $cCard
    $grid.DefaultCellStyle.ForeColor = $cText
    $grid.DefaultCellStyle.SelectionBackColor = $cCardCur
    $grid.DefaultCellStyle.SelectionForeColor = $cText
    $grid.DefaultCellStyle.Font = $fontSmall
    $grid.ColumnHeadersDefaultCellStyle.BackColor = $cCard
    $grid.ColumnHeadersDefaultCellStyle.ForeColor = $cMuted
    $grid.ColumnHeadersDefaultCellStyle.Font = $fontSmall
    $grid.ColumnHeadersDefaultCellStyle.SelectionBackColor = $cCard

    foreach ($col in @(
        @{ N = '到期'; W = 112 },
        @{ N = '剩余'; W = 70 },
        @{ N = '总额'; W = 60 },
        @{ N = '来源'; W = 58 },
        @{ N = '状态'; W = 92 }
    )) {
        $c = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
        $c.HeaderText = $col.N
        $c.FillWeight = $col.W
        $c.SortMode = [System.Windows.Forms.DataGridViewColumnSortMode]::NotSortable
        [void]$grid.Columns.Add($c)
    }
    $grid.Columns[1].DefaultCellStyle.Alignment = [System.Windows.Forms.DataGridViewContentAlignment]::MiddleRight
    $grid.Columns[2].DefaultCellStyle.Alignment = [System.Windows.Forms.DataGridViewContentAlignment]::MiddleRight

    foreach ($r in $rows) {
        $dt = Format-Ts $r.end
        $whenTxt = if ($dt) { $dt.ToString('MM-dd HH:mm') } else { '—' }
        $left = [double]$r.left
        $days = $r.days
        if ($r.expired) { $state = '已过期' }
        elseif ($left -le 0) { $state = '已用光' }
        elseif ($null -ne $days -and $days -le $nd) { $state = ('{0} 天内作废' -f $nd) }
        else { $state = '有效' }
        $gs = if ($r.groupShort) { [string]$r.groupShort } else { [string]$r.group }
        $i = $grid.Rows.Add($whenTxt, (Format-Num $left), (Format-Num $r.limit), $gs, $state)
        $row = $grid.Rows[$i]
        $row.Cells[3].ToolTipText = ('{0} · {1}' -f [string]$r.group, [string]$r.desc)
        if ($r.expired -or $left -le 0) {
            $row.DefaultCellStyle.ForeColor = $cMuted
        } elseif ($null -ne $days -and $days -le $nd) {
            $row.DefaultCellStyle.ForeColor = $cDanger
        } else {
            $row.DefaultCellStyle.ForeColor = $cText
        }
    }
    $dlg.Controls.Add($grid)

    $foot = New-Object System.Windows.Forms.Label
    $foot.Text = '灰色行 = 已用光，过期不影响余额。会员/登录是整笔额度，签到一天一笔。'
    $foot.Font = $fontSmall
    $foot.ForeColor = $cMuted
    $foot.BackColor = $cBg
    $foot.Location = New-Object System.Drawing.Point -ArgumentList 18, 452
    $foot.Size = New-Object System.Drawing.Size -ArgumentList 330, 30
    $dlg.Controls.Add($foot)

    $close = New-FlatButton '关闭' 356 462 96 30 $false
    $close.Add_Click({ param($s, $e) $dlg.Close() }.GetNewClosure())
    $dlg.Controls.Add($close)
    $dlg.CancelButton = $close

    if ($NoModal) { $dlg.Show(); return $dlg }
    [void]$dlg.ShowDialog($form)
}

function Render-List {
    $listPanel.SuspendLayout()
    $listPanel.Controls.Clear()
    if (-not $script:accounts -or $script:accounts.Count -eq 0) {
        $listPanel.Controls.Add($emptyLabel)
    } else {
        foreach ($acc in $script:accounts) { $listPanel.Controls.Add((New-AccountCard $acc)) }
    }
    $listPanel.ResumeLayout()
}

function Render-All {
    Render-Banner
    Render-List
}

# ———————————————————— 脱敏 ————————————————————
function Mask-AccountList {
    # 只替换"能认出是谁、剩多少"的字段，其余照旧，界面看起来仍是真实形态
    $demo = @(
        @{ Uid = '1200887755332211'; Db = 42.0; Bal = 3200.00; Used = 2100; Total = 5300; Near = 1; NearCred = 120.00; First = 120.00; Exp = 20; RiskDays = 3 },
        @{ Uid = '3700998844221133'; Db = 8.0;  Bal = 1800.00; Used = 600;  Total = 2400; Near = 0; NearCred = 0.00;   First = 60.00;  Exp = 18; RiskDays = 5 }
    )
    for ($i = 0; $i -lt $script:accounts.Count; $i++) {
        $a = $script:accounts[$i]
        $m = $demo[[Math]::Min($i, $demo.Count - 1)]
        $risk = (Get-Date).Date.AddDays([int]$m.RiskDays).AddHours(8)
        $exp = (Get-Date).Date.AddDays([int]$m.Exp)
        try {
            $a.userId = $m.Uid
            $a.dbSize = [long]($m.Db * 1MB)
            $a.tokenExp = ([DateTimeOffset]$exp).ToUnixTimeSeconds()
            $a.credits = [pscustomobject]@{
                balance           = $m.Bal
                used              = $m.Used
                total             = $m.Total
                nearCount         = $m.Near
                nearCredits       = $m.NearCred
                nearZeroLeft      = 0
                firstAtRiskExpiry = ([DateTimeOffset]$risk).ToUnixTimeSeconds()
                firstAtRiskCredits = $m.First
            }
        } catch { Add-Log ('脱敏失败：' + $_.Exception.Message) }
    }
}

# ———————————————————— 数据刷新 ————————————————————
function Refresh-Data([bool]$Fast) {
    Set-Busy $true '正在读取账号状态…'
    try {
        $extra = @()
        if ($Fast) { $extra = @('--fast') }
        $d = Invoke-Backend 'status' $extra
        if (-not $d.ok) {
            Set-Status ([string]$d.msg) $cDanger
            return
        }
        $script:data = $d
        $script:accounts = @($d.accounts)
        if ($script:maskMode) { Mask-AccountList }
        Render-All
        $run = [int]$d.running
        $cnt = [int]$d.total
        if ($Fast) {
            Set-Status ('{0} 个账号 · {1} 个运行中（正在读取积分…）' -f $cnt, $run) $cMuted
        } else {
            Set-Status ('{0} 个账号 · {1} 个运行中 · 更新于 {2}' -f $cnt, $run, (Get-Date).ToString('HH:mm:ss')) $cMuted
        }
    } finally {
        Set-Busy $false
    }
}

# ———————————————————— 动作 ————————————————————
function Open-Account([string]$id, [string]$name) {
    # 一个入口：先试着切到前台；没在跑就直接拉起来
    if ($script:busy) { return }
    $r = $null
    $script:busy = $true
    try {
        $r = Invoke-Backend 'activate' @('--id', $id)
        Add-Log ('open ' + $id + ' → ' + [string]$r.state + ' ' + [string]$r.msg)
        if ([string]$r.state -eq 'no_window') {
            # 进程在、窗口还在初始化：等一下再抢一次前台
            Start-Sleep -Milliseconds 1500
            $r = Invoke-Backend 'activate' @('--id', $id)
            Add-Log ('open ' + $id + ' → retry ' + [string]$r.state)
        }
    } finally {
        $script:busy = $false
    }

    if (-not $r -or [string]$r.state -eq 'not_running') {
        Start-Account $id $name
        return
    }

    $msg = ''
    $color = $cMuted
    switch ([string]$r.state) {
        'already' {
            $msg = ('「{0}」已经是最前面了' -f $name)
            $color = $cMuted
        }
        'activated' {
            $msg = [string]$r.msg
            $color = $(if ($r.isFront) { $cGreen } else { $cWarn })
        }
        'no_window' {
            $msg = ('「{0}」还在启动，窗口出来后会自己到前面' -f $name)
            $color = $cWarn
        }
        default {
            $msg = [string]$r.msg
            $color = $(if ($r.ok) { $cMuted } else { $cDanger })
        }
    }
    if (-not $r.ok) { Refresh-Data -Fast $true }
    Set-Status $msg $color
}

function Start-Account([string]$id, [string]$name) {
    Set-Busy $true ('正在启动「{0}」…' -f $name)
    try {
        $r = Invoke-Backend 'start' @('--id', $id)
        Add-Log ('start ' + $id + ' → ' + [string]$r.msg)
        Set-Status ([string]$r.msg) $(if ($r.ok) { $cGreen } else { $cDanger })
    } finally {
        Set-Busy $false
    }
    Start-Sleep -Milliseconds 1200
    Refresh-Data -Fast $true
}

function Stop-Account([string]$id, [string]$name) {
    Set-Busy $true ('正在关闭「{0}」（会先等它自己退出）…' -f $name)
    try {
        $r = Invoke-Backend 'stop' @('--id', $id)
        Add-Log ('stop ' + $id + ' → ' + [string]$r.msg)
        Set-Status ([string]$r.msg) $(if ($r.ok) { $cGreen } else { $cDanger })
    } finally {
        Set-Busy $false
    }
    Refresh-Data -Fast $true
}

function Start-All {
    $todo = @($script:accounts | Where-Object { -not $_.running })
    if ($todo.Count -eq 0) {
        Set-Status '所有账号都已经在运行了' $cMuted
        return
    }
    Set-Busy $true ('正在启动 {0} 个实例…' -f $todo.Count)
    try {
        $r = Invoke-Backend 'start' @('--id', 'all')
        Add-Log ('start all → ' + [string]$r.msg)
        Set-Status ([string]$r.msg) $(if ($r.ok) { $cGreen } else { $cDanger })
    } finally {
        Set-Busy $false
    }
    Start-Sleep -Milliseconds 1800
    Refresh-Data -Fast $true
}

function Show-Log {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = '操作日志'
    $dlg.ClientSize = New-Object System.Drawing.Size -ArgumentList 620, 420
    $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
    $dlg.BackColor = $cBg; $dlg.ForeColor = $cText; $dlg.Font = $fontBase

    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Multiline = $true
    $tb.ReadOnly = $true
    $tb.ScrollBars = [System.Windows.Forms.ScrollBars]::Both
    $tb.WordWrap = $false
    $tb.Location = New-Object System.Drawing.Point -ArgumentList 14, 14
    $tb.Size = New-Object System.Drawing.Size -ArgumentList 592, 348
    $tb.BackColor = $cCard
    $tb.ForeColor = $cText
    $tb.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $tb.Font = New-Object System.Drawing.Font -ArgumentList 'Consolas', 9
    if (Test-Path $logFile) {
        $txt = Get-Content $logFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
        if ($txt) { $tb.Text = $txt }
    } else { $tb.Text = '（还没有日志）' }
    $tb.SelectionStart = $tb.Text.Length
    $tb.ScrollToCaret()
    $dlg.Controls.Add($tb)

    $open = New-FlatButton '打开文件' 14 372 100 32 $false
    $open.Add_Click({ Start-Process notepad.exe $logFile })
    $dlg.Controls.Add($open)

    $clear = New-FlatButton '清空' 122 372 80 32 $false
    $clear.Add_Click({
        param($s, $e)
        try { Set-Content -Path $logFile -Value '' -Encoding UTF8; $tb.Text = '' } catch { }
    })
    $dlg.Controls.Add($clear)

    $close = New-FlatButton '关闭' 526 372 80 32 $true
    $close.Add_Click({ param($s, $e) $dlg.Close() })
    $dlg.Controls.Add($close)

    [void]$dlg.ShowDialog()
    $dlg.Dispose()
}

# ———————————————————— 绑定 ————————————————————
$btnAdd.Add_Click({ if (-not $script:busy) { Add-Account } })
$btnStartAll.Add_Click({ if (-not $script:busy) { Start-All } })
$btnRefresh.Add_Click({ if (-not $script:busy) { Refresh-Data -Fast $false } })
$btnLog.Add_Click({ if (-not $script:busy) { Show-Log } })
$btnCfg.Add_Click({
    if (-not (Test-Path $configFile)) {
        # 让后端生成默认配置
        [void](Invoke-Backend 'status' @('--fast'))
    }
    try { Start-Process notepad.exe $configFile } catch { Set-Status "打不开配置：$configFile" $cDanger }
})

# 每 30 秒轻量刷新一次运行状态（只看进程，不查积分，几乎不耗资源）
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 30000
$timer.Add_Tick({
    if ($script:busy) { return }
    $d = Invoke-Backend 'status' @('--fast')
    if (-not $d.ok) { return }
    $oldRun = (@($script:accounts | Where-Object { $_.running })).Count
    $newRun = [int]$d.running
    if ($oldRun -ne $newRun) {
        $script:accounts = @($d.accounts)
        if ($script:maskMode) { Mask-AccountList }
        Render-All
        Set-Status ('实例状态已更新：{0} 个运行中' -f $newRun) $cMuted
    }
})

# ———————————————————— 启动 ————————————————————
$form.Add_Shown({
    Start-Sleep -Milliseconds 60
    Refresh-Data -Fast $true      # 秒出界面
    [System.Windows.Forms.Application]::DoEvents()
    Refresh-Data -Fast $false     # 再补积分（约 1~5 秒）
    $timer.Start()
})
$form.Add_FormClosed({ $timer.Stop() })

if ($ShotPath) {
    # 自测用：显示窗口、等数据、截图、退出
    $form.Add_Shown({
        $script:shotTimer = New-Object System.Windows.Forms.Timer
        $script:shotTimer.Interval = 7000
        $script:shotTimer.Add_Tick({
            param($s, $e)
            $s.Stop()
            try {
                if ($DetailId -or $AddShot) {
                    $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
                    $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
                    $g = [System.Drawing.Graphics]::FromImage($bmp)
                    $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
                } else {
                    # 只截客户区：窗口边框是半透明的，整窗截会透出背后的桌面
                    $org = $form.PointToScreen([System.Drawing.Point]::Empty)
                    $bmp = New-Object System.Drawing.Bitmap $form.ClientSize.Width, $form.ClientSize.Height
                    $g = [System.Drawing.Graphics]::FromImage($bmp)
                    $g.CopyFromScreen($org, [System.Drawing.Point]::Empty, $form.ClientSize)
                }
                $bmp.Save($ShotPath, [System.Drawing.Imaging.ImageFormat]::Png)
                $g.Dispose(); $bmp.Dispose()
            } catch { }
            $form.Close()
        })
        if ($DetailId -or $AddShot) {
            # 自测明细/添加账号窗口：先开窗口，再截全屏
            $script:shotTimer.Interval = 12000
            $script:detailTimer = New-Object System.Windows.Forms.Timer
            $script:detailTimer.Interval = 4000
            $script:detailTimer.Add_Tick({
                param($s, $e)
                $s.Stop()
                if ($AddShot) { $script:dlg = Add-Account -NoModal; return }
                $acc = $script:accounts | Where-Object { $_.id -eq $DetailId } | Select-Object -First 1
                if ($acc) { $script:dlg = Show-CreditsDetail $acc -NoModal }
            })
            $script:detailTimer.Start()
        }
        $script:shotTimer.Start()
    })
}

[void]$form.ShowDialog()