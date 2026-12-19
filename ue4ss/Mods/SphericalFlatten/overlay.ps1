#requires -Version 5.1
# Astroneer 连续等高球面整平插件 - 零侵入鼠标穿透顶置状态浮窗
# 只读同目录下的 status.txt，绝不注入游戏进程、绝不抢焦点、完全鼠标穿透。

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# 防多开互斥锁
$mutexName = 'Global\AstroneerSphericalFlattenOverlay'
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, $mutexName, [ref]$createdNew)
if (-not $createdNew) {
    exit 0
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class OverlayNative {
    public const int GWL_EXSTYLE = -20;
    public const int WS_EX_LAYERED = 0x00080000;
    public const int WS_EX_TRANSPARENT = 0x00000020;
    public const int WS_EX_TOPMOST = 0x00000008;
    public const int WS_EX_TOOLWINDOW = 0x00000080;
    public const int WS_EX_NOACTIVATE = 0x08000000;
    public static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
    public const uint SWP_NOMOVE = 0x0002;
    public const uint SWP_NOSIZE = 0x0001;
    public const uint SWP_NOACTIVATE = 0x0010;
    public const uint SWP_SHOWWINDOW = 0x0040;

    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW", SetLastError = true)]
    public static extern IntPtr GetWindowLongPtr64(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW", SetLastError = true)]
    public static extern IntPtr SetWindowLongPtr64(IntPtr hWnd, int nIndex, IntPtr dwNewLong);

    [DllImport("user32.dll", EntryPoint = "GetWindowLongW", SetLastError = true)]
    public static extern int GetWindowLong32(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongW", SetLastError = true)]
    public static extern int SetWindowLong32(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    public static void MakeClickThroughTopMost(IntPtr hWnd) {
        int extra = WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE;
        if (IntPtr.Size == 8) {
            long cur = GetWindowLongPtr64(hWnd, GWL_EXSTYLE).ToInt64();
            SetWindowLongPtr64(hWnd, GWL_EXSTYLE, new IntPtr(cur | extra));
        } else {
            int cur = GetWindowLong32(hWnd, GWL_EXSTYLE);
            SetWindowLong32(hWnd, GWL_EXSTYLE, cur | extra);
        }
        SetWindowPos(hWnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
    }
}
'@

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$statusPath = Join-Path $scriptDir 'status.txt'

# 状态缓存
$state = [ordered]@{
    enabled     = $false
    locked      = $false
    radius_m    = ''
    eventText   = '等待游戏启动或按 Insert 开启'
    lastWrite   = [DateTime]::MinValue
    eventUntil  = [DateTime]::UtcNow.AddSeconds(3.0)
    highlight   = $false
    borderColor = [System.Drawing.Color]::FromArgb(95, 110, 128)
}

# 创建无边框半透明顶置窗体
$form = New-Object System.Windows.Forms.Form
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$form.TopMost = $true
$form.ShowInTaskbar = $false
$form.BackColor = [System.Drawing.Color]::FromArgb(20, 24, 30)
$form.Opacity = 0.86
$form.Width = 430
$form.Height = 36
# 通过反射开启 DoubleBuffered，防止直接赋值受保护属性报错
$dbProp = $form.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic')
if ($dbProp) { $dbProp.SetValue($form, $true, $null) }

# 字体
$fontMain = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
$fontSub  = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5, [System.Drawing.FontStyle]::Regular)

# 主状态行
$lblMain = New-Object System.Windows.Forms.Label
$lblMain.AutoSize = $false
$lblMain.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$lblMain.Location = New-Object System.Drawing.Point(10, 6)
$lblMain.Size = New-Object System.Drawing.Size(410, 24)
$lblMain.Font = $fontMain
$lblMain.ForeColor = [System.Drawing.Color]::FromArgb(215, 222, 232)
$lblMain.BackColor = [System.Drawing.Color]::Transparent
$form.Controls.Add($lblMain)

# 临时事件提示行（变化后显示 2.5 秒自动收起）
$lblEvent = New-Object System.Windows.Forms.Label
$lblEvent.AutoSize = $false
$lblEvent.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$lblEvent.Location = New-Object System.Drawing.Point(10, 31)
$lblEvent.Size = New-Object System.Drawing.Size(410, 20)
$lblEvent.Font = $fontSub
$lblEvent.ForeColor = [System.Drawing.Color]::FromArgb(190, 215, 240)
$lblEvent.BackColor = [System.Drawing.Color]::Transparent
$lblEvent.Visible = $false
$form.Controls.Add($lblEvent)

function Update-RoundedRegion {
    $r = 10
    $w = $form.Width
    $h = $form.Height
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $path.AddArc(0, 0, $r * 2, $r * 2, 180, 90)
    $path.AddArc($w - $r * 2, 0, $r * 2, $r * 2, 270, 90)
    $path.AddArc($w - $r * 2, $h - $r * 2, $r * 2, $r * 2, 0, 90)
    $path.AddArc(0, $h - $r * 2, $r * 2, $r * 2, 90, 90)
    $path.CloseFigure()
    $old = $form.Region
    $form.Region = New-Object System.Drawing.Region($path)
    if ($old) { $old.Dispose() }
    $path.Dispose()
}

function Center-Top {
    $screen = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $form.Location = New-Object System.Drawing.Point([int](($screen.Width - $form.Width) / 2), 12)
}

function Refresh-OverlayUI {
    $now = [DateTime]::UtcNow
    $showEvent = ($now -lt $state.eventUntil) -and (-not [string]::IsNullOrWhiteSpace($state.eventText))

    if ($state.enabled) {
        if ($state.locked -and -not [string]::IsNullOrWhiteSpace($state.radius_m)) {
            $lblMain.Text = "● 球面整平：开 [Insert]   |   已锁高：$($state.radius_m) m [Home]"
            $lblMain.ForeColor = [System.Drawing.Color]::FromArgb(120, 235, 255)
            $state.borderColor = [System.Drawing.Color]::FromArgb(70, 195, 230)
            $form.Width = 450
        } else {
            $lblMain.Text = "● 球面整平：开 [Insert]   |   海拔：自动 [Home]"
            $lblMain.ForeColor = [System.Drawing.Color]::FromArgb(115, 240, 150)
            $state.borderColor = [System.Drawing.Color]::FromArgb(70, 200, 115)
            $form.Width = 410
        }
    } else {
        if ($state.locked -and -not [string]::IsNullOrWhiteSpace($state.radius_m)) {
            $lblMain.Text = "球面整平：关 [Insert]   |   已锁高：$($state.radius_m) m [Home]"
            $lblMain.ForeColor = [System.Drawing.Color]::FromArgb(225, 205, 145)
            $state.borderColor = [System.Drawing.Color]::FromArgb(165, 145, 90)
            $form.Width = 440
        } else {
            $lblMain.Text = "球面整平：关 [Insert]   |   海拔：自动 [Home]"
            $lblMain.ForeColor = [System.Drawing.Color]::FromArgb(205, 212, 222)
            $state.borderColor = [System.Drawing.Color]::FromArgb(95, 110, 128)
            $form.Width = 400
        }
    }

    $lblMain.Size = New-Object System.Drawing.Size(($form.Width - 20), 24)
    $lblEvent.Size = New-Object System.Drawing.Size(($form.Width - 20), 20)

    if ($showEvent) {
        $lblEvent.Text = $state.eventText
        $lblEvent.Visible = $true
        $form.Height = 56
        $state.highlight = $true
    } else {
        $lblEvent.Visible = $false
        $form.Height = 36
        $state.highlight = $false
    }

    Center-Top
    Update-RoundedRegion
    $form.Invalidate()
}

# 自绘细边框，状态刚变化时高亮
$form.Add_Paint({
    param($sender, $e)
    $penWidth = if ($state.highlight) { 2.0 } else { 1.0 }
    $pen = New-Object System.Drawing.Pen($state.borderColor, $penWidth)
    $rect = New-Object System.Drawing.Rectangle(1, 1, ($form.Width - 3), ($form.Height - 3))
    $e.Graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $r = 9
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $path.AddArc($rect.X, $rect.Y, $r * 2, $r * 2, 180, 90)
    $path.AddArc($rect.Right - $r * 2, $rect.Y, $r * 2, $r * 2, 270, 90)
    $path.AddArc($rect.Right - $r * 2, $rect.Bottom - $r * 2, $r * 2, $r * 2, 0, 90)
    $path.AddArc($rect.X, $rect.Bottom - $r * 2, $r * 2, $r * 2, 90, 90)
    $path.CloseFigure()
    $e.Graphics.DrawPath($pen, $path)
    $path.Dispose()
    $pen.Dispose()
})

function Read-StatusFile([bool]$triggerPopup) {
    if (-not (Test-Path -LiteralPath $statusPath)) {
        return
    }
    try {
        $item = Get-Item -LiteralPath $statusPath -ErrorAction Stop
        if ($item.LastWriteTimeUtc -eq $state.lastWrite) {
            return
        }
        $state.lastWrite = $item.LastWriteTimeUtc
        $fs = $null
        $sr = $null
        try {
            $fs = New-Object System.IO.FileStream($statusPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
            $text = $sr.ReadToEnd()
        } finally {
            if ($sr) { $sr.Dispose() }
            if ($fs) { $fs.Dispose() }
        }
        $lines = $text -split "\r?\n"
        $map = @{}
        foreach ($ln in $lines) {
            $eq = $ln.IndexOf('=')
            if ($eq -gt 0) {
                $k = $ln.Substring(0, $eq).Trim()
                $v = $ln.Substring($eq + 1).Trim()
                $map[$k] = $v
            }
        }
        if ($map.ContainsKey('enabled'))  { $state.enabled  = ($map['enabled'] -eq '1') }
        if ($map.ContainsKey('locked'))   { $state.locked   = ($map['locked'] -eq '1') }
        if ($map.ContainsKey('radius_m')) { $state.radius_m = $map['radius_m'] }
        if ($map.ContainsKey('event') -and -not [string]::IsNullOrWhiteSpace($map['event'])) {
            $state.eventText = $map['event']
            if ($triggerPopup) {
                $state.eventUntil = [DateTime]::UtcNow.AddSeconds(2.6)
            }
        } elseif ($triggerPopup) {
            $state.eventUntil = [DateTime]::UtcNow.AddSeconds(2.0)
        }
        Refresh-OverlayUI
    } catch {
        # 文件正被写入时忽略本轮，下次 150ms 轮询自动重试
    }
}

# 系统托盘图标与右键退出菜单
$tray = New-Object System.Windows.Forms.NotifyIcon
$tray.Icon = [System.Drawing.SystemIcons]::Information
$tray.Text = 'Astroneer 球面整平状态浮窗（右键退出）'
$tray.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$itemTitle = New-Object System.Windows.Forms.ToolStripMenuItem('Astroneer 球面整平浮窗')
$itemTitle.Enabled = $false
[void]$menu.Items.Add($itemTitle)
[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$itemReset = New-Object System.Windows.Forms.ToolStripMenuItem('刷新状态')
$itemReset.Add_Click({
    $state.lastWrite = [DateTime]::MinValue
    Read-StatusFile $true
})
[void]$menu.Items.Add($itemReset)

$itemExit = New-Object System.Windows.Forms.ToolStripMenuItem('退出状态浮窗')
$itemExit.Add_Click({
    $tray.Visible = $false
    $form.Close()
})
[void]$menu.Items.Add($itemExit)
$tray.ContextMenuStrip = $menu

# 定时轮询 status.txt（150ms，有变化才重绘）与保持顶置穿透
$tickCount = 0
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 150
$timer.Add_Tick({
    $tickCount++
    Read-StatusFile $true
    # 事件提示超过 2.5 秒后自动收起第二行
    if ($state.highlight -and ([DateTime]::UtcNow -ge $state.eventUntil)) {
        Refresh-OverlayUI
    }
    # 每 3 秒重新确认一次置顶穿透属性（防止全屏切换后被盖住）
    if (($tickCount % 20) -eq 0 -and $form.IsHandleCreated) {
        [OverlayNative]::MakeClickThroughTopMost($form.Handle)
    }
})

$form.Add_Shown({
    [OverlayNative]::MakeClickThroughTopMost($form.Handle)
    Refresh-OverlayUI
    Read-StatusFile $false
    $timer.Start()
})

$form.Add_FormClosing({
    $timer.Stop()
    $timer.Dispose()
    $tray.Visible = $false
    $tray.Dispose()
    if ($fontMain) { $fontMain.Dispose() }
    if ($fontSub) { $fontSub.Dispose() }
    if ($mutex) {
        try { $mutex.ReleaseMutex() } catch {}
        $mutex.Dispose()
    }
})

# 初始化显示（即使游戏还没启动也能先看到状态条）
Center-Top
Update-RoundedRegion
Refresh-OverlayUI

[System.Windows.Forms.Application]::Run($form)
