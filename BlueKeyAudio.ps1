#requires -Version 5.1
<#
.SYNOPSIS
    ThinkVantage 蓝键按下后循环切换 Windows 默认音频输出设备，PowerShell 版，不依赖 Python。
.DESCRIPTION
    通过 PawnIO + LpcIO 模块只读采样 EC 键盘矩阵 (5,10)，完整识别一次蓝键按下后，
    用 Core Audio（IPolicyConfig）把默认播放设备切到"下一个"活动设备（Console/Multimedia/
    Communications 三个 role 一起切，与 Windows 自带切换一致）。
    同时检测键盘「上一页 / 下一页」扩展键（EC 矩阵 (6,11) / (7,11)，同为无扫描码矩阵键），
    映射为浏览器后退 / 前进（VK_BROWSER_BACK / VK_BROWSER_FORWARD），效果与鼠标侧键一致。
    不写 EC、不改风扇模式、不关屏。
    需要管理员权限、PawnIOLib 2.0.0（哈希固定）和同目录 LpcIO-0.2.11.bin。
.PARAMETER Check
    只检查环境（PawnIO + 模块哈希），不接触键盘采样。
.PARAMETER Selftest
    只做去抖状态机和模块文件自检，不接触硬件。
.PARAMETER SampleOnce
    单次真实 EC 采样，打印坐标/计时值后退出。用于验证读取链路。
.PARAMETER Watch
    常驻监控蓝键，按下时只打印事件、不执行动作。用于先验证按键检测。
.PARAMETER Seconds
    运行时长（秒），到时自动退出；0 或省略表示无限运行。常与 -Watch 配合做限时监控。
.PARAMETER PollMs
    EC 轮询间隔（毫秒），默认 90（原版行为），最小 60。每次轮询都要重做完整 EC 身份/配置校验，
    因此间隔越小 CPU 越高：90ms 约占单核 50%，180ms 约占 25%。只影响按键响应延迟，不影响识别正确性。
.PARAMETER ListAudio
    列出所有活动播放设备、当前默认项及切换顺序（无需管理员权限），不按键、不改设置。
.PARAMETER CycleAudio
    立即切换一次音频输出（无需管理员权限），用于单独验证动作是否生效。
.PARAMETER InstallAutostart
    注册"登录时以最高权限运行"的计划任务（无 UAC 弹窗）。
.PARAMETER InstallRunKey
    注册表自启（推荐）：写 HKCU Run 项 + 最高权限隐藏任务载体。登录时静默触发，无窗口、无 UAC 弹窗。
.PARAMETER UninstallAutostart
    删除计划任务和注册表 Run 项，停止正在运行的监控进程，并清理旧版 Win+D 残留。
.PARAMETER Elevated
    内部使用：标记已提权，避免重复提权。
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File 蓝键切音频.ps1 -ListAudio
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File 蓝键切音频.ps1 -CycleAudio
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File 蓝键切音频.ps1 -InstallRunKey
#>

# ============================================================================
# 开机自启（注册表方式，推荐）：复制到 PowerShell 执行，重启/重新登录即生效
# ----------------------------------------------------------------------------
#   powershell -ExecutionPolicy Bypass -File "<脚本路径>\蓝键切音频.ps1" -InstallRunKey
#
# 说明：
#   1) 脚本和 EC 模块会复制到 C:\BlueKeyAudio\（纯 ASCII 路径，避开中文路径
#      "系统找不到指定的文件"错误），以后从那里运行，移动源文件不影响。
#   2) 写入 HKCU\Software\Microsoft\Windows\CurrentVersion\Run 注册表项，
#      登录时用一个隐藏窗口的 PowerShell 触发任务。
#   3) 同时注册"最高权限、隐藏窗口"的任务 ThinkVantageBlueKeyAudio 作为提权载体。
#      因为读 EC 必须要管理员权限（普通权限进程会 0x80070005 被拒），纯 Run 项
#      无法静默提权，所以由注册表入口触发已提权任务——全程无窗口、无 UAC 弹窗。
#   4) 关闭任何终端都不影响：程序不依赖终端，登录后常驻后台。
#
# 取消自启（同时清掉旧版 Win+D 的任务、Run 项、安装目录和监控进程）：
#   powershell -ExecutionPolicy Bypass -File "<脚本路径>\蓝键切音频.ps1" -UninstallAutostart
# ============================================================================

[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Selftest,
    [switch]$SampleOnce,
    [switch]$Watch,
    [int]$Seconds = 0,
    [int]$PollMs = 90,
    [ValidateSet('csharp','ps','compare')]
    [string]$EcSampler = '',
    [switch]$ListAudio,
    [switch]$CycleAudio,
    [switch]$OsdTest,
    [switch]$TraceKey,
    [switch]$InstallAutostart,
    [switch]$InstallRunKey,
    [switch]$UninstallAutostart,
    [switch]$Elevated
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------- 常量 ----------
$DLL_NAME       = 'PawnIOLib.dll'
$DLL_SHA256     = 'd71f62627d66983bb9f5b1c269f27bcd8c1b8a46e794377a6330f84c198f4443'
$MODULE_NAME    = 'LpcIO-0.2.11.bin'
$MODULE_SHA256  = 'b3896a1cab0d808fca31fe2ebcae045d59dac690da87b17c858bb8da357eb45e'
$MODULE_SIZE    = 18076
$ISA_MUTEX      = 'Global\Access_ISABUS.HTP.Method'
$ENTRY          = @(0x87, 0x01, 0x55, 0xAA)
$IDENTITY       = @(0, 4, 0)
$KEY_COORD      = @(5, 10)
# 扩展键：键盘上的「上一页 / 下一页」印刷键，同蓝键一样只存在于 EC 键盘矩阵、无 i8042 扫描码。
# 2026-12-13 -SampleOnce/-TraceKey 实测坐标：上一页=(6,11)、下一页=(7,11)。
# 动作：上一页 -> VK_BROWSER_BACK(0xA6) 全局后退；下一页 -> VK_BROWSER_FORWARD(0xA7) 全局前进。
$KEY_FWD_BACK   = @{ Back = @(6, 11); Forward = @(7, 11) }
# 扩展键冷却与蓝键共用一套去抖/冷却参数（见下 SWITCH_COOLDOWN_S / MIN_HOLD_FRAMES）。
# 误触发抑制：两次切换的最小间隔（秒）；目标坐标需连续观测的帧数（按住时长）
$SWITCH_COOLDOWN_S = 0.2
$MIN_HOLD_FRAMES   = 2
$POLL_SECONDS   = [math]::Max(60, $PollMs) / 1000.0
# EC 采样器：'csharp' = 整条 EC 事务在 C# 里跑（默认，单核占用约为 PowerShell 版的 1/40）
#            'ps'     = 原 PowerShell 守卫版，仅排障/对照时用
$EC_SAMPLER     = if ($EcSampler) { $EcSampler } else { 'csharp' }
# 每多少帧做一次"芯片 ID + EC 身份/配置 + 风扇归属"全校验；其余帧只读 4 个采样字节。
# 30 帧 ≈ 2.7 秒，安全网还在，单帧原生调用从约 220 次降到约 44 次。
$EC_VERIFY_EVERY = 30
# 绑核：把整个进程绑到这些逻辑 CPU 上（空数组 = 不绑）。
# Core Ultra 9 185H = 6P(+HT)=0-11 / 8E=12-19 / 2LP-E=20-21。
# 绑 LP-E 核：采样这点活交给 SoC tile 的低功耗岛，P/E 核才能安稳待在高 C-state。
$CPU_AFFINITY    = @(20, 21)
$TRANSACTION_S  = 0.500
$CLEANUP_S      = 2.0
$TASK_NAME      = 'ThinkVantageBlueKeyAudio'
$RUN_NAME       = 'ThinkVantageBlueKeyAudio'
$RUN_PATH       = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
# 开机自启安装目录：用纯 ASCII 路径，避开中文路径导致的计划任务参数解析失败
$INSTALL_DIR    = 'C:\BlueKeyAudio'
$INSTALLED_PS1  = Join-Path $INSTALL_DIR 'BlueKeyAudio.ps1'
$INSTALLED_MOD  = Join-Path $INSTALL_DIR $MODULE_NAME

# 旧版（Win+D）残留：卸载时一并清除
$LEGACY_TASKS   = @('ThinkVantageBlueKeyWinD', 'ThinkVantageBlueKeyDisplayOff')
$LEGACY_RUNS    = @('ThinkVantageBlueKeyWinD')
$LEGACY_DIRS    = @('C:\BlueKeyWinD')

$SCRIPT_FILE    = if ($PSCommandPath) { $PSCommandPath } else { $MyInvocation.MyCommand.Path }
$SCRIPT_DIR     = Split-Path -Parent $SCRIPT_FILE
$MODULE_FILE    = Join-Path $SCRIPT_DIR $MODULE_NAME
$DLL_FILE       = Join-Path $env:ProgramFiles "PawnIO\$DLL_NAME"

# 运行日志（后台静默运行时，靠它排查"重启后失效"这类问题）
# 已按要求关闭：置为 $true 即可恢复写入 run.log（脚本只保留"按键→切换设备"这一件事）
$LOG_ENABLED    = $true
$LOG_FILE       = Join-Path $SCRIPT_DIR 'run.log'
# 逐帧原始采样轨迹（仅 -TraceKey 时启用）：用来研究 EC 到底怎么上报"按下/松开"，
# 生产路径不写，避免无谓 IO。
$TRACE_KEY      = [bool]$TraceKey
$TRACE_FILE     = Join-Path $SCRIPT_DIR 'keytrace.log'
function Write-Log([string]$msg) {
    if (-not $LOG_ENABLED) { return }
    try {
        $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $msg
        Add-Content -LiteralPath $LOG_FILE -Value $line -Encoding UTF8
    } catch {}
}
$script:Handle  = [IntPtr]::Zero
# ---------- OSD 屏显提示（每次切换弹出设备名，1.6 秒后淡出） ----------
$OSD_ENABLED    = $true             # 关掉屏显改 $false
$OSD_MS         = 1600              # 停留时长（毫秒）
$OSD_POSITION   = 'BottomCenter'    # BottomCenter（贴任务栏）/ TopCenter / Center
$OSD_TITLE_FONT = '幼圆'            # 圆体；换回常规字改 'Microsoft YaHei UI Light'
$OSD_SUB_FONT   = 'Microsoft YaHei UI Light'
# ---------- 循环过滤（哪些设备不参与蓝键切换） ----------
$SKIP_UNPLUGGED = $true             # $true：未插入/不可用的端点直接跳过（驱动上报插拔时生效，如耳机口）
$SKIP_SPDIF     = $true             # $true：光纤/SPDIF 输出不参与循环（Realtek 不报插孔状态，只能按形态排除）
$SKIP_NAMES     = @()               # 名称含这些词的设备一律跳过，例：@('HDMI','显示器')
# ---------- 省电：显示器熄灭时暂停轮询 ----------
# $true：合盖/息屏（含 Modern Standby）期间完全停止 EC 轮询，点亮后自动恢复。
# 熄屏时按蓝键无效（看不到 OSD，也无实际意义），换来的是 SW 驻留率能起来。
$DISPLAY_PAUSE  = $true

$script:OsdState = [hashtable]::Synchronized(@{
    Seq = 0; Title = ''; Sub = ''; Quit = $false; Ready = $false
})
$script:OsdHost = $null
$script:SW      = [System.Diagnostics.Stopwatch]::StartNew()
# 上次成功触发蓝键的时间点（秒）。放在 script 作用域，Reset-Detector 不会清掉它，
# 确保"一次按键被判成多次"时冷却窗口始终有效。
$script:LastFireAt = -999.0

# OSD 渲染脚本：跑在独立的 STA 线程里，自带消息循环，主监控循环不受影响。
# 每次调用新建一个会话；连续按键时最新窗口在最上层，旧窗口自行淡出。
$script:OSD_HOST_SCRIPT = @'
param($State, [string]$Pos, [string]$TitleFont, [string]$SubFont, [int]$Ms)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# 关键：会话被外部停止时（主进程退出/任务被结束），WinForms 默认会把
# "管道已被停止" 这类异常弹成"未处理的异常"对话框。设为 Never 后静默退出。
try { [System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::Never) } catch {}
try { [System.Windows.Forms.Application]::add_ThreadException({ param($s, $e) }) } catch {}

# 一次性编译"不抢焦点"的窗体类：ShowWithoutActivation + WS_EX_NOACTIVATE。
# 否则每次按键都会把输入焦点从当前窗口拽走（打字、游戏里体验很差）。
if (-not ('BlueKeyOsdForm' -as [type])) {
    $src = @"
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.Windows.Forms;

// 自绘 OSD：整个窗口只用 OnPaint 一次画完（圆角底 + 图标字符 + 标题 + 副行）。
// 不用任何子控件、不用 Region 裁切、不用 Opacity 动画 —— 这三样都会在
// 分层窗口（WS_EX_LAYERED）下造成子控件不刷新、标题不显示、撕裂残影。
public class BlueKeyOsdForm : Form {
    public string TitleText = "";
    public string SubText = "";
    public string TitleFontName = "Microsoft YaHei UI";
    public string SubFontName = "Microsoft YaHei UI Light";
    public Color Accent = Color.FromArgb(74, 222, 128);
    public Color AccentDim = Color.FromArgb(122, 205, 158);
    public Color PanelColor = Color.FromArgb(22, 22, 24);
    public int HoldMs = 1600;

    private readonly Timer hideTimer = new Timer();

    public BlueKeyOsdForm() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                 ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        AutoScaleMode = AutoScaleMode.None;
        TopMost = true;
        BackColor = PanelColor;
        hideTimer.Tick += delegate { hideTimer.Stop(); Hide(); };
    }

    protected override bool ShowWithoutActivation { get { return true; } }

    protected override CreateParams CreateParams {
        get {
            CreateParams cp = base.CreateParams;
            cp.ExStyle |= 0x08000000;   // WS_EX_NOACTIVATE
            cp.ExStyle |= 0x00000080;   // WS_EX_TOOLWINDOW（不进 Alt+Tab）
            return cp;
        }
    }

    public void SetContent(string title, string sub) {
        TitleText = title == null ? "" : title;
        SubText = sub == null ? "" : sub;
        hideTimer.Stop();
        hideTimer.Interval = Math.Max(400, HoldMs);
        hideTimer.Start();
        Invalidate();
        Update();
    }

    private static GraphicsPath RoundRect(Rectangle r, int radius) {
        int d = radius * 2;
        GraphicsPath p = new GraphicsPath();
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    private Font MakeFont(string name, float size) {
        try { return new Font(new FontFamily(name), size, FontStyle.Regular, GraphicsUnit.Point); }
        catch { return new Font(FontFamily.GenericSansSerif, size, FontStyle.Regular, GraphicsUnit.Point); }
    }

    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = TextRenderingHint.ClearTypeGridFit;

        Rectangle full = new Rectangle(0, 0, Width, Height);
        using (GraphicsPath path = RoundRect(full, 14)) {
            using (SolidBrush bg = new SolidBrush(PanelColor)) g.FillPath(bg, path);
            using (Pen edge = new Pen(Color.FromArgb(46, 255, 255, 255), 1f)) g.DrawPath(edge, path);
        }

        // 图标：用字形字符（Segoe MDL2 的喇叭），不是图片
        using (Font fi = new Font("Segoe MDL2 Assets", 22f, GraphicsUnit.Point)) {
            using (SolidBrush bi = new SolidBrush(Accent)) {
                StringFormat sf = new StringFormat();
                sf.Alignment = StringAlignment.Center;
                sf.LineAlignment = StringAlignment.Center;
                g.DrawString(((char)0xE767).ToString(), fi, bi, new RectangleF(12, 6, 56, Height - 12), sf);
            }
        }

        float fs = 15f;
        if (TitleText.Length > 26) fs = 12f;
        else if (TitleText.Length > 20) fs = 13f;

        StringFormat left = new StringFormat();
        left.Alignment = StringAlignment.Near;
        left.LineAlignment = StringAlignment.Center;
        left.Trimming = StringTrimming.EllipsisCharacter;
        left.FormatFlags = StringFormatFlags.NoWrap;

        using (Font ft = MakeFont(TitleFontName, fs)) {
            using (SolidBrush bt = new SolidBrush(Accent))
                g.DrawString(TitleText, ft, bt, new RectangleF(72, 6, Width - 86, Height / 2 + 4), left);
        }
        using (Font fs2 = MakeFont(SubFontName, 9.5f)) {
            using (SolidBrush bs = new SolidBrush(AccentDim))
                g.DrawString(SubText, fs2, bs, new RectangleF(73, Height / 2 + 6, Width - 87, Height / 2 - 10), left);
        }
    }
}
"@
    Add-Type -TypeDefinition $src -ReferencedAssemblies 'System.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll'
}

$screen = $null
try { $screen = [System.Windows.Forms.Screen]::FromPoint([System.Windows.Forms.Cursor]::Position) } catch {}
if ($null -eq $screen) { $screen = [System.Windows.Forms.Screen]::PrimaryScreen }
$wa = $screen.WorkingArea

# 强制置顶用：某些程序（游戏、置顶播放器）会把自己压到最上层，
# 单靠 Form.TopMost 会被盖住，需要在显示期间周期性重申 HWND_TOPMOST。
if (-not ('BlueKeyOsdNative' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class BlueKeyOsdNative {
    [DllImport("user32.dll", SetLastError=true)]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
}
"@
}

$w = 400; $h = 84
$x = $wa.Left + [int](($wa.Width - $w) / 2)
$y = $wa.Top + 72
if ($Pos -eq 'BottomCenter') { $y = $wa.Bottom - $h - 18 }   # 贴任务栏上沿
elseif ($Pos -eq 'Center')   { $y = $wa.Top + [int](($wa.Height - $h) / 2) }

$form = New-Object BlueKeyOsdForm
$form.Text = 'OSD'
$form.AutoScaleMode = 'None'
$form.SetBounds($x, $y, $w, $h)
$form.HoldMs        = [int]$Ms
$form.TitleFontName = [string]$TitleFont
$form.SubFontName   = [string]$SubFont
$form.Accent        = [System.Drawing.Color]::FromArgb(74, 222, 128)    # #4ADE80
$form.AccentDim     = [System.Drawing.Color]::FromArgb(122, 205, 158)
$form.PanelColor    = [System.Drawing.Color]::FromArgb(22, 22, 24)
$form.BackColor     = [System.Drawing.Color]::FromArgb(22, 22, 24)

$HWND_TOPMOST = [IntPtr](-1)
$SWP_FLAGS    = 0x0001 -bor 0x0002 -bor 0x0010   # NOSIZE | NOMOVE | NOACTIVATE
function Push-Topmost {
    try { [void][BlueKeyOsdNative]::SetWindowPos($form.Handle, $HWND_TOPMOST, 0, 0, 0, 0, $SWP_FLAGS) } catch {}
}

$lastSeq = 0
$tick = 0
$State.Ready = $true          # 通知主脚本"窗口已建好，可以发内容了"

while (-not $State.Quit) {
    $seq = [int]$State.Seq
    if ($seq -ne $lastSeq) {
        $lastSeq = $seq
        if ($seq -gt 0) {
            try {
                # 先换内容再显示：窗口自绘，整块重画一次，不存在两层文字叠加
                $form.SetContent([string]$State.Title, [string]$State.Sub)
                if (-not $form.Visible) { $form.Show() }
                Push-Topmost
            } catch {}
        }
    }
    # 每 ~100ms 重申一次置顶，挡住抢 Z 序的程序（只在可见时做）
    if ($form.Visible -and (($tick % 5) -eq 0)) { Push-Topmost }
    $tick++
    [System.Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 20
}
try { $form.Close() } catch {}
try { $form.Dispose() } catch {}
'@

# 启动 OSD 宿主（单例）：建窗、编译、预热都在这里完成，之后只往共享状态里写内容
function Start-OsdHost {
    if (-not $OSD_ENABLED) { return }
    if ($null -ne $script:OsdHost) { return }
    try {
        $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $rs.ApartmentState = [System.Threading.ApartmentState]::STA
        $rs.ThreadOptions  = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
        $rs.Open()
        $ps = [System.Management.Automation.PowerShell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript($script:OSD_HOST_SCRIPT)
        [void]$ps.AddArgument($script:OsdState)
        [void]$ps.AddArgument([string]$OSD_POSITION)
        [void]$ps.AddArgument([string]$OSD_TITLE_FONT)
        [void]$ps.AddArgument([string]$OSD_SUB_FONT)
        [void]$ps.AddArgument([int]$OSD_MS)
        [void]$ps.BeginInvoke()
        $script:OsdHost = @{ ps = $ps; rs = $rs }
        # 等窗体建好（最多 4 秒），避免第一次切换时丢掉内容
        $deadline = [Environment]::TickCount + 4000
        while ([Environment]::TickCount -lt $deadline -and -not $script:OsdState.Ready) {
            Start-Sleep -Milliseconds 30
        }
    } catch {
        Write-Log ("WARN: OSD 宿主启动失败 -> {0}" -f $_.Exception.Message)
        $script:OsdHost = $null
    }
}

# 显示一条 OSD：只更新共享状态，宿主线程负责渲染（同一窗口复用，不会有残影）
function Show-Osd([string]$title, [string]$subtitle) {
    if (-not $OSD_ENABLED) { return }
    if ($null -eq $script:OsdHost) { Start-OsdHost }
    if ($null -eq $script:OsdHost) { return }
    try {
        $script:OsdState.Title = $title
        $script:OsdState.Sub   = $subtitle
        $script:OsdState.Seq   = [int]$script:OsdState.Seq + 1
    } catch {
        Write-Log ("WARN: OSD 显示失败 -> {0}" -f $_.Exception.Message)
    }
}

# 关闭 OSD 宿主（退出进程前调用，否则会话被强停会弹异常框）
function Stop-OsdHost([int]$timeoutMs = 2500) {
    if ($null -eq $script:OsdHost) { return }
    try { $script:OsdState.Quit = $true } catch {}
    $deadline = [Environment]::TickCount + $timeoutMs
    while ([Environment]::TickCount -lt $deadline) {
        if ($script:OsdHost.ps.InvocationStateInfo.State -ne 'Running') { break }
        Start-Sleep -Milliseconds 40
    }
    try { $script:OsdHost.ps.Dispose() } catch {}
    try { $script:OsdHost.rs.Dispose() } catch {}
    $script:OsdHost = $null
}

$HEADER_PLAN = New-Object System.Collections.ArrayList
[void]$HEADER_PLAN.Add(@{ n = 'ioctl_select_slot';   v = @(1);                 c = 0 })
foreach ($byte in $ENTRY) {
    [void]$HEADER_PLAN.Add(@{ n = 'ioctl_pio_outb'; v = @(0x4E, $byte);       c = 0 })
}
[void]$HEADER_PLAN.Add(@{ n = 'ioctl_superio_inw';  v = @(0x20);              c = 1 })
[void]$HEADER_PLAN.Add(@{ n = 'ioctl_superio_inw';  v = @(0x20);              c = 1 })
[void]$HEADER_PLAN.Add(@{ n = 'ioctl_superio_inb';  v = @(0x22);              c = 1 })
[void]$HEADER_PLAN.Add(@{ n = 'ioctl_superio_inb';  v = @(0x2E);              c = 1 })
[void]$HEADER_PLAN.Add(@{ n = 'ioctl_superio_outb'; v = @(0x2E, 0x11);        c = 0 })
[void]$HEADER_PLAN.Add(@{ n = 'ioctl_superio_inb';  v = @(0x2F);              c = 1 })
[void]$HEADER_PLAN.Add(@{ n = 'ioctl_superio_outb'; v = @(0x2E, 0x10);        c = 0 })
[void]$HEADER_PLAN.Add(@{ n = 'ioctl_superio_inb';  v = @(0x2F);              c = 1 })

$script:IDENTITY_ADDRESSES = @(0x400, 0x401, 0x403, 0x400, 0x401, 0x403)
$script:CONFIG_KEYS   = @(0x1841, 0x180C, 0x180A, 0x1810, 0x1610, 0x1611)
$script:CONFIG_VALUES = @(152, 5, 0, 0, 0, 0)

function Now { return $script:SW.Elapsed.TotalSeconds }

# ---------- 原生调用声明 ----------
if (-not ('BlueKeyAudioNative' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class BlueKeyAudioNative {
    // ---------------- PawnIO ----------------
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern bool SetDllDirectory(string lpPathName);

    [DllImport("PawnIOLib.dll", CallingConvention=CallingConvention.StdCall, ExactSpelling=true)]
    public static extern int pawnio_version(out uint version);
    [DllImport("PawnIOLib.dll", CallingConvention=CallingConvention.StdCall, ExactSpelling=true)]
    public static extern int pawnio_open(out IntPtr handle);
    [DllImport("PawnIOLib.dll", CallingConvention=CallingConvention.StdCall, ExactSpelling=true)]
    public static extern int pawnio_load(IntPtr handle, byte[] data, UIntPtr size);
    [DllImport("PawnIOLib.dll", CallingConvention=CallingConvention.StdCall, ExactSpelling=true, CharSet=CharSet.Ansi)]
    public static extern int pawnio_execute(IntPtr handle, string name, UInt64[] values,
        UIntPtr valueCount, UInt64[] results, UIntPtr resultCount, out UIntPtr returned);
    [DllImport("PawnIOLib.dll", CallingConvention=CallingConvention.StdCall, ExactSpelling=true)]
    public static extern int pawnio_close(IntPtr handle);

    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern IntPtr CreateMutexW(IntPtr attr, bool initialOwner, string name);
    [DllImport("kernel32.dll")]
    public static extern uint WaitForSingleObject(IntPtr handle, uint ms);
    [DllImport("kernel32.dll", SetLastError=true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool ReleaseMutex(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError=true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool CloseHandle(IntPtr handle);

    [DllImport("shell32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool IsUserAnAdmin();
    [DllImport("shell32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern IntPtr ShellExecuteW(IntPtr hwnd, string op, string file,
        string parameters, string dir, int show);

    [DllImport("ole32.dll")]
    private static extern int PropVariantClear(IntPtr pvar);

    // ---------------- Core Audio ----------------
    private const int eRender = 0;
    private const int eConsole = 0;
    private const int DEVICE_STATE_ACTIVE = 0x1;

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    private class MMDeviceEnumeratorComObject { }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROPERTYKEY { public Guid fmtid; public int pid; }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceEnumerator {
        int EnumAudioEndpoints(int dataFlow, int stateMask, out IMMDeviceCollection devices);
        int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
        int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice device);
        int RegisterEndpointNotificationCallback(IntPtr client);
        int UnregisterEndpointNotificationCallback(IntPtr client);
    }

    [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceCollection {
        int GetCount(out int count);
        int Item(int index, out IMMDevice device);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDevice {
        int Activate(ref Guid iid, int clsCtx, IntPtr activationParams,
            [MarshalAs(UnmanagedType.IUnknown)] out object iface);
        int OpenPropertyStore(int access, out IPropertyStore store);
        int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        int GetState(out int state);
    }

    [ComImport, Guid("886d8eeb-8cf2-4446-8d02-cdba1dbdcf99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPropertyStore {
        int GetCount(out int count);
        int GetAt(int index, out PROPERTYKEY key);
        int GetValue(ref PROPERTYKEY key, IntPtr value);
        int SetValue(ref PROPERTYKEY key, IntPtr value);
        int Commit();
    }

    [ComImport, Guid("870af99c-171d-4f9e-af0d-e63df40c2bc9")]
    private class CPolicyConfigClient { }

    [ComImport, Guid("f8679f50-850a-41cf-9c72-430f290290c8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPolicyConfig {
        int GetMixFormat([MarshalAs(UnmanagedType.LPWStr)] string deviceName, out IntPtr format);
        int GetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string deviceName, int isDefault, out IntPtr format);
        int ResetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string deviceName);
        int SetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string deviceName, IntPtr endpointFormat, IntPtr mixFormat);
        int GetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string deviceName, int isDefault, out long defaultPeriod, out long minimumPeriod);
        int SetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string deviceName, ref long period);
        int GetShareMode([MarshalAs(UnmanagedType.LPWStr)] string deviceName, IntPtr mode);
        int SetShareMode([MarshalAs(UnmanagedType.LPWStr)] string deviceName, IntPtr mode);
        int GetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string deviceName, ref PROPERTYKEY key, IntPtr value);
        int SetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string deviceName, ref PROPERTYKEY key, IntPtr value);
        int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string deviceName, int role);
        int SetEndpointVisibility([MarshalAs(UnmanagedType.LPWStr)] string deviceName, int visible);
    }

    private static void Check(int hr, string what) {
        if (hr < 0) throw new COMException(what + " 失败 (0x" + ((uint)hr).ToString("X8") + ")", hr);
    }

    // PKEY_Device_FriendlyName
    private static readonly Guid PKEY_FMTID = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0");

    private static string FriendlyName(IMMDevice device) {
        IPropertyStore store = null;
        IntPtr pv = IntPtr.Zero;
        try {
            if (device.OpenPropertyStore(0, out store) != 0 || store == null) return "";
            PROPERTYKEY key = new PROPERTYKEY();
            key.fmtid = PKEY_FMTID;
            key.pid = 14;
            pv = Marshal.AllocCoTaskMem(32);
            for (int i = 0; i < 32; i++) Marshal.WriteByte(pv, i, 0);
            if (store.GetValue(ref key, pv) != 0) return "";
            short vt = Marshal.ReadInt16(pv);
            if (vt != 31) return "";                       // VT_LPWSTR
            IntPtr s = Marshal.ReadIntPtr(pv, 8);
            if (s == IntPtr.Zero) return "";
            return Marshal.PtrToStringUni(s);
        } catch {
            return "";
        } finally {
            if (pv != IntPtr.Zero) { try { PropVariantClear(pv); } catch { } Marshal.FreeCoTaskMem(pv); }
            if (store != null) { try { Marshal.ReleaseComObject(store); } catch { } }
        }
    }

    private class DeviceInfo {
        public string Id;
        public string Name;
        public int State;
        public int FormFactor;
        public bool Skip;
        public string SkipWhy = "";
    }

    // 循环过滤配置（由 PowerShell 侧按脚本顶部开关设置）
    public static bool SkipUnplugged = true;
    public static bool SkipSpdif = true;
    public static string[] SkipNames = new string[0];

    private const int DEVICE_STATE_UNPLUGGED = 0x8;
    private const int FORM_FACTOR_SPDIF = 8;
    private static readonly Guid PKEY_EP_FMTID = new Guid("1da5d803-d492-4edd-8c23-e0c0ffee7f0e");

    private static string StateName(int s) {
        switch (s) {
            case 1: return "正常";
            case 2: return "已禁用";
            case 4: return "不存在";
            case 8: return "未插入";
            default: return "0x" + s.ToString("X");
        }
    }

    private static string FormFactorName(int f) {
        switch (f) {
            case 1: return "扬声器";
            case 2: return "线路";
            case 3: return "耳机";
            case 4: return "麦克风";
            case 5: return "耳麦";
            case 6: return "话机";
            case 7: return "数字直通";
            case 8: return "光纤/SPDIF";
            case 9: return "HDMI";
            default: return "未知(" + f + ")";
        }
    }

    // 读 PKEY 的整数值（VT_I4 / VT_UI4），失败返回 -1
    private static int ReadIntProp(IMMDevice device, Guid fmtid, int pid) {
        IPropertyStore store = null;
        IntPtr pv = IntPtr.Zero;
        try {
            if (device.OpenPropertyStore(0, out store) != 0 || store == null) return -1;
            PROPERTYKEY key = new PROPERTYKEY();
            key.fmtid = fmtid;
            key.pid = pid;
            pv = Marshal.AllocCoTaskMem(32);
            for (int i = 0; i < 32; i++) Marshal.WriteByte(pv, i, 0);
            if (store.GetValue(ref key, pv) != 0) return -1;
            short vt = Marshal.ReadInt16(pv);
            if (vt == 3 || vt == 19) return Marshal.ReadInt32(pv, 8);
            return -1;
        } catch {
            return -1;
        } finally {
            if (pv != IntPtr.Zero) { try { PropVariantClear(pv); } catch { } Marshal.FreeCoTaskMem(pv); }
            if (store != null) { try { Marshal.ReleaseComObject(store); } catch { } }
        }
    }

    // 枚举播放端点：ACTIVE + UNPLUGGED 都列出来，未插入的会在列表里标注并跳过
    private static List<DeviceInfo> EnumerateRender() {
        IMMDeviceEnumerator enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumeratorComObject());
        IMMDeviceCollection collection = null;
        try {
            Check(enumerator.EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE | DEVICE_STATE_UNPLUGGED, out collection), "EnumAudioEndpoints");
            int count = 0;
            Check(collection.GetCount(out count), "GetCount");
            List<DeviceInfo> list = new List<DeviceInfo>();
            for (int i = 0; i < count; i++) {
                IMMDevice device = null;
                try {
                    if (collection.Item(i, out device) != 0 || device == null) continue;
                    string id = null;
                    if (device.GetId(out id) != 0 || string.IsNullOrEmpty(id)) continue;
                    DeviceInfo info = new DeviceInfo();
                    info.Id = id;
                    info.Name = FriendlyName(device);
                    int st = 0;
                    device.GetState(out st);
                    info.State = st;
                    info.FormFactor = ReadIntProp(device, PKEY_EP_FMTID, 0);
                    list.Add(info);
                } finally {
                    if (device != null) { try { Marshal.ReleaseComObject(device); } catch { } }
                }
            }
            return list;
        } finally {
            if (collection != null) { try { Marshal.ReleaseComObject(collection); } catch { } }
            try { Marshal.ReleaseComObject(enumerator); } catch { }
        }
    }

    // 判断这个设备是否应被排除在循环之外（结果写回 d.Skip / d.SkipWhy）
    private static bool MarkSkip(DeviceInfo d) {
        d.Skip = false;
        d.SkipWhy = "";
        if (SkipUnplugged && d.State != DEVICE_STATE_ACTIVE) {
            d.Skip = true;
            d.SkipWhy = "已跳过：未插入/不可用（" + StateName(d.State) + "）";
            return true;
        }
        if (SkipSpdif && d.FormFactor == FORM_FACTOR_SPDIF) {
            d.Skip = true;
            d.SkipWhy = "已跳过：光纤/SPDIF 输出（按设置排除）";
            return true;
        }
        if (SkipNames != null) {
            foreach (string p in SkipNames) {
                if (string.IsNullOrEmpty(p) || string.IsNullOrEmpty(d.Name)) continue;
                if (d.Name.IndexOf(p, StringComparison.OrdinalIgnoreCase) >= 0) {
                    d.Skip = true;
                    d.SkipWhy = "已跳过：名称匹配 \"" + p + "\"";
                    return true;
                }
            }
        }
        return false;
    }

    private static string CurrentDefaultId() {
        IMMDeviceEnumerator enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumeratorComObject());
        IMMDevice device = null;
        try {
            if (enumerator.GetDefaultAudioEndpoint(eRender, eConsole, out device) != 0 || device == null) return null;
            string id = null;
            if (device.GetId(out id) != 0) return null;
            return id;
        } finally {
            if (device != null) { try { Marshal.ReleaseComObject(device); } catch { } }
            try { Marshal.ReleaseComObject(enumerator); } catch { }
        }
    }

    public static string ListAudioOutputs() {
        List<DeviceInfo> list = EnumerateRender();
        if (list.Count == 0) return "没有播放设备。";
        string current = CurrentDefaultId();
        StringBuilder sb = new StringBuilder();
        sb.AppendLine("播放设备（[序号] 即蓝键循环顺序，标 -- 的不参与）：");
        int n = 0;
        foreach (DeviceInfo d in list) {
            bool skip = MarkSkip(d);
            bool isCurrent = string.Equals(d.Id, current, StringComparison.OrdinalIgnoreCase);
            if (!skip) n++;
            sb.AppendLine(string.Format("  [{0}] {1} {2}   状态={3}  形态={4}  {5}",
                skip ? "--" : n.ToString(),
                isCurrent ? "*" : " ",
                string.IsNullOrEmpty(d.Name) ? "(未命名)" : d.Name,
                StateName(d.State),
                FormFactorName(d.FormFactor),
                skip ? d.SkipWhy : ""));
        }
        sb.AppendLine("默认播放设备: " + (string.IsNullOrEmpty(current) ? "(未知)" : current));
        return sb.ToString().TrimEnd();
    }

    // 读取指定角色(role)当前的默认播放设备 ID
    private static string DefaultIdForRole(int role) {
        IMMDeviceEnumerator enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumeratorComObject());
        IMMDevice device = null;
        try {
            if (enumerator.GetDefaultAudioEndpoint(eRender, role, out device) != 0 || device == null) return null;
            string id = null;
            if (device.GetId(out id) != 0) return null;
            return id;
        } finally {
            if (device != null) { try { Marshal.ReleaseComObject(device); } catch { } }
            try { Marshal.ReleaseComObject(enumerator); } catch { }
        }
    }

    // 最近一次切换结果（供 OSD 显示）：目标设备名 / 循环序号 / 设备总数
    public static string LastTargetName = "";
    public static int LastPos = 0;
    public static int LastTotal = 0;

    public static string CycleAudioOutput() {
        List<DeviceInfo> all = EnumerateRender();
        if (all.Count == 0) throw new InvalidOperationException("没有播放设备，无法切换");

        // 过滤：未插入/不可用/名称匹配排除词的设备不参与循环
        List<DeviceInfo> list = new List<DeviceInfo>();
        List<string> skipped = new List<string>();
        foreach (DeviceInfo d in all) {
            if (MarkSkip(d)) {
                skipped.Add((string.IsNullOrEmpty(d.Name) ? "(未命名)" : d.Name) + " " + d.SkipWhy.Replace("已跳过：", ""));
                continue;
            }
            list.Add(d);
        }
        if (list.Count == 0) {
            throw new InvalidOperationException("没有可切换的播放设备（全部被过滤：" +
                string.Join("；", skipped.ToArray()) + "）");
        }

        string current = CurrentDefaultId();
        int index = -1;
        for (int i = 0; i < list.Count; i++) {
            if (string.Equals(list[i].Id, current, StringComparison.OrdinalIgnoreCase)) { index = i; break; }
        }
        int next = (index + 1) % list.Count;
        DeviceInfo target = list[next];

        IPolicyConfig policy = (IPolicyConfig)(new CPolicyConfigClient());
        int applied = 0;
        try {
            // 去重写入：某个角色已经是目标设备就不再重复写入，
            // 减少设备变更通知数量（此前每次固定写 3 次，通知量放大 3 倍）。
            for (int role = 0; role <= 2; role++) {
                string roleCurrent = DefaultIdForRole(role);
                if (string.Equals(roleCurrent, target.Id, StringComparison.OrdinalIgnoreCase)) continue;
                Check(policy.SetDefaultEndpoint(target.Id, role), "SetDefaultEndpoint(role=" + role + ")");
                applied++;
            }
        } finally {
            try { Marshal.ReleaseComObject(policy); } catch { }
        }

        string fromName = index >= 0 ? list[index].Name : "(当前默认未在循环列表中)";
        if (string.IsNullOrEmpty(fromName)) fromName = "(未命名)";
        string toName = string.IsNullOrEmpty(target.Name) ? "(未命名)" : target.Name;
        LastTargetName = toName;
        LastPos = next + 1;
        LastTotal = list.Count;
        string skipNote = skipped.Count > 0 ? ("  跳过" + skipped.Count + "：" + string.Join("；", skipped.ToArray())) : "";
        return string.Format("{0} -> {1}  [{2}/{3}] roles={4}{5}", fromName, toName, next + 1, list.Count, applied, skipNote);
    }
}

// ---------------- 扩展键动作：VK_BROWSER_BACK/FORWARD 注入 ----------------
// 键盘上的「上一页 / 下一页」没有扫描码，只能靠读 EC 矩阵在用户态识别；识别到后用
// keybd_event 注入浏览器后退/前进的虚拟键，走 Windows 正常的 WM_APPCOMMAND 合成流程，
// 效果与鼠标侧键一致（资源管理器、多数浏览器、部分看图软件都会响应）。
public static class BlueKeyKeys {
    [DllImport("user32.dll", SetLastError = true)]
    static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);

    const uint KEYEVENTF_KEYUP = 0x0002;
    const byte VK_BROWSER_BACK = 0xA6;
    const byte VK_BROWSER_FORWARD = 0xA7;

    // 前进/后退是"单发命令"，不必模拟按下持续时长：down+up 连续发即可。
    public static void Back() {
        keybd_event(VK_BROWSER_BACK, 0, 0, UIntPtr.Zero);
        keybd_event(VK_BROWSER_BACK, 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
    }
    public static void Forward() {
        keybd_event(VK_BROWSER_FORWARD, 0, 0, UIntPtr.Zero);
        keybd_event(VK_BROWSER_FORWARD, 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
    }
}

// ---------------- EC 采样器（C# 版） ----------------
// 动机：PowerShell 版每读 1 个 EC 字节要 6 次原生调用，一次完整采样约 220 次，
// 全部经过 Invoke-Guard 的哈希表/数组校验，实测占单核 34%（90ms 一帧）。
// 这里把同一套流程原样搬过来：
//   进入 superio 配置模式 → 校验芯片 ID/版本 → 校验 EC 身份/配置/风扇归属
//   → 双读采样 → 恢复选择器并退出
// 区别只有一个：用预分配缓冲区、零对象分配，开销只剩原生调用本身。
public static class BlueKeyEc {
    public const int ST_OK = 0, ST_UNSTABLE = 1, ST_REJECT = 2, ST_IOFAIL = 3, ST_BUSY = 4;

    [DllImport("PawnIOLib.dll", CallingConvention = CallingConvention.StdCall, ExactSpelling = true, CharSet = CharSet.Ansi)]
    static extern int pawnio_execute(IntPtr handle, string name, ulong[] values,
        UIntPtr valueCount, ulong[] results, UIntPtr resultCount, out UIntPtr returned);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateMutexW(IntPtr sec, bool initialOwner, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReleaseMutex(IntPtr h);

    static IntPtr _h = IntPtr.Zero;
    static IntPtr _bus = IntPtr.Zero;
    static readonly ulong[] _in  = new ulong[2];
    static readonly ulong[] _out = new ulong[1];
    static readonly int[] IDENTITY_ADDR = { 0x400, 0x401, 0x403, 0x400, 0x401, 0x403 };
    static readonly int[] IDENTITY_VAL  = { 0, 4, 0, 0, 4, 0 };
    static readonly int[] CONFIG_KEY    = { 0x1841, 0x180C, 0x180A, 0x1810, 0x1610, 0x1611 };
    static readonly int[] CONFIG_VAL    = { 152, 5, 0, 0, 0, 0 };

    static string _lastError = "";
    static long _txCount, _okCount, _unstableCount, _rejectCount, _txTicks;
    static long _txStart, _txBudget;
    // 当前 EC 配置空间的索引/高字节/低字节缓存：值没变就不重写（每字节 6 次调用 → 4 次）
    static int _curIdx = -1, _curHi = -1, _curLo = -1;

    public static void Attach(IntPtr handle) { _h = handle; }
    public static bool Attached { get { return _h != IntPtr.Zero; } }
    public static string LastError { get { return _lastError; } }
    public static long TransactionCount { get { return _txCount; } }
    public static long OkCount { get { return _okCount; } }
    public static long UnstableCount { get { return _unstableCount; } }
    public static long RejectCount { get { return _rejectCount; } }
    public static double AverageMicros {
        get {
            if (_txCount == 0) return 0.0;
            return ((double)_txTicks * 1000000.0 / System.Diagnostics.Stopwatch.Frequency) / _txCount;
        }
    }
    public static void ResetStats() { _txCount = 0; _okCount = 0; _unstableCount = 0; _rejectCount = 0; _txTicks = 0; }

    static bool TimeExceeded() {
        return (System.Diagnostics.Stopwatch.GetTimestamp() - _txStart) > _txBudget;
    }

    static bool ExecNoResult(string name, ulong a, ulong b, int nValues) {
        _in[0] = a; _in[1] = b;
        UIntPtr ret;
        int hr = pawnio_execute(_h, name, _in, (UIntPtr)(uint)nValues, null, UIntPtr.Zero, out ret);
        if (hr < 0) { _lastError = name + " 失败 hr=0x" + hr.ToString("X8"); return false; }
        return true;
    }

    static bool ExecWithResult(string name, ulong a, int nValues, int max, out int value) {
        _in[0] = a;
        UIntPtr ret;
        int hr = pawnio_execute(_h, name, _in, (UIntPtr)(uint)nValues, _out, (UIntPtr)1u, out ret);
        value = -1;
        if (hr < 0) { _lastError = name + " 失败 hr=0x" + hr.ToString("X8"); return false; }
        if ((ulong)ret != 1u) { _lastError = name + " 返回数量不符"; return false; }
        if (_out[0] > (ulong)max) { _lastError = name + " 结果宽度无效"; return false; }
        value = (int)_out[0];
        return true;
    }

    static bool Outb(ulong reg, ulong val)      { return ExecNoResult("ioctl_superio_outb", reg, val, 2); }
    static bool PioOutb(ulong port, ulong val)  { return ExecNoResult("ioctl_pio_outb", port, val, 2); }
    static bool SelectSlot(ulong slot)          { return ExecNoResult("ioctl_select_slot", slot, 0, 1); }
    static bool Inb(ulong reg, out int v)       { return ExecWithResult("ioctl_superio_inb", reg, 1, 255, out v); }
    static bool Inw(ulong reg, out int v)       { return ExecWithResult("ioctl_superio_inw", reg, 1, 65535, out v); }

    // 读 1 个 EC 字节，与 PowerShell 的 Get-MemoryPlan 完全一致（5 写 1 读）。
    // 这条路径保持原样不动，专供自检对照用。
    static bool ReadByteFull(int addr, out int v) {
        v = -1;
        if (TimeExceeded()) { _lastError = "EC 事务超时"; return false; }
        if (!Outb(0x2E, 0x11)) return false;
        if (!Outb(0x2F, (ulong)((addr >> 8) & 0xFF))) return false;
        if (!Outb(0x2E, 0x10)) return false;
        if (!Outb(0x2F, (ulong)(addr & 0xFF))) return false;
        if (!Outb(0x2E, 0x12)) return false;
        return Inb(0x2F, out v);
    }

    // 读 1 个 EC 字节，4 次调用版：索引值/高字节/低字节没变就不重写。
    // 同一 bank、连续地址下每次读从 6 次降到 4 次；配合"同一 bank 内连续读"，
    // 实际每字节稳定 4 次。写入内容完全等价，只是省掉重复的寄存器写。
    static bool ReadByteFast(int addr, out int v) {
        v = -1;
        if (TimeExceeded()) { _lastError = "EC 事务超时"; return false; }
        int hi = (addr >> 8) & 0xFF, lo = addr & 0xFF;
        if (_curHi != hi) {
            if (!Outb(0x2E, 0x11)) return false; _curIdx = 0x11;
            if (!Outb(0x2F, (ulong)hi)) return false; _curHi = hi;
        }
        if (_curLo != lo) {
            if (!Outb(0x2E, 0x10)) return false; _curIdx = 0x10;
            if (!Outb(0x2F, (ulong)lo)) return false; _curLo = lo;
        }
        if (_curIdx != 0x12) {
            if (!Outb(0x2E, 0x12)) return false; _curIdx = 0x12;
        }
        return Inb(0x2F, out v);
    }

    static bool ReadByte(int addr, out int v) {
        if (_useFullRead) { return ReadByteFull(addr, out v); }
        return ReadByteFast(addr, out v);
    }

    // 返回值：ST_OK 成功；ST_UNSTABLE 双读不一致（等同 PowerShell 版返回 $null）；其余为失败
    // fullVerify=true  ：每帧都校验芯片 ID/版本 + EC 身份/配置/风扇归属（原语义）
    // fullVerify=false ：只进配置模式、双读采样、恢复退出。身份/配置校验由调用方隔若干帧做一次，
    //                    每帧原生调用从约 220 次降到约 44 次。
    public static int Sample(out int fn, out int row, out int col, out int timer) {
        return Sample(out fn, out row, out col, out timer, true);
    }

    public static int Sample(out int fn, out int row, out int col, out int timer, bool fullVerify) {
        fn = 0; row = -1; col = -1; timer = 0;
        if (_h == IntPtr.Zero) { _lastError = "未绑定 PawnIO 句柄"; return ST_IOFAIL; }
        if (_bus == IntPtr.Zero) {
            _bus = CreateMutexW(IntPtr.Zero, false, "Global\\Access_ISABUS.HTP.Method");
        }
        bool acquired = false;
        if (_bus != IntPtr.Zero) {
            uint w = WaitForSingleObject(_bus, 0);
            // 0x80 = WAIT_ABANDONED：上一个持有者进程异常退出，所有权已经转给我们，
            // 必须当成"拿到了"并在结束时 ReleaseMutex，否则这个互斥量会被永久占住，
            // 之后所有读 ISA 的进程（包括本机其他工具）都拿不到。
            acquired = (w == 0 || w == 0x80);
        }
        if (!acquired) { _lastError = "ISA 总线被其他客户端占用"; return ST_BUSY; }

        _txStart = System.Diagnostics.Stopwatch.GetTimestamp();
        _txBudget = _txStart + (long)(0.5 * System.Diagnostics.Stopwatch.Frequency);
        _txCount++;
        _lastError = "";

        int savedSel = -1, savedHigh = -1, savedLow = -1;
        bool entered = false, modified = false;
        int code = ST_OK;
        try {
            // ---- 进入 superio 配置模式 ----
            if (!SelectSlot(1)) { code = ST_IOFAIL; return code; }
            if (!PioOutb(0x4E, 0x87) || !PioOutb(0x4E, 0x01) ||
                !PioOutb(0x4E, 0x55) || !PioOutb(0x4E, 0xAA)) { code = ST_IOFAIL; return code; }
            entered = true;

            int id1, id2, rev;
            if (fullVerify) {
                if (!Inw(0x20, out id1) || !Inw(0x20, out id2)) { code = ST_IOFAIL; return code; }
                if (id1 != 0x5571 || id2 != 0x5571) { _lastError = "芯片 ID 不一致（应为 IT5571）"; code = ST_REJECT; return code; }
                if (!Inb(0x22, out rev)) { code = ST_IOFAIL; return code; }
                if (rev != 2) { _lastError = "芯片版本不符（应为 2）"; code = ST_REJECT; return code; }
            }

            // 接管配置指针前先记录原值；退出时无条件回填
            if (!Inb(0x2E, out savedSel)) { code = ST_IOFAIL; return code; }
            if (!Outb(0x2E, 0x11)) { code = ST_IOFAIL; return code; }
            if (!Inb(0x2F, out savedHigh)) { code = ST_IOFAIL; return code; }
            if (!Outb(0x2E, 0x10)) { code = ST_IOFAIL; return code; }
            if (!Inb(0x2F, out savedLow)) { code = ST_IOFAIL; return code; }
            modified = true;   // 0x2F 已被本事务改写，退出前必须回填
            // 缓存寄存器现状：索引停在 0x10，高/低地址寄存器就是刚读到的原值
            _curIdx = 0x10; _curHi = savedHigh; _curLo = savedLow;

            int v;
            int mode0 = -1, mode1 = -1, target = -1;
            bool manual = false;
            if (fullVerify) {
                for (int i = 0; i < IDENTITY_ADDR.Length; i++) {
                    if (!ReadByte(IDENTITY_ADDR[i], out v)) { code = ST_IOFAIL; return code; }
                    if (v != IDENTITY_VAL[i]) { _lastError = "EC 身份字节不符（应为 00/04/00）"; code = ST_REJECT; return code; }
                }
                for (int i = 0; i < CONFIG_KEY.Length; i++) {
                    if (!ReadByte(CONFIG_KEY[i], out v)) { code = ST_IOFAIL; return code; }
                    if (v != CONFIG_VAL[i]) { _lastError = "EC 配置不符 0x" + CONFIG_KEY[i].ToString("X"); code = ST_REJECT; return code; }
                }

                if (!ReadByte(0x440, out mode0) || !ReadByte(0x441, out mode1)) { code = ST_IOFAIL; return code; }
                if (mode0 == 0x10 && mode1 == 0x10) { manual = false; }
                else if (mode0 == 0x90 && mode1 == 0x10) {
                    manual = true;
                    if (!ReadByte(0x444, out target)) { code = ST_IOFAIL; return code; }
                    if (target < 0 || target > 255) { _lastError = "手动风扇目标无效"; code = ST_REJECT; return code; }
                    int dcr, dcrActual;
                    if (!ReadByte(0x1802, out dcr) || !ReadByte(0x446, out dcrActual)) { code = ST_IOFAIL; return code; }
                    if (Math.Abs(dcr - dcrActual) > 2) { _lastError = "手动 DCR 与实际字段不一致"; code = ST_REJECT; return code; }
                } else { _lastError = "风扇通道必须处于 EC 自动或已确认的手动模式"; code = ST_REJECT; return code; }
            }

            // ---- 双读采样 ----
            int ca1, r1, c1, tm, ca2, r2, c2;
            if (!ReadByte(0xCA, out ca1)) { code = ST_IOFAIL; return code; }
            if (!ReadByte(0xFA, out r1) || !ReadByte(0xFB, out c1) || !ReadByte(0x25, out tm)) { code = ST_IOFAIL; return code; }
            if (!ReadByte(0xCA, out ca2) || !ReadByte(0xFA, out r2) || !ReadByte(0xFB, out c2)) { code = ST_IOFAIL; return code; }
            if (((ca1 & 4) != 0) != ((ca2 & 4) != 0) || r1 != r2 || c1 != c2) { code = ST_UNSTABLE; return code; }

            // 观察期间风扇归属不得变化（仅全校验帧做，逐帧做没有额外信息量）
            if (fullVerify) {
                if (!ReadByte(0x440, out mode0) || !ReadByte(0x441, out mode1)) { code = ST_IOFAIL; return code; }
                if (manual) {
                    if (mode0 != 0x90 || mode1 != 0x10) { _lastError = "按键观察期间风扇归属变化"; code = ST_REJECT; return code; }
                    if (!ReadByte(0x444, out v)) { code = ST_IOFAIL; return code; }
                    if (v != target) { _lastError = "按键观察期间风扇目标变化"; code = ST_REJECT; return code; }
                } else {
                    if (mode0 != 0x10 || mode1 != 0x10) { _lastError = "按键观察期间风扇归属变化"; code = ST_REJECT; return code; }
                }
            }

            fn = (ca1 & 4) != 0 ? 1 : 0;
            row = r1; col = c1; timer = tm;
            code = ST_OK;
            return code;
        } finally {
            // 无论成功失败都要恢复选择器并退出配置模式
            if (entered) {
                if (modified && savedHigh >= 0 && savedLow >= 0) {
                    Outb(0x2E, 0x11); Outb(0x2F, (ulong)savedHigh);
                    Outb(0x2E, 0x10); Outb(0x2F, (ulong)savedLow);
                }
                if (savedSel >= 0) { Outb(0x2E, (ulong)savedSel); }
                Outb(2, 2);
            }
            _txTicks += System.Diagnostics.Stopwatch.GetTimestamp() - _txStart;
            if (code == ST_OK) _okCount++;
            else if (code == ST_UNSTABLE) _unstableCount++;
            else if (code == ST_REJECT) _rejectCount++;
            if (acquired) { try { ReleaseMutex(_bus); } catch { } }
        }
    }

    // 自检：同一时刻分别用"6 次调用/字节"和"4 次调用/字节 + 跳过冗余校验"各读一遍，
    // 比对 Fn/row/col 是否一致（0x25 计时器本来就每帧在变，不参与比对）。
    public static string SelfCheck(int rounds) {
        int mismatch = 0, fail = 0, ok = 0;
        string detail = "";
        for (int i = 0; i < rounds; i++) {
            int f1, r1, c1, t1, f2, r2, c2, t2;
            int k1 = SampleFull(out f1, out r1, out c1, out t1);
            int k2 = Sample(out f2, out r2, out c2, out t2, false);
            if (k1 != 0 || k2 != 0) { fail++; continue; }
            ok++;
            if (f1 != f2 || r1 != r2 || c1 != c2) {
                mismatch++;
                if (detail.Length < 300) {
                    detail += " [full=" + f1 + "/" + r1 + "/" + c1 + " fast=" + f2 + "/" + r2 + "/" + c2 + "]";
                }
            }
        }
        return string.Format("对照 {0} 轮：一致 {1}，不一致 {2}，失败 {3}，平均 {4:N0}us{5}",
            rounds, ok - mismatch, mismatch, fail, AverageMicros, detail);
    }

    // 强制走 6 次调用/字节的原始读法（自检基准）
    static int SampleFull(out int fn, out int row, out int col, out int timer) {
        _useFullRead = true;
        try { return Sample(out fn, out row, out col, out timer, true); }
        finally { _useFullRead = false; }
    }
    static bool _useFullRead;
}
'@
}

# ---------- 显示器状态监听 ----------
# 目的：合盖/息屏进入 Modern Standby 后，脚本必须停止 EC 轮询（原 90ms 一次 = 每秒 11 次
# ISA 事务 + 计时器请求），否则 Software DRIPS 永远连不上、SW 驻留率恒为 0%。
# 做法：向系统注册 GUID_CONSOLE_DISPLAY_STATE 电源通知，由系统在显示器熄灭/点亮时推送，
# 脚本本身零轮询（熄屏期间线程阻塞在事件等待上，不产生任何唤醒）。
if (-not ('BlueKeyDisplayWatcher' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Threading;

public static class BlueKeyDisplayWatcher {
    const uint WM_POWERBROADCAST       = 0x0218;
    const int  PBT_APMSUSPEND          = 0x0004;
    const int  PBT_APMRESUMESUSPEND    = 0x0007;
    const int  PBT_APMRESUMEAUTOMATIC  = 0x0012;
    const int  PBT_POWERSETTINGCHANGE  = 0x8013;
    const uint DEVICE_NOTIFY_WINDOW_HANDLE = 0;
    const uint WS_POPUP                = 0x80000000u;

    [StructLayout(LayoutKind.Sequential)]
    struct POWERBROADCAST_SETTING {
        public Guid PowerSetting;
        public uint DataLength;
        public byte Data;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct POINT { public int X; public int Y; }
    [StructLayout(LayoutKind.Sequential)]
    struct MSG {
        public IntPtr hwnd;
        public uint   message;
        public IntPtr wParam;
        public IntPtr lParam;
        public uint   time;
        public POINT  pt;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct WNDCLASS {
        public uint   style;
        public IntPtr lpfnWndProc;
        public int    cbClsExtra;
        public int    cbWndExtra;
        public IntPtr hInstance;
        public IntPtr hIcon;
        public IntPtr hCursor;
        public IntPtr hbrBackground;
        public string lpszMenuName;
        public string lpszClassName;
    }

    delegate IntPtr WndProcDelegate(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr GetModuleHandle(string name);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern ushort RegisterClassW(ref WNDCLASS wc);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateWindowExW(uint exStyle, string cls, string name, uint style,
        int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr inst, IntPtr param);
    [DllImport("user32.dll", SetLastError = true)]
    static extern IntPtr DefWindowProcW(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")]
    static extern int GetMessageW(out MSG msg, IntPtr hWnd, uint min, uint max);
    [DllImport("user32.dll")]
    static extern bool TranslateMessage(ref MSG msg);
    [DllImport("user32.dll")]
    static extern IntPtr DispatchMessage(ref MSG msg);
    [DllImport("user32.dll", SetLastError = true)]
    static extern IntPtr RegisterPowerSettingNotification(IntPtr recipient, ref Guid guid, uint flags);

    static Guid _displayGuid = new Guid("6FE69556-704A-47A0-8F24-C28D936FDA47");
    static readonly string _cls = "BlueKeyDisplayWatcherWnd";
    static WndProcDelegate _proc;
    static Thread _thread;
    static IntPtr _hwnd = IntPtr.Zero;
    static IntPtr _reg  = IntPtr.Zero;
    static volatile bool _off;
    static volatile bool _ready;
    static string _lastError = "";
    static int _offCount;
    static readonly ManualResetEvent _started = new ManualResetEvent(false);
    static readonly AutoResetEvent   _screenOn = new AutoResetEvent(false);

    public static bool IsOff      { get { return _off; } }
    public static bool IsReady    { get { return _ready; } }
    public static string LastError { get { return _lastError; } }
    public static int  OffCount   { get { return _offCount; } }
    public static IntPtr Handle   { get { return _hwnd; } }

    static void SetState(bool off) {
        if (off == _off) return;
        _off = off;
        if (off) { Interlocked.Increment(ref _offCount); }
        else { _screenOn.Set(); }
    }

    static IntPtr WndProc(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam) {
        try {
            if (msg == WM_POWERBROADCAST) {
                int evt = wParam.ToInt32();
                if (evt == PBT_POWERSETTINGCHANGE) {
                    POWERBROADCAST_SETTING ps = (POWERBROADCAST_SETTING)Marshal.PtrToStructure(lParam, typeof(POWERBROADCAST_SETTING));
                    if (ps.PowerSetting == _displayGuid) { SetState(ps.Data == 0); }
                } else if (evt == PBT_APMSUSPEND) {
                    SetState(true);
                } else if (evt == PBT_APMRESUMESUSPEND || evt == PBT_APMRESUMEAUTOMATIC) {
                    SetState(false);
                }
            }
        } catch { }
        return DefWindowProcW(hWnd, msg, wParam, lParam);
    }

    static void Loop() {
        try {
            _proc = new WndProcDelegate(WndProc);
            WNDCLASS wc = new WNDCLASS();
            wc.lpfnWndProc   = Marshal.GetFunctionPointerForDelegate(_proc);
            wc.hInstance     = GetModuleHandle(null);
            wc.lpszClassName = _cls;
            ushort atom = RegisterClassW(ref wc);
            if (atom == 0 && Marshal.GetLastWin32Error() != 1410) {
                _lastError = "RegisterClassW err=" + Marshal.GetLastWin32Error();
                _started.Set();
                return;
            }
            // 普通顶层窗口（不显示），才能同时收到 WM_POWERBROADCAST 广播；
            // 消息专用窗口(HWND_MESSAGE)收不到广播，这里不能用。
            _hwnd = CreateWindowExW(0, _cls, "BlueKeyDisplayWatcher", WS_POPUP,
                0, 0, 0, 0, IntPtr.Zero, IntPtr.Zero, wc.hInstance, IntPtr.Zero);
            if (_hwnd == IntPtr.Zero) {
                _lastError = "CreateWindowExW err=" + Marshal.GetLastWin32Error();
                _started.Set();
                return;
            }
            _reg = RegisterPowerSettingNotification(_hwnd, ref _displayGuid, DEVICE_NOTIFY_WINDOW_HANDLE);
            if (_reg == IntPtr.Zero) {
                _lastError = "RegisterPowerSettingNotification err=" + Marshal.GetLastWin32Error();
            }
            _ready = true;
            _started.Set();
            MSG msg;
            while (GetMessageW(out msg, IntPtr.Zero, 0, 0) > 0) {
                TranslateMessage(ref msg);
                DispatchMessage(ref msg);
            }
        } catch (Exception ex) {
            _lastError = ex.GetType().Name + ": " + ex.Message;
            try { _started.Set(); } catch { }
        } finally {
            _ready = false;
        }
    }

    public static bool Start() {
        if (_thread != null) { return _ready || _started.WaitOne(0); }
        _thread = new Thread(Loop);
        _thread.IsBackground = true;
        _thread.Name = "BlueKeyDisplayWatcher";
        _thread.SetApartmentState(ApartmentState.STA);
        _thread.Start();
        _started.WaitOne(3000);
        return _ready;
    }

    // 熄屏期间阻塞等待"点亮"事件：不占用 CPU、不产生周期性唤醒。
    public static bool WaitScreenOn(int ms) { return _screenOn.WaitOne(ms); }
}
'@
}

# 把脚本顶部的过滤开关交给 C# 侧（每次运行都重新设置，改配置后无需重启进程）
try {
    [BlueKeyAudioNative]::SkipUnplugged = [bool]$SKIP_UNPLUGGED
    [BlueKeyAudioNative]::SkipSpdif     = [bool]$SKIP_SPDIF
    [BlueKeyAudioNative]::SkipNames     = [string[]]@($SKIP_NAMES)
} catch {}

function Test-Admin { return [BlueKeyAudioNative]::IsUserAnAdmin() }

function Assert-Hr([int]$hr, [string]$operation) {
    if ($hr -lt 0) { throw ("{0} failed: HRESULT 0x{1:X8}" -f $operation, ([uint32]$hr)) }
}

function Get-Sha256([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { throw "缺少文件: $path" }
    return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Assert-File([string]$path, [string]$sha, [int]$size = -1) {
    if (-not (Test-Path -LiteralPath $path)) { throw "缺少文件: $path" }
    if ($size -ge 0 -and (Get-Item -LiteralPath $path).Length -ne $size) { throw "文件大小不符: $path" }
    $actual = Get-Sha256 $path
    if ($actual -ne $sha) { throw "文件哈希不符: $path (实际 $actual)" }
}

# ---------- PawnIO 封装 ----------
function Initialize-Pawn {
    Assert-File $DLL_FILE $DLL_SHA256
    [void][BlueKeyAudioNative]::SetDllDirectory((Split-Path -Parent $DLL_FILE))
}

function Get-PawnVersion {
    [uint32]$value = 0
    Assert-Hr ([BlueKeyAudioNative]::pawnio_version([ref]$value)) 'pawnio_version'
    $v = [uint64]$value
    return ("{0}.{1}.{2}" -f ($v -shr 16), (($v -shr 8) -band 255), ($v -band 255))
}

function Open-Pawn {
    [IntPtr]$handle = [IntPtr]::Zero
    Assert-Hr ([BlueKeyAudioNative]::pawnio_open([ref]$handle)) 'pawnio_open'
    if ($handle -eq [IntPtr]::Zero -or $handle -eq [IntPtr](-1)) { throw 'pawnio_open 返回无效句柄' }
    $script:Handle = $handle
}

function Load-PawnModule {
    Assert-File $MODULE_FILE $MODULE_SHA256 $MODULE_SIZE
    $blob = [System.IO.File]::ReadAllBytes($MODULE_FILE)
    Assert-Hr ([BlueKeyAudioNative]::pawnio_load($script:Handle, $blob, [UIntPtr][uint64]$blob.Length)) 'pawnio_load'
}

function Close-Pawn {
    if ($script:Handle -ne [IntPtr]::Zero) {
        $h = $script:Handle
        $script:Handle = [IntPtr]::Zero
        Assert-Hr ([BlueKeyAudioNative]::pawnio_close($h)) 'pawnio_close'
    }
}

function Invoke-Ioctl([string]$name, [object[]]$values, [int]$count) {
    $in = [UInt64[]]@($values)
    if ($count -gt 0) { $out = New-Object 'UInt64[]' $count } else { $out = $null }
    [UIntPtr]$returned = [UIntPtr]::Zero
    $hr = [BlueKeyAudioNative]::pawnio_execute($script:Handle, $name, $in,
        [UIntPtr][uint64]$in.Length, $out, [UIntPtr][uint64]$count, [ref]$returned)
    Assert-Hr $hr $name
    if ([uint64]$returned -ne [uint64]$count) { throw "ioctl 返回数量不符: $name" }
    if ($count -gt 0) { return [uint64]$out[0] }
    return $null
}

# ---------- ISA 互斥量 ----------
function New-IsaMutex {
    $h = [BlueKeyAudioNative]::CreateMutexW([IntPtr]::Zero, $false, $ISA_MUTEX)
    if ($h -eq [IntPtr]::Zero) { throw "CreateMutexW 失败: $([Runtime.InteropServices.Marshal]::GetLastWin32Error())" }
    $r = [BlueKeyAudioNative]::WaitForSingleObject($h, 0)
    # 0x80 = WAIT_ABANDONED：上一持有者异常退出，所有权已转移给我们，必须视为已获得，
    # 否则关句柄时不会释放，这个全局互斥量就被永久占住（本机其他读 EC 的工具全部被挡）。
    if ($r -eq 0 -or $r -eq 0x80) { return @{ Handle = $h; Acquired = $true } }
    [void][BlueKeyAudioNative]::CloseHandle($h)
    if ($r -eq 0x102) { return @{ Handle = [IntPtr]::Zero; Acquired = $false } }
    throw "ISA 互斥量获取失败: 0x{0:X}" -f $r
}

function Close-IsaMutex($m) {
    if ($m.Acquired -and $m.Handle -ne [IntPtr]::Zero) { [void][BlueKeyAudioNative]::ReleaseMutex($m.Handle) }
    if ($m.Handle -ne [IntPtr]::Zero) { [void][BlueKeyAudioNative]::CloseHandle($m.Handle) }
}

# ---------- 只读 EC 事务守卫 ----------
function New-Guard([double]$deadline) {
    return @{
        Deadline = $deadline; Header = 0; Step = 0; Plan = $null
        Ids = (New-Object System.Collections.ArrayList)
        IdentityBytes = (New-Object System.Collections.ArrayList)
        Revision = $null; SavedSelector = $null; SavedHigh = $null; SavedLow = $null
        Selector = $null; High = $null; Low = $null
        Entered = $false; PointerModified = $false; Failed = $false
        Cleaning = $false; Exited = $false; Ready = $false; Manual = $false
        Target = $null
    }
}

function Reject-Guard($g, [string]$message) { $g.Failed = $true; throw $message }

function Get-MemoryPlan($g) {
    $addr = [int]$g.Plan[0]
    return @(
        @{ n = 'ioctl_superio_outb'; v = @(0x2E, 0x11);     c = 0 },
        @{ n = 'ioctl_superio_outb'; v = @(0x2F, ($addr -shr 8)); c = 0 },
        @{ n = 'ioctl_superio_outb'; v = @(0x2E, 0x10);     c = 0 },
        @{ n = 'ioctl_superio_outb'; v = @(0x2F, ($addr -band 255)); c = 0 },
        @{ n = 'ioctl_superio_outb'; v = @(0x2E, 0x12);     c = 0 },
        @{ n = 'ioctl_superio_inb';  v = @(0x2F);           c = 1 }
    )
}

function Test-SameRequest($a, $b) {
    if ($a.n -ne $b.n -or $a.c -ne $b.c) { return $false }
    $av = @($a.v); $bv = @($b.v)
    if ($av.Count -ne $bv.Count) { return $false }
    for ($i = 0; $i -lt $av.Count; $i++) { if ($av[$i] -ne $bv[$i]) { return $false } }
    return $true
}

function Invoke-Guard($g, [string]$name, [object[]]$values, [int]$count) {
    $vals = @($values)
    $req = @{ n = $name; v = $vals; c = $count }
    if ($g.Exited -or ($g.Failed -and -not $g.Cleaning)) { throw '退出或失败后不允许原生请求' }

    if ($g.Cleaning) {
        $legal = $false
        if ($name -eq 'ioctl_superio_outb' -and $count -eq 0 -and $vals.Count -eq 2) {
            if ($vals[0] -eq 2 -and $vals[1] -eq 2 -and $g.Entered) { $legal = $true }
            elseif ($vals[0] -eq 0x2E) {
                $allowed = @(0x11, 0x10)
                if ($null -ne $g.SavedSelector) { $allowed += $g.SavedSelector }
                if ($vals[1] -in $allowed) { $legal = $true }
            }
            elseif ($vals[0] -eq 0x2F -and $g.Selector -in @(0x10, 0x11) -and $null -ne $g.SavedHigh -and $null -ne $g.SavedLow) {
                $expected = if ($g.Selector -eq 0x11) { $g.SavedHigh } else { $g.SavedLow }
                if ($vals[1] -eq $expected) { $legal = $true }
            }
        }
        if (-not $legal) { Reject-Guard $g '清理阶段只允许恢复选择器和退出' }
    }
    elseif ($g.Header -lt $HEADER_PLAN.Count) {
        if (-not (Test-SameRequest $req $HEADER_PLAN[$g.Header])) {
            Reject-Guard $g '请求超出固定配置头'
        }
        if ($name -eq 'ioctl_pio_outb') { $g.Entered = $true }
    }
    else {
        $plan = @(Get-MemoryPlan $g)
        if ($g.Step -lt 0 -or $g.Step -ge $plan.Count) {
            Reject-Guard $g '内存计划步骤越界'
        }
        if ($null -eq $g.Plan -or -not (Test-SameRequest $req $plan[$g.Step])) {
            Reject-Guard $g '请求超出固定内存地址计划'
        }
    }

    if (-not $g.Cleaning -and (Now) -ge $g.Deadline) { Reject-Guard $g 'EC 事务超时' }
    $result = Invoke-Ioctl $name $vals $count
    if ($count -gt 0) {
        $max = if ($name -eq 'ioctl_superio_inw') { 65535 } else { 255 }
        if ($null -eq $result -or $result -gt $max) { Reject-Guard $g '原生结果宽度无效' }
    }
    if ($name -eq 'ioctl_superio_outb' -and $vals[0] -eq 0x2E) { $g.Selector = $vals[1] }
    if ($name -eq 'ioctl_superio_outb' -and $vals[0] -eq 0x2F) {
        if ($g.Selector -eq 0x11) { $g.High = $vals[1] }
        if ($g.Selector -eq 0x10) { $g.Low = $vals[1] }
        if ($g.Selector -in @(0x10, 0x11)) { $g.PointerModified = $true }
    }

    if ($g.Cleaning) {
        if ($vals.Count -eq 2 -and $vals[0] -eq 2 -and $vals[1] -eq 2) { $g.Exited = $true }
    }
    elseif ($g.Header -lt $HEADER_PLAN.Count) {
        $index = $g.Header
        if ($index -in @(5, 6)) {
            [void]$g.Ids.Add($result)
            if ($result -ne 0x5571) { Reject-Guard $g '芯片 ID 重复读取不一致（应为 IT5571）' }
        }
        elseif ($index -eq 7) {
            $g.Revision = $result
            if ($result -ne 2) { Reject-Guard $g '芯片版本不符' }
        }
        elseif ($index -eq 8) { $g.SavedSelector = $result }
        elseif ($index -eq 10) { $g.SavedHigh = $result; $g.High = $result }
        elseif ($index -eq 12) { $g.SavedLow = $result; $g.Low = $result }
        $g.Header++
    }
    else {
        $g.Step++
        if ($g.Step -eq 6) {
            if ($g.IdentityBytes.Count -lt 6) { [void]$g.IdentityBytes.Add($result) }
            $g.Plan = $null; $g.Step = 0
        }
    }
    if (-not $g.Cleaning -and (Now) -ge $g.Deadline) { Reject-Guard $g 'EC 事务调用后超时' }
    return $result
}

function Test-ReadyAddress($g, [int]$address) {
    if ($g.Ready) { return $address -in @(0xCA, 0xFA, 0xFB, 0x25, 0x440, 0x441, 0x444, 0x1802, 0x446) }
    $allowed = @($script:IDENTITY_ADDRESSES) + @(0x440, 0x441, 0x444, 0x1802, 0x446)
    foreach ($k in $script:CONFIG_KEYS) { $allowed += [int]$k }
    return $address -in $allowed
}

function Read-Guard($g, [int]$address) {
    if ($g.Failed -or $null -ne $g.Plan -or -not (Test-ReadyAddress $g $address)) {
        Reject-Guard $g '守卫失败、地址未知或读取未完成'
    }
    if ($g.IdentityBytes.Count -lt 6 -and
        $address -ne $script:IDENTITY_ADDRESSES[$g.IdentityBytes.Count]) {
        Reject-Guard $g '只允许先做固定的重复身份读取'
    }
    $g.Plan = @($address, $null); $g.Step = 0
    $result = $null
    foreach ($req in (Get-MemoryPlan $g)) {
        $result = Invoke-Guard $g $req.n $req.v $req.c
    }
    return $result
}

function Start-Guard($g) {
    foreach ($req in $HEADER_PLAN) { [void](Invoke-Guard $g $req.n $req.v $req.c) }
    foreach ($addr in $script:IDENTITY_ADDRESSES) { [void](Read-Guard $g $addr) }
    $first = @($g.IdentityBytes[0..2]); $second = @($g.IdentityBytes[3..5])
    if (($first -join ',') -ne ($second -join ',') -or ($first -join ',') -ne ($IDENTITY -join ',')) {
        Reject-Guard $g '重复 EC 身份必须为 00/04/00'
    }
    for ($ci = 0; $ci -lt $script:CONFIG_KEYS.Count; $ci++) {
        $key = $script:CONFIG_KEYS[$ci]
        $expected = $script:CONFIG_VALUES[$ci]
        if ((Read-Guard $g $key) -ne $expected) { Reject-Guard $g ("EC 配置不符: 0x{0:X}" -f $key) }
    }
    $mode0 = Read-Guard $g 0x440; $mode1 = Read-Guard $g 0x441
    if ($mode0 -eq 0x10 -and $mode1 -eq 0x10) {
        $g.Manual = $false; $g.Target = $null
    }
    elseif ($mode0 -eq 0x90 -and $mode1 -eq 0x10) {
        $g.Manual = $true; $g.Target = Read-Guard $g 0x444
        if ($g.Target -lt 0 -or $g.Target -gt 255) { Reject-Guard $g '手动风扇目标无效' }
        if ([math]::Abs((Read-Guard $g 0x1802) - (Read-Guard $g 0x446)) -gt 2) {
            Reject-Guard $g '手动 DCR 与实际字段不一致'
        }
    }
    else { Reject-Guard $g '风扇通道必须处于 EC 自动或已确认的手动/曲线模式' }
    $g.Ready = $true
}

function Get-GuardSample($g) {
    $fn1 = [bool]((Read-Guard $g 0xCA) -band 4)
    $row = Read-Guard $g 0xFA
    $col = Read-Guard $g 0xFB
    $timer = Read-Guard $g 0x25
    $fn2 = [bool]((Read-Guard $g 0xCA) -band 4)
    if ($fn1 -ne $fn2 -or $row -ne (Read-Guard $g 0xFA) -or $col -ne (Read-Guard $g 0xFB)) { return $null }
    if ($g.Manual) {
        if ((Read-Guard $g 0x440) -ne 0x90 -or (Read-Guard $g 0x441) -ne 0x10 -or
            (Read-Guard $g 0x444) -ne $g.Target) { Reject-Guard $g '按键观察期间风扇归属变化' }
    }
    else {
        if ((Read-Guard $g 0x440) -ne 0x10 -or (Read-Guard $g 0x441) -ne 0x10) {
            Reject-Guard $g '按键观察期间风扇归属变化'
        }
    }
    return @{ fn = $fn1; row = $row; col = $col; timer = $timer }
}

function Invoke-Restore($g, [double]$deadline, [object[]]$values, [bool]$unbounded, $errors) {
    try {
        if (-not $unbounded -and (Now) -ge $deadline) { throw '清理超时' }
        [void](Invoke-Guard $g 'ioctl_superio_outb' $values 0)
    } catch { [void]$errors.Add($_.Exception.Message) }
}

function Clear-Guard($g) {
    $g.Cleaning = $true; $g.Plan = $null
    $deadline = (Now) + $CLEANUP_S
    $errors = New-Object System.Collections.ArrayList
    if ($g.Entered) {
        if ($g.PointerModified -and $null -ne $g.SavedHigh -and $null -ne $g.SavedLow) {
            Invoke-Restore $g $deadline @(0x2E, 0x11) $false $errors
            Invoke-Restore $g $deadline @(0x2F, $g.SavedHigh) $false $errors
            Invoke-Restore $g $deadline @(0x2E, 0x10) $false $errors
            Invoke-Restore $g $deadline @(0x2F, $g.SavedLow) $false $errors
        }
        if ($null -ne $g.SavedSelector) {
            Invoke-Restore $g $deadline @(0x2E, $g.SavedSelector) $false $errors
        }
        Invoke-Restore $g $deadline @(2, 2) $true $errors
    }
    return $errors
}

# ---------- 蓝键去抖状态机 ----------
function New-Detector {
    return @{ FnDown = $false; Time = $null; FnStart = $null; FnFrames = 0
              Coord = $null; Timer = 0; Pending = $null; LastPress = $null; QuietUntil = 0.0
              HoldFrames = 0; MissFrames = 0 }
}
function Reset-Detector($d) {
    $d.FnDown = $false; $d.Time = $null; $d.FnStart = $null; $d.FnFrames = 0
    $d.Coord = $null; $d.Timer = 0; $d.Pending = $null; $d.LastPress = $null; $d.QuietUntil = 0.0
    $d.HoldFrames = 0; $d.MissFrames = 0
}
function Update-Modifier($d, [bool]$fn, [int]$ms, [bool]$contiguous) {
    if (-not $contiguous) { $d.FnStart = 0; $d.FnFrames = 0 }
    elseif ($fn -and -not $d.FnDown) { $d.FnStart = $ms }
    elseif (-not $fn -and $d.FnDown) { $d.FnStart = $null }
    $d.FnDown = $fn
    $d.FnFrames = if ($fn) { $d.FnFrames + 1 } else { 0 }
}
function Feed-Detector($d, [bool]$fn, [int]$row, [int]$col, [int]$timer, [double]$now, $target = $KEY_COORD) {
    $ms = [int][math]::Round($now * 1000)
    if ($null -ne $d.Time -and $ms -lt $d.Time) { Reset-Detector $d }
    $contiguous = ($null -ne $d.Time -and ($ms - $d.Time) -ge 30 -and ($ms - $d.Time) -le 360)
    $coord = @($row, $col)
    if ($fn -or $coord[0] -ne $target[0] -or $coord[1] -ne $target[1] -or $timer -lt 0 -or $timer -gt 255) {
        $coord = $null; $timer = 0
    }
    # 注意：这里**不能**用"坐标消失"当松开判据。
    # 2026-12-13 逐帧轨迹实测：按下后 (5,10) 会在 EC 里锁存 13 秒，
    # 期间用户连续按 7 下，坐标一次都没变过（一直 5/10）。用坐标做闸门会把连按全部吞掉。
    # 真正能区分"新的一次按下"的只有 timer(0x25) 的重装载跳变（见下面的 fresh）。
    # 按住帧数：连续观测到同一目标坐标的帧数（相当于 FnFrames 在坐标侧的等价实现），
    # 单帧噪声只会得到 HoldFrames=1，无法满足 MIN_HOLD_FRAMES。
    if ($null -ne $coord -and $null -ne $d.Coord -and
        $coord[0] -eq $d.Coord[0] -and $coord[1] -eq $d.Coord[1]) {
        $d.HoldFrames = $d.HoldFrames + 1
    } elseif ($null -ne $coord) {
        $d.HoldFrames = 1
    } else {
        $d.HoldFrames = 0
    }
    $stable = $contiguous -and $fn -eq $d.FnDown -and -not $fn
    Update-Modifier $d $fn $ms $contiguous
    $event = $false
    if (-not $stable) { $d.Pending = $null }
    elseif ($null -ne $d.Pending -and $null -ne $coord -and
            $coord[0] -eq $d.Coord[0] -and $coord[1] -eq $d.Coord[1] -and
            ($d.Pending - $timer) -ge 2 -and ($d.Pending - $timer) -lt 48 -and
            $timer -lt $d.Timer -and $d.HoldFrames -ge $MIN_HOLD_FRAMES) {
        $event = $true; $d.LastPress = @($coord, $ms); $d.Pending = $null
    }
    elseif ($null -eq $coord -or $null -eq $d.Coord -or
            $coord[0] -ne $d.Coord[0] -or $coord[1] -ne $d.Coord[1] -or $timer -ge $d.Timer) {
        $fresh = ($null -eq $coord -or $null -eq $d.Coord -or
                  $coord[0] -ne $d.Coord[0] -or $coord[1] -ne $d.Coord[1] -or $timer -ge ($d.Timer + 3))
        $tooSoon = ($null -ne $d.LastPress -and $null -ne $coord -and
                    $coord[0] -eq $d.LastPress[0][0] -and $coord[1] -eq $d.LastPress[0][1] -and
                    ($ms - $d.LastPress[1]) -lt 230)
        $d.Pending = if ($fresh -and $timer -ge 12 -and -not $tooSoon) { $timer } else { $null }
    }
    $d.Coord = $coord; $d.Timer = $timer; $d.Time = $ms
    return $event
}
function Test-BluePress($d, $sample, [double]$now) {
    # 冷却窗口：距上次成功触发不足 SWITCH_COOLDOWN_S 秒时一律忽略，
    # 防止 EC 抖动或一次长按把一次按键判成多次（此前 18 秒切换 12 次即此原因）。
    if (($now - $script:LastFireAt) -lt $SWITCH_COOLDOWN_S) { return $false }
    if ($sample.fn) { $d.QuietUntil = $now + 0.36 }
    elseif ($now -lt $d.QuietUntil) { Reset-Detector $d }
    $hit = Feed-Detector $d $sample.fn $sample.row $sample.col $sample.timer $now
    if ($hit -and -not $sample.fn -and $now -ge $d.QuietUntil) {
        $script:LastFireAt = $now
        return $true
    }
    return $false
}

# ---------- 扩展键（上一页/下一页 -> 后退/前进）检测 ----------
# 与蓝键共用同一套去抖状态机（Feed-Detector），只是目标坐标不同、动作不同。
# 用一个独立的状态机实例和独立冷却，避免任何坐标锁存/冷却与蓝键互相干扰。
$script:LastExtraFireAt = -999.0
function New-ExtraCtx {
    return @{ Back = (New-Detector); Forward = (New-Detector) }
}
# 返回 @('Back'|'Forward'|$null)：识别到哪个扩展键按下。
# Back=(6,11) 上一页  Forward=(7,11) 下一页。缺省目标作扩展座标外部校验用。
function Test-ExtraKey($ctx, $sample, [double]$now) {
    if (($now - $script:LastExtraFireAt) -lt $SWITCH_COOLDOWN_S) { return $null }
    if ($sample.fn) { $ctx.Back.QuietUntil = $now + 0.36; $ctx.Forward.QuietUntil = $now + 0.36 }
    else { foreach ($k in @('Back', 'Forward')) { if ($now -lt $ctx.$k.QuietUntil) { Reset-Detector $ctx.$k } } }
    $hitBack = Feed-Detector $ctx.Back $sample.fn $sample.row $sample.col $sample.timer $now $KEY_FWD_BACK.Back
    $hitFwd  = Feed-Detector $ctx.Forward $sample.fn $sample.row $sample.col $sample.timer $now $KEY_FWD_BACK.Forward
    $res = $null
    if ($hitBack -and -not $sample.fn -and $now -ge $ctx.Back.QuietUntil) { $res = 'Back' }
    elseif ($hitFwd -and -not $sample.fn -and $now -ge $ctx.Forward.QuietUntil) { $res = 'Forward' }
    if ($null -ne $res) { $script:LastExtraFireAt = $now }
    return $res
}
function Send-BrowserNav([string]$which) {
    try {
        if ($which -eq 'Back') { [BlueKeyKeys]::Back() } else { [BlueKeyKeys]::Forward() }
        Write-Log ("扩展键触发: {0} -> 浏览器{1}" -f $which, $(if ($which -eq 'Back') { '后退' } else { '前进' }))
        return $true
    } catch {
        Write-Log ("ERROR: 发送{0}失败 -> {1}" -f $which, $_.Exception.Message)
        return $false
    }
}

# ---------- 动作：循环切换音频输出 ----------
function Switch-AudioOutput([bool]$quiet = $false) {
    try {
        $report = [BlueKeyAudioNative]::CycleAudioOutput()
        Write-Log ("音频输出已切换: {0}" -f $report)
        Show-Osd ([BlueKeyAudioNative]::LastTargetName) ("音频输出 {0} / {1}" -f `
            [BlueKeyAudioNative]::LastPos, [BlueKeyAudioNative]::LastTotal)
        if (-not $quiet) { Write-Host "音频输出已切换: $report" }
        return $true
    } catch {
        $msg = $_.Exception.Message
        Write-Log ("ERROR: 切换音频输出失败 -> {0}" -f $msg)
        if (-not $quiet) { Write-Host "切换音频输出失败: $msg" }
        return $false
    }
}

# ---------- 提权 / 自启 ----------
function Request-Elevation {
    $ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $fwd = @()
    foreach ($a in $args) { if ($a -ne '-Elevated') { $fwd += $a } }
    $parts = @('-NoProfile', '-ExecutionPolicy', 'Bypass', ('"' + $SCRIPT_FILE + '"')) + $fwd + @('-Elevated')
    $params = ($parts -join ' ')
    $ret = [BlueKeyAudioNative]::ShellExecuteW([IntPtr]::Zero, 'runas', $ps, $params, '', 1)
    if ([int64]$ret -le 32) { throw "UAC 提权失败: ShellExecuteW=$ret" }
}

function Get-MonitorProcesses {
    # 拼接文件名，避免本进程自己的命令行出现完整字面量而被误判（并排除自身）
    $names = @(('BlueKey' + 'Audio.ps1'), ('BlueKey' + '.ps1'), ('蓝键关屏' + '.ps1'), ('蓝键切音频' + '.ps1'))
    $result = @()
    foreach ($p in (Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue)) {
        if ($p.ProcessId -eq $PID) { continue }
        $cmd = [string]$p.CommandLine
        if ([string]::IsNullOrEmpty($cmd)) { continue }
        foreach ($n in $names) {
            if ($cmd.IndexOf($n, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $result += $p; break }
        }
    }
    return $result
}

function Stop-MonitorProcesses {
    $procs = @(Get-MonitorProcesses)
    if ($procs.Count -eq 0) { Write-Host '没有正在运行的蓝键监控进程。'; return }
    foreach ($p in $procs) {
        try {
            Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop
            Write-Host ("已停止监控进程 PID {0}" -f $p.ProcessId)
        } catch {
            Write-Host ("停止进程 PID {0} 失败: {1}" -f $p.ProcessId, $_.Exception.Message)
        }
    }
    Start-Sleep -Milliseconds 400
}

function Install-Task {
    $ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arg = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Elevated' -f $INSTALLED_PS1
    $action = New-ScheduledTaskAction -Execute $ps -Argument $arg
    $trigger = New-ScheduledTaskTrigger -AtLogOn
    $settings = New-ScheduledTaskSettingsSet -Hidden -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    # 关键：允许电池供电时也启动。笔记本拔电源重启时，默认 DisallowStartIfOnBatteries=True 会导致任务被跳过（"重启后失效"的根因）。
    $settings.DisallowStartIfOnBatteries = $false
    $settings.StartWhenAvailable = $true
    $principal = New-ScheduledTaskPrincipal -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName $TASK_NAME -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
}

function Copy-Payload {
    if (-not (Test-Path -LiteralPath $INSTALL_DIR)) {
        New-Item -ItemType Directory -Path $INSTALL_DIR -Force | Out-Null
    }
    if (-not [string]::Equals([IO.Path]::GetFullPath($SCRIPT_FILE), [IO.Path]::GetFullPath($INSTALLED_PS1), [StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -LiteralPath $SCRIPT_FILE -Destination $INSTALLED_PS1 -Force
    }
    if (-not [string]::Equals([IO.Path]::GetFullPath($MODULE_FILE), [IO.Path]::GetFullPath($INSTALLED_MOD), [StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -LiteralPath $MODULE_FILE -Destination $INSTALLED_MOD -Force
    }
    Write-Host "已复制文件到 $INSTALL_DIR"
}

function Remove-InstallDir([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return }
    try {
        Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop
        Write-Host "已删除目录 $path"
    } catch {
        Write-Host ("删除目录 {0} 失败: {1}" -f $path, $_.Exception.Message)
    }
}

function Install-Autostart {
    if (-not (Test-Admin)) { throw '注册计划任务需要管理员权限；请先用 .bat 或已提权的 PowerShell 运行。' }
    Copy-Payload
    Install-Task
    foreach ($t in $LEGACY_TASKS) {
        $old = Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
        if ($null -ne $old) { Unregister-ScheduledTask -TaskName $t -Confirm:$false }
    }
    Write-Host "已注册登录自启任务: $TASK_NAME（最高权限，无 UAC 弹窗，运行 $INSTALLED_PS1）"
}

function Install-RunKey {
    if (-not (Test-Admin)) { throw '安装注册表自启需要管理员权限；请先用 .bat 或已提权 PowerShell 运行。' }
    Copy-Payload

    # 登录时触发、最高权限、隐藏窗口的任务（主入口，系统直接启动，最可靠）
    Install-Task

    # HKCU Run 项作为辅助入口；脚本内有单实例 Mutex，两个入口都触发也只会跑一个
    $ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $value = '"{0}" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command "Start-ScheduledTask -TaskName {1}"' -f $ps, $TASK_NAME
    New-ItemProperty -Path $RUN_PATH -Name $RUN_NAME -Value $value -PropertyType String -Force | Out-Null

    foreach ($t in $LEGACY_TASKS) {
        $old = Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
        if ($null -ne $old) { Unregister-ScheduledTask -TaskName $t -Confirm:$false }
    }
    foreach ($r in $LEGACY_RUNS) {
        if (Test-Path $RUN_PATH) { Remove-ItemProperty -Path $RUN_PATH -Name $r -ErrorAction SilentlyContinue }
    }

    Write-Host "已写入注册表 Run 项: $RUN_PATH\$RUN_NAME"
    Write-Host "任务 $TASK_NAME 已就绪（最高权限、隐藏窗口，运行 $INSTALLED_PS1）"
    Write-Host '登录后：注册表 Run 项静默触发任务，无窗口、无 UAC 弹窗。'
}

function Uninstall-Autostart {
    # 1) 停进程（含旧的 Win+D 监控进程）
    Stop-MonitorProcesses

    # 2) 删任务（新 + 旧）
    Unregister-ScheduledTask -TaskName $TASK_NAME -Confirm:$false -ErrorAction SilentlyContinue
    foreach ($t in $LEGACY_TASKS) {
        Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue
    }

    # 3) 删 Run 项（新 + 旧）
    if (Test-Path $RUN_PATH) {
        Remove-ItemProperty -Path $RUN_PATH -Name $RUN_NAME -ErrorAction SilentlyContinue
        foreach ($r in $LEGACY_RUNS) { Remove-ItemProperty -Path $RUN_PATH -Name $r -ErrorAction SilentlyContinue }
    }

    # 4) 删安装目录（新 + 旧）
    Remove-InstallDir $INSTALL_DIR
    foreach ($d in $LEGACY_DIRS) { Remove-InstallDir $d }

    Write-Host '已删除计划任务、注册表 Run 项、安装目录与监控进程（含旧版 Win+D 残留）。'
}

function Test-Environment {
    if (-not (Test-Admin)) { Write-Host '未以管理员身份运行；请用 .bat 启动或在已提权的 PowerShell 中运行。'; return $false }
    Initialize-Pawn
    $version = Get-PawnVersion
    if ($version -ne '2.0.0') { throw "需要 PawnIOLib 2.0.0，实际为 $version" }
    $blobHash = Get-Sha256 $MODULE_FILE
    Open-Pawn
    try { Load-PawnModule } finally { Close-Pawn }
    Write-Host "OK: PawnIO $version, 模块 $($blobHash.Substring(0,12))..."
    return $true
}

function Invoke-Selftest {
    $script:LastFireAt = -999.0
    $d = New-Detector
    $now = (Now)
    [void](Test-BluePress $d @{ fn = $false; row = -1; col = -1; timer = 0 } $now)
    [void](Test-BluePress $d @{ fn = $false; row = 5; col = 10; timer = 36 } ($now + 0.09))
    $hit = Test-BluePress $d @{ fn = $false; row = 5; col = 10; timer = 32 } ($now + 0.18)
    if (-not $hit) { throw '蓝键状态机自检失败：未识别有效按下' }
    # 冷却窗口：紧随其后的同一序列必须被抑制（原来这里会再切一次）
    $spam = Test-BluePress $d @{ fn = $false; row = 5; col = 10; timer = 28 } ($now + 0.27)
    if ($spam) { throw '蓝键状态机自检失败：冷却窗口未生效，连发未被抑制' }
    $fnHit = Test-BluePress $d @{ fn = $true; row = 5; col = 10; timer = 32 } ($now + 2.58)
    if ($fnHit) { throw '蓝键状态机自检失败：误接受 Fn 残留' }
    # 单帧噪声不得触发：目标坐标只出现一帧
    $script:LastFireAt = -999.0
    $n = New-Detector
    [void](Test-BluePress $n @{ fn = $false; row = 5; col = 10; timer = 36 } $now)
    $noise = Test-BluePress $n @{ fn = $false; row = -1; col = -1; timer = 0 } ($now + 0.09)
    if ($noise) { throw '蓝键状态机自检失败：单帧噪声被误判为按下' }
    # 坐标锁存下连续按键：EC 把上一次按键的坐标锁住十几秒，松手也不会变，
    # 所以"连续按 N 下"期间坐标一次都不变，唯一信号是 timer 重装载。
    # 下面的帧序列就是 2026-12-13 逐帧轨迹里真实抓到的形状（空闲 (6,8) → (5,10) 锁存）。
    $script:LastFireAt = -999.0
    $h = New-Detector
    $fires = 0
    # 空闲基线
    [void](Test-BluePress $h @{ fn = $false; row = 6; col = 8; timer = 42 } $now)
    # 第 1 次按下：坐标切到 (5,10)，timer 从 39 开始衰减
    [void](Test-BluePress $h @{ fn = $false; row = 5; col = 10; timer = 39 } ($now + 0.10))
    if (Test-BluePress $h @{ fn = $false; row = 5; col = 10; timer = 29 } ($now + 0.20)) { $fires++ }
    # 衰减到 1 并停住，期间不得重复触发
    $decay = @(18, 9, 2, 1, 1, 1, 1)
    for ($i = 0; $i -lt $decay.Count; $i++) {
        if (Test-BluePress $h @{ fn = $false; row = 5; col = 10; timer = $decay[$i] } ($now + 0.30 + 0.10 * $i)) { $fires++ }
    }
    # 第 2 次按下：timer 重装载到 50（坐标完全没变，这是唯一可用的按键信号）
    if (Test-BluePress $h @{ fn = $false; row = 5; col = 10; timer = 50 } ($now + 1.10)) { $fires++ }
    if (Test-BluePress $h @{ fn = $false; row = 5; col = 10; timer = 39 } ($now + 1.20)) { $fires++ }
    # 第 3 次按下：0.3 秒后重装载到 48（快速连按，必须允许）
    [void](Test-BluePress $h @{ fn = $false; row = 5; col = 10; timer = 35 } ($now + 1.30))
    if (Test-BluePress $h @{ fn = $false; row = 5; col = 10; timer = 48 } ($now + 1.52)) { $fires++ }
    if (Test-BluePress $h @{ fn = $false; row = 5; col = 10; timer = 39 } ($now + 1.62)) { $fires++ }
    if ($fires -ne 3) { throw ("蓝键状态机自检失败：坐标锁存下 3 次按下只触发 {0} 次" -f $fires) }
    Assert-File $MODULE_FILE $MODULE_SHA256 $MODULE_SIZE
    # 音频接口自检：枚举设备（只读，不改默认设备）
    $list = [BlueKeyAudioNative]::ListAudioOutputs()
    if ([string]::IsNullOrWhiteSpace($list)) { throw '音频设备枚举返回空' }
    Write-Host 'OK: 去抖状态机和模块文件自检通过（未接触硬件）'
    Write-Host '音频输出设备枚举：'
    Write-Host $list
}

function Invoke-SampleOnce {
    Initialize-Pawn
    $version = Get-PawnVersion
    if ($version -ne '2.0.0') { throw "需要 PawnIOLib 2.0.0，实际为 $version" }
    Open-Pawn
    try {
        Load-PawnModule
        if ($EC_SAMPLER -eq 'compare') {
            # 自检对照：6 次调用/字节（原始协议） vs 4 次调用/字节（快读）各读一遍
            [BlueKeyEc]::Attach($script:Handle)
            Write-Host ([BlueKeyEc]::SelfCheck(20))
            return
        }
        if ($EC_SAMPLER -ne 'ps') {
            # 对照用：同一套校验与采样，在 C# 里跑
            [BlueKeyEc]::Attach($script:Handle)
            $f = 0; $r = -1; $c = -1; $tm = 0
            $code = [BlueKeyEc]::Sample([ref]$f, [ref]$r, [ref]$c, [ref]$tm)
            if ($code -eq 0) {
                Write-Host ("EC 原始采样(C#): Fn={0} row={1} col={2} timer={3}" -f [bool]$f, $r, $c, $tm)
                Write-Host ("蓝键矩阵目标 (5,10): {0}" -f (($r -eq 5 -and $c -eq 10) -as [string]))
                Write-Host ("扩展键  上一页(6,11): {0}   下一页(7,11): {1}" -f `
                    (($r -eq 6 -and $c -eq 11) -as [string]), (($r -eq 7 -and $c -eq 11) -as [string]))
            } elseif ($code -eq 1) {
                Write-Host 'EC 采样不稳定(C#)（双读不一致），未取值'
            } else {
                Write-Host ("EC 采样失败(C#): code={0} {1}" -f $code, [BlueKeyEc]::LastError)
            }
            Write-Host ("单次事务耗时: {0:N0} us" -f [BlueKeyEc]::AverageMicros)
            return
        }
        $mutex = New-IsaMutex
        if (-not $mutex.Acquired) { throw 'ISA 总线被其他客户端占用，无法采样' }
        $guard = $null
        try {
            $guard = New-Guard ((Now) + $TRANSACTION_S)
            Start-Guard $guard
            $sample = Get-GuardSample $guard
            if ($null -eq $sample) { Write-Host 'EC 采样不稳定（双读不一致），未取值' }
            else {
                Write-Host ("EC 原始采样: Fn={0} row={1} col={2} timer={3}" -f $sample.fn, $sample.row, $sample.col, $sample.timer)
                Write-Host ("蓝键矩阵目标 (5,10): {0}" -f (($sample.row -eq 5 -and $sample.col -eq 10) -as [string]))
                Write-Host ("扩展键  上一页(6,11): {0}   下一页(7,11): {1}" -f `
                    (($sample.row -eq 6 -and $sample.col -eq 11) -as [string]), (($sample.row -eq 7 -and $sample.col -eq 11) -as [string]))
            }
        } finally {
            if ($null -ne $guard) {
                foreach ($msg in (Clear-Guard $guard)) { Write-Host "EC cleanup: $msg" }
            }
            Close-IsaMutex $mutex
        }
    } finally { Close-Pawn }
}

function Start-Monitor([bool]$watchOnly = $false, [int]$limitSeconds = 0) {
    Write-Log ("Start-Monitor 进入 watchOnly={0} admin={1} pollMs={2}" -f $watchOnly, (Test-Admin), [int]($POLL_SECONDS * 1000))
    if (-not (Test-Admin)) { Write-Log 'ERROR: 非管理员权限，无法读 EC'; throw '需要管理员权限' }

    # 单实例锁：注册表 Run 项和登录触发器可能同时启动，确保只跑一个监控进程。
    $mutex = New-Object System.Threading.Mutex($false, 'Global\BlueKeyAudio_Monitor')
    $owned = $false
    try { $owned = $mutex.WaitOne(0, $false) } catch { $owned = $false }
    if (-not $owned) {
        Write-Log '单实例锁未获取，已有实例在运行，本次退出。'
        Write-Host '已有蓝键监控实例在运行，本次退出。'
        $mutex.Dispose()
        return
    }
    Write-Log '单实例锁已获取。'

    try {
        Initialize-Pawn
        $pv = Get-PawnVersion
        Write-Log ("PawnIO 版本 = {0}" -f $pv)
        if ($pv -ne '2.0.0') { Write-Log ("ERROR: PawnIO 版本不符，期望 2.0.0，实际 {0}" -f $pv); throw "需要 PawnIOLib 2.0.0，实际 $pv" }
        Open-Pawn
        Write-Log 'Open-Pawn 成功。'
        Load-PawnModule
        Write-Log 'Load-PawnModule 成功。'
        try { Write-Log ([BlueKeyAudioNative]::ListAudioOutputs()) } catch { Write-Log ("WARN: 枚举音频设备失败 -> {0}" -f $_.Exception.Message) }
    } catch {
        Write-Log ("ERROR: 初始化失败 -> {0}" -f $_.Exception.Message)
        throw
    }
    $detector = New-Detector
    $extraCtx = New-ExtraCtx
    $next = Now
    $lastError = 0.0
    $started = Now
    if ($watchOnly) { Write-Host '蓝键监控已启动（仅监控，不切换音频）。按下 ThinkVantage 蓝键会在下方打印事件；按 Ctrl+C 停止。' }
    else { Write-Host 'ThinkVantage 蓝键 → 循环切换音频输出 已启动。按 Ctrl+C 停止。' }
    Write-Log '初始化完成，进入主监控循环。'
    # 预热 OSD：把 WinForms 与窗体类先加载好，第一次按键不留首帧延迟
    if ($OSD_ENABLED) { Start-OsdHost }
    # 显示器状态监听：熄屏期间暂停轮询，是从根上拉高 SW 驻留率的关键
    $dispWatch = $false
    if ($DISPLAY_PAUSE) {
        try {
            $dispWatch = [BlueKeyDisplayWatcher]::Start()
            if ($dispWatch) { Write-Log '显示器状态监听已启动（GUID_CONSOLE_DISPLAY_STATE，熄屏暂停轮询）' }
            else { Write-Log ('WARN: 显示器状态监听启动失败，仍按原节拍轮询 -> ' + [BlueKeyDisplayWatcher]::LastError) }
        } catch {
            Write-Log ('WARN: 显示器状态监听异常，仍按原节拍轮询 -> ' + $_.Exception.Message)
        }
    }
    $pausedForDisplay = $false
    # EC 采样器选择：C# 版把整条事务（约 220 次原生调用）一次跑完，不再经过 PowerShell 解释器
    $useEcFast = $false
    if ($EC_SAMPLER -ne 'ps') {
        try {
            [BlueKeyEc]::Attach($script:Handle)
            $useEcFast = [BlueKeyEc]::Attached
            if ($useEcFast) { Write-Log 'EC 采样器 = C#（PawnIO 句柄已绑定，零对象分配）' }
            else { Write-Log 'WARN: C# 采样器未绑定句柄，回落 PowerShell 版' }
        } catch {
            Write-Log ('WARN: C# 采样器初始化失败，回落 PowerShell 版 -> ' + $_.Exception.Message)
        }
    } else { Write-Log 'EC 采样器 = PowerShell（对照模式）' }

    # 绑核：把整个进程钉在指定逻辑 CPU 上，避免采样线程在 P/E 核之间来回迁移
    if ($CPU_AFFINITY.Count -gt 0) {
        try {
            $mask = [int64]0
            foreach ($cpu in $CPU_AFFINITY) { $mask = $mask -bor ([int64]1 -shl [int]$cpu) }
            [System.Diagnostics.Process]::GetCurrentProcess().ProcessorAffinity = [IntPtr]$mask
            $now = [System.Diagnostics.Process]::GetCurrentProcess().ProcessorAffinity
            Write-Log ("CPU 亲和性已绑定: 掩码=0x{0:X}（CPU {1}）" -f [int64]$now, ($CPU_AFFINITY -join ','))
        } catch {
            Write-Log ('WARN: 绑核失败（不影响功能）-> ' + $_.Exception.Message)
        }
    }
    $frame = 0
    $traceW = $null
    if ($TRACE_KEY) {
        try {
            $traceW = New-Object System.IO.StreamWriter($TRACE_FILE, $false, (New-Object System.Text.UTF8Encoding($true)))
            $traceW.AutoFlush = $true
            $traceW.WriteLine('# 逐帧轨迹：时间 fn row col timer hold(帧) 是否触发')
            Write-Log ("WARN: -TraceKey 已启用，逐帧写入 {0}" -f $TRACE_FILE)
        } catch { $traceW = $null }
    }
    try {
        while ($true) {
            if ($limitSeconds -gt 0 -and (Now - $started) -ge $limitSeconds) {
                Write-Host "监控时长 $limitSeconds 秒已到，退出。"
                break
            }
            # ---- 熄屏暂停：阻塞在事件上等"点亮"，期间不读 EC、不产生任何唤醒 ----
            if ($dispWatch -and [BlueKeyDisplayWatcher]::IsOff) {
                if (-not $pausedForDisplay) {
                    $pausedForDisplay = $true
                    Write-Log '显示器已熄灭（合盖/息屏/Modern Standby），暂停 EC 轮询。'
                    Reset-Detector $detector
                }
                # 10 秒只是个保险：真正的点亮由事件立即唤醒，不依赖这个超时。
                [void][BlueKeyDisplayWatcher]::WaitScreenOn(10000)
                continue
            }
            if ($pausedForDisplay) {
                $pausedForDisplay = $false
                # 熄屏期间 EC 状态可能过期（休眠中按键、寄存器残留），必须整表重置，
                # 否则点亮瞬间会被判成"按了很久"，直接误切换一次音频。
                Reset-Detector $detector
                $next = Now
                Write-Log '显示器已点亮，恢复 EC 轮询。'
            }
            $now = Now
            if ($now -lt $next) { Start-Sleep -Milliseconds ([math]::Min(($next - $now) * 1000, 50)); continue }
            $next = $now + $POLL_SECONDS
            $sample = $null; $guard = $null; $mutex = $null
            if ($useEcFast) {
                # ---- C# 采样路径：一次调用完成 进入/校验/双读/恢复 ----
                $frame++
                $fullVerify = (($frame % $EC_VERIFY_EVERY) -eq 0)
                $f = 0; $r = -1; $c = -1; $tm = 0
                $ecCode = [BlueKeyEc]::Sample([ref]$f, [ref]$r, [ref]$c, [ref]$tm, $fullVerify)
                if ($ecCode -eq 0) {
                    $sample = @{ fn = [bool]$f; row = $r; col = $c; timer = $tm }
                } elseif ($ecCode -ge 2 -and $ecCode -ne 4) {
                    # 拒绝/IO 失败：限频记录，避免刷爆日志
                    if ((Now) - $lastError -ge 5) {
                        Write-Log ('WARN: EC 采样器 -> {0}' -f [BlueKeyEc]::LastError)
                        $lastError = Now
                    }
                }
            } else {
            try {
                $mutex = New-IsaMutex
                if ($mutex.Acquired) {
                    $guard = New-Guard ((Now) + $TRANSACTION_S)
                    Start-Guard $guard
                    $sample = Get-GuardSample $guard
                }
            } catch {
                if ((Now) - $lastError -ge 2) {
                    $msg = $_.Exception.Message
                    if ($msg.Length -gt 110) { $msg = $msg.Substring(0, 110) }
                    Write-Host "EC 读取跳过: $msg"
                    Write-Log ("WARN: EC 读取跳过 -> {0}" -f $msg)
                    $lastError = Now
                }
            } finally {
                if ($null -ne $guard) {
                    try { foreach ($m in (Clear-Guard $guard)) { Write-Host "EC 清理: $m" } } catch {}
                }
                if ($null -ne $mutex) { try { Close-IsaMutex $mutex } catch {} }
            }
            }
            if ($null -eq $sample) {
                # 单帧采样失败只记为本帧无效，保留 FnDown/LastPress 等状态：
                # 否则一次物理按键遇到 EC 读取抖动就会被重置成"全新按下"，被判成多次。
                # 连续 5 帧（约 0.5 秒）都读不通时才整表重置。
                $detector.MissFrames = $detector.MissFrames + 1
                if ($detector.MissFrames -ge 5) { Reset-Detector $detector }
                continue
            }
            $detector.MissFrames = 0
            $hit = Test-BluePress $detector $sample $now
            $extra = Test-ExtraKey $extraCtx $sample $now
            if ($null -ne $traceW) {
                try {
                    # 注意：这里必须先拼好整行再 WriteLine。
                    # 直接写 WriteLine('...{6}' -f ` 换行 ...) 在 PS 5.1 下会把 -f 的参数数组切错，
                    # 报"索引必须小于参数列表大小"，然后被 catch 静默吞掉——第一次做轨迹就是这么丢的。
                    $targs = @(
                        (Get-Date -Format 'HH:mm:ss.fff'),
                        [int][bool]$sample.fn, $sample.row, $sample.col,
                        $sample.timer, $detector.HoldFrames,
                        $(if ($hit) { 'FIRE' } else { '.' })
                    )
                    $traceW.WriteLine(('{0} fn={1} row={2,3} col={3,3} timer={4,3} hold={5,3} {6}' -f $targs))
                } catch {}
            }
            if ($hit) {
                if ($watchOnly) {
                    Write-Host ("[{0}] 检测到 ThinkVantage 蓝键按下 (row={1} col={2} timer={3})" -f `
                        (Get-Date -Format 'HH:mm:ss'), $sample.row, $sample.col, $sample.timer)
                } else {
                    # 诊断用：hold 是「连续观测到该坐标的帧数」。
                    # 一次真实按键 hold 只会有 2~4；若同一次物理按下被判定成两次，
                    # 第二发的 hold 会很大（键还按着），日志里一眼能看出来。
                    Write-Log ("按键触发: timer={0} hold={1} 帧" -f $sample.timer, $detector.HoldFrames)
                    [void](Switch-AudioOutput)
                }
            }
            elseif ($null -ne $extra) {
                if ($watchOnly) {
                    Write-Host ("[{0}] 检测到扩展键 {1} 按下 (row={2} col={3})" -f `
                        (Get-Date -Format 'HH:mm:ss'), $extra, $sample.row, $sample.col)
                } else {
                    [void](Send-BrowserNav $extra)
                }
            }
        }
    } finally {
        if ($null -ne $traceW) { try { $traceW.Dispose() } catch {} }
        if ($useEcFast -and [BlueKeyEc]::TransactionCount -gt 0) {
            Write-Log ('EC 采样统计: 事务={0} 平均={1:N0}us 成功={2} 不稳定={3} 拒绝={4}' -f `
                [BlueKeyEc]::TransactionCount, [BlueKeyEc]::AverageMicros, `
                [BlueKeyEc]::OkCount, [BlueKeyEc]::UnstableCount, [BlueKeyEc]::RejectCount)
        }
        Stop-OsdHost
        Close-Pawn
        if ($owned -and $null -ne $mutex) { try { $mutex.ReleaseMutex() } catch {} }
        if ($null -ne $mutex) { try { $mutex.Dispose() } catch {} }
    }
}

# ---------- 入口 ----------
try {
    if ($UninstallAutostart) { if (-not (Test-Admin)) { Request-Elevation @args; return }; Uninstall-Autostart; return }
    if ($InstallAutostart) { if (-not (Test-Admin)) { Request-Elevation @args; return }; Install-Autostart; return }
    if ($InstallRunKey) { if (-not (Test-Admin)) { Request-Elevation @args; return }; Install-RunKey; return }
    if ($Selftest) { Invoke-Selftest; return }
    # 音频相关测试不需要管理员权限
    if ($ListAudio) { Write-Host ([BlueKeyAudioNative]::ListAudioOutputs()); return }
    if ($OsdTest) {
        # 连续三条快速切换，用来验证"同一个窗口换文字"没有残影
        $demos = @(
            @{ t = '扬声器 (2- Realtek(R) Audio)'; s = '音频输出 3 / 3' },
            @{ t = 'Realtek Digital Output';       s = '音频输出 1 / 3' },
            @{ t = '蓝牙音箱 (frost)';             s = '音频输出 2 / 3' }
        )
        foreach ($d in $demos) {
            Show-Osd $d.t $d.s
            Start-Sleep -Milliseconds 700
        }
        Start-Sleep -Milliseconds ([int]$OSD_MS + 900)
        Stop-OsdHost
        return
    }
    if ($CycleAudio) { if (Switch-AudioOutput) { Start-Sleep -Milliseconds 2600; Stop-OsdHost; exit 0 } else { exit 1 } }
    if (-not $Elevated -and -not (Test-Admin)) {
        Request-Elevation @args
        Write-Host '已发送管理员权限请求，本窗口可关闭。'
        return
    }
    if ($Check) { if (-not (Test-Environment)) { exit 2 }; return }
    if ($SampleOnce) { Invoke-SampleOnce; return }
    Start-Monitor -watchOnly:$Watch -limitSeconds:$Seconds
} catch {
    Write-Log ("ERROR(入口): {0}" -f $_.Exception.Message)
    [Console]::Error.WriteLine("Error: $($_.Exception.Message)")
    exit 1
}
