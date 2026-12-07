@echo off
setlocal
chcp 65001 >nul
set "TOOL_SELF=%~f0"
title MicPlayer
powershell -NoProfile -ExecutionPolicy Bypass -Command "$s=[IO.File]::ReadAllText($env:TOOL_SELF,[Text.Encoding]::UTF8);$m=[char]35+'PS_BODY'+[char]35;$k=$s.IndexOf($m);if($k -lt 0){Write-Host 'BOOT_ERR: marker missing';exit 1};Invoke-Expression $s.Substring($k+$m.Length)"
if errorlevel 1 (
  echo.
  echo [ERROR] startup failed. Screenshot this window and send it to the assistant.
  pause
)
exit /b

#PS_BODY#
# =============== 麦克风放音工具（免驱动 · 立体声混音版） v1.0 ===============
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

$script:Items  = New-Object Collections.ArrayList
$script:Dev    = @{ mic=@(); sm=@(); defMic=''; defMicName=''; goodMic=''; goodMicName='';
                    defSm=''; defSmName=''; defRender=''; defRenderName='' }
$script:Mode   = 'idle'
$script:CurIdx = -1
$script:Alias  = 'micplay'
$script:LogBuf = New-Object Text.StringBuilder
$script:Playing = $false

# ---------- 1) 原生接口 ----------
$codeInterop = @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class Native {

    [DllImport("winmm.dll", CharSet = CharSet.Unicode)]
    public static extern int mciSendStringW(string cmd, StringBuilder ret, int retLen, IntPtr hwnd);
    [DllImport("winmm.dll", CharSet = CharSet.Unicode)]
    public static extern bool mciGetErrorStringW(int err, StringBuilder buf, uint len);

    [DllImport("user32.dll")]
    public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint mods, uint vk);
    [DllImport("user32.dll")]
    public static extern bool UnregisterHotKey(IntPtr hWnd, int id);
    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetConsoleWindow();

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    private class MMDeviceEnumeratorCom { }

    [StructLayout(LayoutKind.Sequential)]
    public struct PropertyKey { public Guid fmtid; public int id; }

    [ComImport, Guid("886D8EEA-8CF2-4446-8D02-CDBA1DBDC5F9"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IPropertyStore {
        [PreserveSig] int GetCount(out int count);
        [PreserveSig] int GetAt(int index, out PropertyKey key);
        [PreserveSig] int GetValue(ref PropertyKey key, IntPtr propVar);
        [PreserveSig] int SetValue(ref PropertyKey key, ref IntPtr propVar);
        [PreserveSig] int Commit();
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMMDevice {
        [PreserveSig] int Activate(ref Guid iid, int ctx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object iface);
        [PreserveSig] int OpenPropertyStore(int access, out IPropertyStore store);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        [PreserveSig] int GetState(out int state);
    }

    [ComImport, Guid("496D34A0-7201-4249-8718-8CAE2D605661"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMMDeviceCollection {
        [PreserveSig] int GetCount(out int count);
        [PreserveSig] int Item(int index, out IMMDevice device);
    }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMMDeviceEnumerator {
        [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IMMDeviceCollection collection);
        [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
    }

    public const int FLOW_RENDER = 0;    // 播放设备
    public const int FLOW_CAPTURE = 1;   // 录音设备（eCapture 是 1，不是 2）
    public const int ROLE_CONSOLE = 0, ROLE_MULTIMEDIA = 1, ROLE_COMM = 2;

    // 未公开的 IPolicyConfig：vtable 顺序必须一个都不能错，SetDefaultEndpoint 在第 11 个槽位
    [ComImport, Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")]
    private class PolicyConfigClientCom { }

    [ComImport, Guid("F8679F50-850A-41CF-9C72-430F290290C8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPolicyConfig {
        [PreserveSig] int GetMixFormat();
        [PreserveSig] int GetDeviceFormat();
        [PreserveSig] int ResetDeviceFormat();
        [PreserveSig] int SetDeviceFormat();
        [PreserveSig] int GetProcessingPeriod();
        [PreserveSig] int SetProcessingPeriod();
        [PreserveSig] int GetShareMode();
        [PreserveSig] int SetShareMode();
        [PreserveSig] int GetPropertyValue();
        [PreserveSig] int SetPropertyValue();
        [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string deviceId,
                                            [MarshalAs(UnmanagedType.U4)] int role);
        [PreserveSig] int SetEndpointVisibility();
    }

    // 返回 "id \x01 名称 \x01 状态码" 的数组；异常时返回空表
    public static string[] ListEndpoints(int flow) {
        List<string> res = new List<string>();
        try {
            object e = Activator.CreateInstance(typeof(MMDeviceEnumeratorCom));
            IMMDeviceEnumerator eum = (IMMDeviceEnumerator)e;
            IMMDeviceCollection col;
            if (eum.EnumAudioEndpoints(flow, 0x0F, out col) != 0) return res.ToArray();
            int n = 0; col.GetCount(out n);
            for (int i = 0; i < n; i++) {
                IMMDevice d;
                if (col.Item(i, out d) != 0) continue;
                string id = ""; d.GetId(out id);
                int st = 0; d.GetState(out st);
                res.Add(id + "\u0001" + DeviceName(d) + "\u0001" + st);
            }
            Marshal.ReleaseComObject(eum);
        } catch { }
        return res.ToArray();
    }

    public static string DefaultEndpoint(int flow, int role) {
        try {
            object e = Activator.CreateInstance(typeof(MMDeviceEnumeratorCom));
            IMMDeviceEnumerator eum = (IMMDeviceEnumerator)e;
            IMMDevice d;
            if (eum.GetDefaultAudioEndpoint(flow, role, out d) != 0) return "";
            string id = ""; d.GetId(out id);
            string nm = DeviceName(d);
            Marshal.ReleaseComObject(eum);
            return id + "\u0001" + nm;
        } catch { return ""; }
    }

    public static string DeviceName(IMMDevice dev) {
        string s = PropName(dev, 14);
        if (string.IsNullOrEmpty(s)) s = PropName(dev, 2);
        return s == null ? "" : s;
    }

    public static string PropName(IMMDevice dev, int pid) {
        try {
            IPropertyStore ps;
            if (dev.OpenPropertyStore(0, out ps) != 0) return "";
            PropertyKey k = new PropertyKey();
            k.fmtid = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0");
            k.id = pid;                                // 14 = 终结点友好名称，2 = 接口友好名称
            IntPtr pv = Marshal.AllocHGlobal(24);
            try {
                if (ps.GetValue(ref k, pv) != 0) return "";
                ushort vt = (ushort)Marshal.ReadInt16(pv, 0);
                if (vt != 31) return "";               // 只认 VT_LPWSTR
                IntPtr p = Marshal.ReadIntPtr(pv, 8);
                if (p == IntPtr.Zero) return "";
                return Marshal.PtrToStringUni(p);
            } finally { Marshal.FreeHGlobal(pv); }
        } catch { return ""; }
    }

    // 0 = 成功；-1 参数空；-2 接口拿不到；正数 = 某个角色设置失败（role*100 + HRESULT 低4位）
    public static int SetDefaultCapture(string deviceId) {
        if (string.IsNullOrEmpty(deviceId)) return -1;
        try {
            object o = Activator.CreateInstance(typeof(PolicyConfigClientCom));
            IPolicyConfig pol = o as IPolicyConfig;
            if (pol == null) return -2;
            int bad = 0;
            int[] roles = new int[] { ROLE_CONSOLE, ROLE_MULTIMEDIA, ROLE_COMM };
            for (int i = 0; i < roles.Length; i++) {
                int rc = pol.SetDefaultEndpoint(deviceId, roles[i]);
                if (rc != 0) bad = bad + roles[i] * 100 + (rc & 0x0F);
            }
            Marshal.ReleaseComObject(pol);
            return bad;
        } catch { return -2; }
    }

    public static string ErrText(int err) {
        try {
            StringBuilder sb = new StringBuilder(512);
            mciGetErrorStringW(err, sb, 512);
            return sb.ToString();
        } catch { return ""; }
    }

    public static void MinimizeConsole() {
        try { IntPtr h = GetConsoleWindow(); if (h != IntPtr.Zero) ShowWindow(h, 6); } catch { }
    }
    public static void RestoreConsole() {
        try { IntPtr h = GetConsoleWindow(); if (h != IntPtr.Zero) ShowWindow(h, 9); } catch { }
    }
}

// 全局热键状态（热键消息 → 隐藏窗口 → 界面定时器读取，避免跨线程碰控件）
public static class HotkeyState {
    public static volatile int Pending = 0;   // 0 无 / 1 播放停止 / 2 切回真麦克风
}

public class MicSink : System.Windows.Forms.NativeWindow {
    protected override void WndProc(ref System.Windows.Forms.Message m) {
        if (m.Msg == 0x0312) { HotkeyState.Pending = m.WParam.ToInt32(); }
        else { base.WndProc(ref m); }
    }
}
'@

try {
    Add-Type -TypeDefinition $codeInterop -ReferencedAssemblies 'System.Windows.Forms','System.Drawing'
} catch {
    Write-Host "[致命] 组件加载失败：$($_.Exception.Message)"
    exit 1
}
[Native]::MinimizeConsole()

# ---------- 2) 日志 ----------
function Log([string]$m) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m
    [void]$script:LogBuf.AppendLine($line)
    if ($script:LogBuf.Length -gt 20000) {
        $t = $script:LogBuf.ToString()
        $script:LogBuf.Clear(); [void]$script:LogBuf.Append($t.Substring($t.Length - 12000))
    }
    foreach ($tb in @($script:txtLog, $script:txtLogO)) {
        if ($tb -ne $null -and -not $tb.IsDisposed) {
            $tb.Text = $script:LogBuf.ToString()
            $tb.SelectionStart = $tb.TextLength
            $tb.ScrollToCaret()
        }
    }
    Write-Host $line
}
function Row-Split([string]$r) { return @($r -split ([string][char]1)) }
function Fmt-Time($ms) {
    $n = 0
    if (-not [int]::TryParse([string]$ms, [ref]$n)) { return '--:--' }
    $t = [math]::Max(0, [int]($n / 1000))
    return '{0:00}:{1:00}' -f [math]::Floor($t / 60), ($t % 60)
}

# ---------- 2.5) 配置读写：只用一个注册表键，不生成任何文件 ----------
$script:RegKey = 'HKCU:\Software\B站MC小游戏\MicPlayer'

function Get-Cfg([string]$name, $def) {
    try { return (Get-ItemProperty -Path $script:RegKey -Name $name -ErrorAction Stop).$name }
    catch { return $def }
}

function Set-Cfg([string]$name, $val) {
    try {
        if (-not (Test-Path -LiteralPath $script:RegKey)) { [void](New-Item -Path $script:RegKey -Force) }
        New-ItemProperty -Path $script:RegKey -Name $name -Value ([int]$val) -PropertyType DWord -Force | Out-Null
    } catch { }
}

function Save-Cfg {
    if (-not $script:Remember) { return }
    Set-Cfg 'Vol'  $script:Vol
    Set-Cfg 'Loop' ([int]$script:Loop)
    Set-Cfg 'Auto' ([int]$script:Auto)
    Set-Cfg 'Seq'  ([int]$script:Seq)
}

# ---------- 3) 设备检测 ----------
function Refresh-Devices {
    $script:Dev.mic = @(); $script:Dev.sm = @()
    $rows = @()
    try { $rows = [Native]::ListEndpoints([Native]::FLOW_CAPTURE) } catch { Log "枚举录音设备异常：$($_.Exception.Message)"; return }
    if (-not $rows -or $rows.Count -eq 0) { Log '没有找到任何录音设备，检查声卡驱动是否正常。'; return }

    $mixPat  = '(?i)stereo ?mix|立体声混音|what u hear|wave ?out ?mix|混音'
    $micPat  = '(?i)microphone|麦克风|headset|耳麦|handset|array'
    foreach ($r in $rows) {
        $p = Row-Split $r
        if ($p.Count -lt 3) { continue }
        $o = [pscustomobject]@{ Id = $p[0]; Name = $p[1]; State = [int]$p[2] }
        if ($o.Name -match $mixPat) { $script:Dev.sm += $o }
        else { $script:Dev.mic += $o }
    }

    try {
        $d = Row-Split ([Native]::DefaultEndpoint([Native]::FLOW_CAPTURE, 0))
        if ($d.Count -ge 2) { $script:Dev.defMic = $d[0]; $script:Dev.defMicName = $d[1] }
        $dr = Row-Split ([Native]::DefaultEndpoint([Native]::FLOW_RENDER, 0))
        if ($dr.Count -ge 2) { $script:Dev.defRender = $dr[0]; $script:Dev.defRenderName = $dr[1] }
    } catch { Log "读取默认设备异常：$($_.Exception.Message)" }

    if ($script:Dev.defMic -and $script:Dev.defMicName -notmatch $mixPat) {
        $script:Dev.goodMic = $script:Dev.defMic; $script:Dev.goodMicName = $script:Dev.defMicName
    }
    if (-not $script:Dev.goodMic) {
        $real = @($script:Dev.mic | Where-Object { $_.State -eq 1 -and $_.Name -match $micPat })
        if ($real.Count -eq 0) { $real = @($script:Dev.mic | Where-Object { $_.State -eq 1 }) }
        if ($real.Count -gt 0) { $script:Dev.goodMic = $real[0].Id; $script:Dev.goodMicName = $real[0].Name }
    }

    $smAct = @($script:Dev.sm | Where-Object { $_.State -eq 1 })
    if ($smAct.Count -gt 0) { $script:Dev.defSm = $smAct[0].Id; $script:Dev.defSmName = $smAct[0].Name }
    else { $script:Dev.defSm = ''; $script:Dev.defSmName = '' }

    Log ("检测到录音设备 {0} 个：普通 {1} 个，混音类 {2} 个。" -f $rows.Count, $script:Dev.mic.Count, $script:Dev.sm.Count)
    foreach ($s in $script:Dev.sm) {
        $st = switch ($s.State) { 1 { '可用' } 2 { '未插入' } 4 { '已被禁用' } 8 { '驱动未加载' } default { "状态码 $($_)" } }
        Log ("    混音设备：{0} —— {1}" -f $s.Name, $st)
    }
    foreach ($m in $script:Dev.mic) {
        if ($m.State -eq 1) { Log ("    录音设备：{0}" -f $m.Name) }
    }
    Log ("真麦克风（切回目标）：{0}" -f $(if ($script:Dev.goodMicName) { $script:Dev.goodMicName } else { '未识别到，切换可能失败，请留意日志' }))
    Update-Status
}

function Update-Status {
    $onSm = ($script:Dev.defSm -and $script:Dev.defMic -eq $script:Dev.defSm)
    if ($script:Mode -eq 'play') {
        UI-Text 'def' '对方现在听到的是【录音】 —— 你自己说话无效，按 Ctrl+Alt+2 切回' ([Drawing.Color]::DarkOrange)
    } elseif ($onSm) {
        UI-Text 'def' ('默认录音设备 = {0}（仍占着混音，自己说话对方听不见）' -f $script:Dev.defSmName) ([Drawing.Color]::DarkOrange)
    } else {
        UI-Text 'def' ('默认录音设备 = {0}（正常说话状态）' -f $(if ($script:Dev.defMicName) { $script:Dev.defMicName } else { '未知' })) ([Drawing.Color]::FromArgb(0, 110, 200))
    }

    if ($script:Dev.defSm) {
        UI-Text 'sm' ('已就绪：{0}　|　播放设备：{1}' -f $script:Dev.defSmName, $(if ($script:Dev.defRenderName) { $script:Dev.defRenderName } else { '默认' })) ([Drawing.Color]::ForestGreen)
    } elseif ($script:Dev.sm.Count -gt 0) {
        UI-Text 'sm' '混音存在但不可用：点「打开录制设置」→ 空白处右键勾"显示禁用的设备"→ 右键启用立体声混音。' ([Drawing.Color]::DarkOrange)
    } else {
        UI-Text 'sm' '未发现立体声混音：本机声卡驱动没提供此功能，不装虚拟声卡无法把声音送进麦克风（见「使用说明」）。' ([Drawing.Color]::Firebrick)
    }

    UI-Text 'mic' ('真麦克风（切回目标）：{0}' -f $(if ($script:Dev.goodMicName) { $script:Dev.goodMicName } else { '未识别到，切换可能失败' })) ([Drawing.Color]::DimGray)
    if ($script:Mode -eq 'play') {
        UI-Text 'mode' '当前状态：放音中（麦克风=立体声混音）' ([Drawing.Color]::DarkOrange)
    } else {
        UI-Text 'mode' '当前状态：空闲（麦克风=真实设备）' ([Drawing.Color]::ForestGreen)
    }
}

# ---------- 4) MCI 播放 ----------
function Invoke-Mci([string]$cmd) {
    $sb = New-Object Text.StringBuilder 512
    $rc = 0
    try { $rc = [Native]::mciSendStringW($cmd, $sb, $sb.Capacity, [IntPtr]::Zero) } catch { $rc = -99 }
    return @{ rc = $rc; out = $sb.ToString() }
}
function Get-MciMode { return (Invoke-Mci ('status {0} mode' -f $script:Alias)).out }
function Close-Mci {
    [void](Invoke-Mci ('stop {0}' -f $script:Alias))
    [void](Invoke-Mci ('close {0}' -f $script:Alias))
}
function Open-Mci([string]$path, [string]$alias) {
    $ext = [IO.Path]::GetExtension($path).ToLower()
    $first = if ($ext -eq '.wav' -or $ext -eq '.aiff' -or $ext -eq '.aif') { 'waveaudio' } else { 'mpegvideo' }
    $second = if ($first -eq 'waveaudio') { 'mpegvideo' } else { 'waveaudio' }
    $r = Invoke-Mci ('open "{0}" type {1} alias {2}' -f $path, $first, $alias)
    if ($r.rc -ne 0) { $r = Invoke-Mci ('open "{0}" type {1} alias {2}' -f $path, $second, $alias) }
    if ($r.rc -ne 0) { $r = Invoke-Mci ('open "{0}" alias {1}' -f $path, $alias) }
    return $r
}

function Play-File([int]$idx, [bool]$takeMic) {
    if ($idx -lt 0 -or $idx -ge $script:Items.Count) { Log '先选中一条音频。'; return }
    $f = $script:Items[$idx]

    if ($takeMic) {
        if (-not $script:Dev.defSm) {
            Log '没有可用的立体声混音，无法送进麦克风。请看「使用说明」，或先用「只在自己音箱试听」确认文件没问题。'
            return
        }
        $rc = [Native]::SetDefaultCapture($script:Dev.defSm)
        if ($rc -eq -2) { Log '本系统不支持程序切换默认录音设备（代码 -2）。请在语音软件里手动把麦克风选成 ' + $script:Dev.defSmName + '。' }
        elseif ($rc -ne 0) { Log ('切换默认录音设备部分失败（代码 {0}），仍尝试播放。' -f $rc) }
        else { Log ('默认录音设备已切到：{0}' -f $script:Dev.defSmName) }
        $script:Mode = 'play'; Update-Status
    }

    Close-Mci
    $script:CurIdx = $idx
    $r = Open-Mci $f.Path $script:Alias
    if ($r.rc -ne 0) {
        Log ('打开失败：{0} —— MCI 错误 {1}（{2}）' -f $f.Name, $r.rc, [Native]::ErrText($r.rc))
        Log '若这是 m4a / flac / ogg，系统不一定能解码，建议转成 mp3 或 wav。'
        if ($takeMic) { Back-To-Mic $false }
        return
    }
    $vol = [int]($script:Vol * 10)
    $rv = Invoke-Mci ('setaudio {0} volume to {1}' -f $script:Alias, $vol)
    if ($rv.rc -ne 0) { [void](Invoke-Mci ('setaudio {0} volume {1}' -f $script:Alias, $vol)) }

    $rp = Invoke-Mci ('play {0}' -f $script:Alias)
    if ($rp.rc -ne 0) {
        Log ('播放失败：{0} —— MCI 错误 {1}（{2}）' -f $f.Name, $rp.rc, [Native]::ErrText($rp.rc))
        Close-Mci
        if ($takeMic) { Back-To-Mic $false }
        return
    }
    $script:Playing = $true
    $script:Paused  = $false
    $script:StartTick = [Environment]::TickCount
    $script:Marked  = -1
    $script:LenMs   = 0
    $rawLen = (Invoke-Mci ('status {0} length' -f $script:Alias)).out
    $n = 0
    if ([int]::TryParse([string]$rawLen, [ref]$n)) { $script:LenMs = $n }
    UI-Text 'cur' ('正在放：' + $f.Name) $null
    UI-Text 'total' ('总长 ' + (Fmt-Time $script:LenMs)) $null
    $script:LastSec = -1
    Log ('开始{0}：{1}' -f $(if ($takeMic) { ' 放音（对方听）' } else { ' 本地试听' }), $f.Name)
}

function Stop-Playback {
    $was = $script:Playing
    $script:Playing = $false
    Close-Mci
    UI-Text 'cur' '已停止' $null
    UI-Text 'now' '已放 00:00' $null
    $script:Paused = $false
    $script:LastSec = -1
    $script:Marked = -1
    try { $script:Syncing = $true; $script:trkSeek.Value = 0 } catch { } finally { $script:Syncing = $false }
    for ($k = 0; $k -lt $script:Items.Count; $k++) { Set-RowState $k '待播放' }
    if ($script:Mode -eq 'play') {
        if ($script:Auto) { Back-To-Mic $true }
        else { Log '已停止播放，但仍停在混音状态（自动切回没勾选）。说完话记得点「切回真麦克风」。'; Update-Status }
    } elseif ($was) { Update-Status }
}

function Back-To-Mic([bool]$sayLog) {
    if (-not $script:Dev.goodMic) { Log '没识别到真麦克风设备，无法自动切回；请在语音软件里手动选麦克风。'; return }
    $rc = [Native]::SetDefaultCapture($script:Dev.goodMic)
    if ($rc -eq -2) { Log '程序无法切换默认录音设备（代码 -2），请手动切回麦克风。' }
    elseif ($rc -ne 0) { Log ('切回麦克风部分失败（代码 {0}），请手动确认。' -f $rc) }
    elseif ($sayLog) { Log ('已切回真麦克风：{0}' -f $script:Dev.goodMicName) }
    $script:Mode = 'idle'
    Update-Status
}

# ---------- 5) 系统设置入口 / 说明 ----------
function Open-SysRecPanel {
    try {
        Start-Process rundll32 -ArgumentList 'shell32.dll,Control_RunDLL', 'mmsys.cpl,,1' | Out-Null
        Log '已打开 Windows 的「录制」设备列表：空白处右键可显示被禁用的设备。'
    } catch { Log "打不开声音面板：$($_.Exception.Message)" }
}
function Open-VolumeMixer {
    try { Start-Process SndVol.exe | Out-Null; Log '已打开系统音量：放音的实际响度就取决于这个播放音量。' }
    catch { Log "打不开音量混合器：$($_.Exception.Message)" }
}
# ---- 子窗口通用样式 ----
function Apply-WinTheme($win, $btns, $labels, $lvs, $txts, $radios) {
    $F = Get-ThemeFonts $script:Layout
    $win.Font = $F.base
    if ($script:Layout -eq 'new') {
        $cd = [Drawing.Color]::FromArgb(245, 245, 247)
        $card = [Drawing.Color]::White
        $line = [Drawing.Color]::FromArgb(227, 227, 230)
        $ink = [Drawing.Color]::FromArgb(28, 28, 30)
        $win.BackColor = $cd
        foreach ($b in $btns) {
            $b.FlatStyle = 'Flat'; $b.UseVisualStyleBackColor = $false
            $b.BackColor = $card; $b.ForeColor = $ink
            $b.FlatAppearance.BorderSize = 1; $b.FlatAppearance.BorderColor = $line
            $b.Font = $F.base
        }
        foreach ($l in $labels) { $l.Font = $F.base; $l.ForeColor = [Drawing.Color]::FromArgb(134, 134, 139) }
        foreach ($r in $radios) {
            $r.FlatStyle = 'Flat'; $r.BackColor = $card
            $r.ForeColor = $ink; $r.Font = $F.base
        }
        foreach ($lv in $lvs) {
            $lv.BorderStyle = 'FixedSingle'; $lv.BackColor = $card
            $lv.ForeColor = $ink; $lv.Font = $F.base
        }
        foreach ($t in $txts) {
            $t.BorderStyle = 'FixedSingle'; $t.BackColor = $card; $t.ForeColor = $ink
        }
    } else {
        $win.BackColor = [Drawing.Color]::FromArgb(240, 240, 240)
        foreach ($b in $btns) {
            $b.FlatStyle = 'System'; $b.UseVisualStyleBackColor = $true
            $b.ForeColor = [Drawing.Color]::Black; $b.Font = $F.base
        }
        foreach ($l in $labels) { $l.Font = $F.base; $l.ForeColor = [Drawing.Color]::Black }
        foreach ($r in $radios) {
            $r.FlatStyle = 'System'; $r.UseVisualStyleBackColor = $true
            $r.ForeColor = [Drawing.Color]::Black; $r.Font = $F.base
        }
        foreach ($lv in $lvs) {
            $lv.BorderStyle = 'Fixed3D'; $lv.BackColor = [Drawing.Color]::White
            $lv.ForeColor = [Drawing.Color]::Black; $lv.Font = $F.base
        }
        foreach ($t in $txts) {
            $t.BorderStyle = 'Fixed3D'; $t.BackColor = [Drawing.Color]::White; $t.ForeColor = [Drawing.Color]::Black
        }
    }
}

function Get-HelpText {
    return @"
【原理】
本工具把录好的音频通过系统自带的「立体声混音 Stereo Mix」冒充成麦克风，所以语音软件
（QQ语音 / 微信 / Discord / 腾讯会议 / 游戏语音）会把这段录音当成你在说话。全程不装驱动。

【第一次用，必须先看主窗口顶部状态条】
1. 绿色「已就绪」= 可以用。
2. 橙色「混音存在但不可用」= 点「打开录制设置」→ 在设置窗口里点「打开 Windows 录音面板」
   → 列表空白处右键 → 勾选"显示禁用的设备" → 右键"立体声混音" → 启用。再回本工具点「重新检测」。
3. 红色「未发现立体声混音」= 这台电脑的声卡驱动不提供混音。这是 Windows 的硬限制：
   不装任何驱动/虚拟声卡，就没有任何程序能把声音灌进麦克风，不是本工具的 bug。

【日常用法】
· 添加音频 → 单击选中 → 点「放给对方听」：自动切到混音并播放；放完自动切回真麦克风。
· 中途要自己说话：点「切回真麦克风」，或按 Ctrl+Alt+2（后台也生效）。
· 「只在自己音箱试听」= 不占麦克风，只自己听，用来检查文件内容。
· 语音软件（Discord/腾讯会议等）里请把"输入设备"设为"默认设备"，否则切了没效果。

【格式转换 / 另存为 / 播放】
· 「格式转换…」= 把任意格式的音频转成 MP3，存到你要的文件夹，不会加进播放列表。
· 在列表上点右键 →「另存为 MP3」= 转成 MP3 并自动加入列表；
  右键 →「另存为原文件」= 原样复制一份到别处，不进列表。
· 左边工具栏的「顺序播放」：勾上 = 一条放完自动接列表里的下一条（到末尾停）；
  不勾 = 只放当前这一条，播完就停。
  勾了「放完后循环播放」时，永远只循环当前这一条，与顺序播放无关。
· 音频栏底部有进度条，可以拖着跳；两边是 -5s / +5s 快退快进。
· 空格 = 暂停/继续，←/→ = 快退快进 5 秒，Ctrl+Alt+1 = 播/停，Ctrl+Alt+2 = 切回麦克风。

【日志上方的两个勾选框】
· 「记住上次设置」勾上：下次启动沿用这次的音量、循环播放、放完自动切回真麦克风、顺序播放这几项。
  不勾：每次启动都是出厂默认值。音频文件本来就不会被保存，这条跟列表无关。
· 「启动用旧版界面」勾上：每次启动固定是旧版（Windows 原生样式）；不勾：每次启动都是新版。
  这一项和上面那个开关互不影响，单独生效。
· 这两项存在注册表 HKCU\Software\B站MC小游戏\MicPlayer，不生成任何配置文件。

【两个独立窗口】
· 「打开录制设置」= 打开本工具的录音设置窗口：列出本机所有录音设备、状态、当前默认，
  可以重新检测、手动把某个设备设为默认录音设备，或跳去 Windows 自己的录音面板。
· 「使用说明」= 就是这个窗口。右上角关闭即可，不影响正在播放的音频。

【签名】
制作：B站MC小游戏
公司：CCB
本软件由 B站MC小游戏 制作，请不要私自转发。版权归 B站MC小游戏（CCB）所有，对盗用者保留追究法律责任的权利。
单文件 BAT，双击即用，不装任何东西。

【两个已知限制，先说清楚】
· 对方的声音也是从你音箱出来的，混音会把他说的话一起带回去，对方可能听到轻微回声。
  放录音时让他闭麦，或把播放音量调小即可。
· 处于放音状态时，你本人说话是无效的（麦克风已被混音顶替）。
· 若对方"听不清 / 断断续续"，多半是语音软件的噪音抑制把录音当成噪声处理了，
  去把 Discord/腾讯会议 里的「噪音抑制」「自动增益」「降噪」关掉即可。
"@
}

# ---- 旧版说明：写成 txt，交给系统默认文本编辑器 ----
function Open-HelpText {
    try {
        $p = Join-Path $env:TEMP 'MicPlayer_使用说明.txt'
        $bar = '================================================'
        $t = "麦克风放音工具 · 使用说明　（B站MC小游戏 / CCB）" + "`r`n" + $bar + "`r`n" + "（旧版界面：用系统自带记事本打开；关掉记事本即可，不影响播放）`r`n`r`n" + (Get-HelpText)
        [IO.File]::WriteAllText($p, $t, [Text.Encoding]::UTF8)
        Start-Process -FilePath $p
        Log ('已用系统默认文本编辑器打开说明：' + $p)
    } catch {
        Log ('打开说明失败：' + $_.Exception.Message)
    }
}

# ---- 启动提示（每次启动显示） ----
function Show-Notice {
    $w = New-Object Windows.Forms.Form
    $w.Text = '启动提示 · B站MC小游戏'
    $w.ClientSize = New-Object Drawing.Size -ArgumentList 560, 256
    $w.FormBorderStyle = 'FixedDialog'
    $w.MaximizeBox = $false
    $w.MinimizeBox = $false
    $w.StartPosition = 'CenterScreen'
    $w.ShowIcon = $false
    $w.TopMost = $true

    $t1 = New-Object Windows.Forms.Label
    $t1.SetBounds(24, 22, 512, 24)
    $t1.Text = '本软件由 B站MC小游戏 制作'
    $w.Controls.Add($t1)

    $t2 = New-Object Windows.Forms.Label
    $t2.SetBounds(24, 54, 512, 120)
    $t2.Text = ('请不要私自转发。' + [Environment]::NewLine + [Environment]::NewLine +
                '本软件版权归 B站MC小游戏（CCB）所有，' + [Environment]::NewLine +
                '对盗用者保留追究法律责任的权利。')
    $w.Controls.Add($t2)

    $t3 = New-Object Windows.Forms.Label
    $t3.SetBounds(24, 180, 512, 20)
    $t3.Text = '点击「我知道了」开始使用。'
    $w.Controls.Add($t3)

    $bOk = New-Object Windows.Forms.Button
    $bOk.SetBounds(406, 206, 130, 34)
    $bOk.Text = '我知道了'
    $w.Controls.Add($bOk)

    Apply-WinTheme $w @($bOk) @($t1, $t2, $t3) @() @() @()
    if ($script:Layout -eq 'new') {
        $t1.Font = (New-Font 'Microsoft YaHei UI' 12 $true)
        $t1.ForeColor = [Drawing.Color]::FromArgb(28, 28, 30)
        $t2.ForeColor = [Drawing.Color]::FromArgb(28, 28, 30)
        $t2.Font = (New-Font 'Microsoft YaHei UI' 10 $false)
        $t3.ForeColor = [Drawing.Color]::FromArgb(134, 134, 139)
        $bOk.BackColor = [Drawing.Color]::FromArgb(11, 99, 246)
        $bOk.ForeColor = [Drawing.Color]::White
        $bOk.FlatAppearance.BorderSize = 0
    } else {
        $t1.Font = (New-Font 'SimSun' 11 $true)
        $t1.ForeColor = [Drawing.Color]::Black
    }

    $bOk.Add_Click({ $w.Close() })
    $w.AcceptButton = $bOk
    [void]$w.ShowDialog()
}

# ---- 窗口一：使用说明（新版独立窗口；旧版走记事本） ----
$script:HelpWin = $null
function Show-Help {
    if ($script:Layout -eq 'old') { Open-HelpText; return }
    if ($script:HelpWin -ne $null -and -not $script:HelpWin.IsDisposed) {
        $script:HelpWin.Activate(); return
    }
    $F = Get-ThemeFonts $script:Layout
    $w = New-Object Windows.Forms.Form
    $w.Text = '使用说明 · B站MC小游戏'
    $w.ClientSize = New-Object Drawing.Size -ArgumentList 800, 640
    $w.MinimumSize = New-Object Drawing.Size -ArgumentList 560, 420
    $w.StartPosition = 'CenterScreen'
    $w.ShowIcon = $false
    $w.MinimizeBox = $false

    $tb = New-Object Windows.Forms.TextBox
    $tb.SetBounds(14, 14, 772, 566)
    $tb.Multiline = $true; $tb.ReadOnly = $true; $tb.WordWrap = $true
    $tb.ScrollBars = 'Vertical'
    $tb.Anchor = 'Top,Left,Right,Bottom'
    if ($script:Layout -eq 'old') { $tb.Font = $F.base } else { $tb.Font = (New-Font 'Microsoft YaHei UI' 10 $false) }
    $tb.Text = (Get-HelpText)
    $w.Controls.Add($tb)

    $bRec = New-Object Windows.Forms.Button; $bRec.SetBounds(14, 590, 132, 32); $bRec.Text = '打开录制设置'
    $bRec.Anchor = 'Bottom,Left'
    $bLog = New-Object Windows.Forms.Button; $bLog.SetBounds(156, 590, 108, 32); $bLog.Text = '保存日志'
    $bLog.Anchor = 'Bottom,Left'
    $bCls = New-Object Windows.Forms.Button; $bCls.SetBounds(660, 590, 126, 32); $bCls.Text = '关闭'
    $bCls.Anchor = 'Bottom,Right'
    foreach ($b in @($bRec, $bLog, $bCls)) { $w.Controls.Add($b) }

    Apply-WinTheme $w @($bRec, $bLog, $bCls) @() @() @($tb)

    $bRec.Add_Click({ Show-RecPanel })
    $bLog.Add_Click({ Do-SaveLog })
    $bCls.Add_Click({ $w.Close() })
    $w.Add_FormClosed({ $script:HelpWin = $null })
    $script:HelpWin = $w
    $w.Show()
}

# ---- 窗口二：录制设置（独立窗口） ----
$script:RecWin = $null
$script:RecLv  = $null
$script:RecTip = $null

function Sync-RecList {
    if ($script:RecWin -eq $null -or $script:RecWin.IsDisposed) { return }
    $lv = $script:RecLv
    $lv.BeginUpdate()
    $lv.Items.Clear()
    $rows = @()
    foreach ($d in $script:Dev.sm)  { $rows += ,@{ o = $d; t = '立体声混音' } }
    foreach ($d in $script:Dev.mic) { $rows += ,@{ o = $d; t = '麦克风' } }
    foreach ($r in $rows) {
        $o = $r.o
        $st = switch ([int]$o.State) {
            1 { '可用' } 2 { '未插入' } 4 { '已被禁用' } 8 { '驱动未加载' }
            default { '状态码 ' + $o.State }
        }
        $lvi = New-Object Windows.Forms.ListViewItem([string]$o.Name)
        [void]$lvi.SubItems.Add($r.t)
        [void]$lvi.SubItems.Add($st)
        [void]$lvi.SubItems.Add($(if ($o.Id -eq $script:Dev.defMic) { '是' } else { '' }))
        $lvi.Tag = $o.Id
        [void]$lv.Items.Add($lvi)
    }
    $lv.EndUpdate()

    if ($script:Dev.defSm) {
        $script:RecTip.Text = ('已找到可用的立体声混音：' + $script:Dev.defSmName + '，可以直接用。')
    } elseif (@($script:Dev.sm).Count -gt 0) {
        $script:RecTip.Text = ('混音存在但不可用：在 Windows 录音面板里右键空白处 → 勾“显示禁用的设备” → 右键启用它。')
    } else {
        $script:RecTip.Text = '本机没有立体声混音。不装虚拟声卡时，没有任何程序能把声音送进麦克风。'
    }
}

function Show-RecPanel {
    if ($script:RecWin -ne $null -and -not $script:RecWin.IsDisposed) {
        Refresh-Devices
        Sync-RecList
        $script:RecWin.Activate()
        return
    }
    $w = New-Object Windows.Forms.Form
    $w.Text = '录制设置 · B站MC小游戏'
    $w.ClientSize = New-Object Drawing.Size -ArgumentList 700, 470
    $w.MinimumSize = New-Object Drawing.Size -ArgumentList 700, 440
    $w.StartPosition = 'CenterScreen'
    $w.ShowIcon = $false
    $w.MinimizeBox = $false

    $tip = New-Object Windows.Forms.Label
    $tip.SetBounds(14, 12, 672, 20)
    $tip.Text = '本机的录音设备（「立体声混音」可用时，才能把录音送进麦克风）：'
    $w.Controls.Add($tip)

    $lv = New-Object Windows.Forms.ListView
    $lv.SetBounds(14, 38, 672, 292)
    $lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.MultiSelect = $false
    $lv.HideSelection = $false
    [void]$lv.Columns.Add('设备名称', 400)
    [void]$lv.Columns.Add('类型', 90)
    [void]$lv.Columns.Add('状态', 90)
    [void]$lv.Columns.Add('当前默认', 80)
    $lv.Anchor = 'Top,Left,Right,Bottom'
    $w.Controls.Add($lv)
    $script:RecLv = $lv

    $note = New-Object Windows.Forms.Label
    $note.SetBounds(14, 334, 672, 34)
    $note.Text = '…'
    $note.Anchor = 'Bottom,Left,Right'
    $w.Controls.Add($note)
    $script:RecTip = $note

    $bRef = New-Object Windows.Forms.Button; $bRef.SetBounds(14, 372, 108, 32); $bRef.Text = '重新检测'
    $bRef.Anchor = 'Bottom,Left'
    $bSet = New-Object Windows.Forms.Button; $bSet.SetBounds(130, 372, 168, 32); $bSet.Text = '设为默认录音设备'
    $bSet.Anchor = 'Bottom,Left'
    $bSys = New-Object Windows.Forms.Button; $bSys.SetBounds(306, 372, 186, 32); $bSys.Text = '打开 Windows 录音面板'
    $bSys.Anchor = 'Bottom,Left'
    $bCls = New-Object Windows.Forms.Button; $bCls.SetBounds(560, 424, 126, 32); $bCls.Text = '关闭'
    $bCls.Anchor = 'Bottom,Right'
    foreach ($b in @($bRef, $bSet, $bSys, $bCls)) { $w.Controls.Add($b) }

    $hint = New-Object Windows.Forms.Label
    $hint.SetBounds(14, 412, 520, 46)
    $hint.Text = '没有混音？多数声卡要在 Windows 的录音面板里先"显示禁用的设备"再启用立体声混音。'
    $hint.Anchor = 'Bottom,Left,Right'
    $w.Controls.Add($hint)

    Apply-WinTheme $w @($bRef, $bSet, $bSys, $bCls) @($tip, $note, $hint) @($lv) @()

    $bRef.Add_Click({ Refresh-Devices; Sync-RecList })
    $bSys.Add_Click({ Open-SysRecPanel })
    $bSet.Add_Click({
        if ($script:RecLv.SelectedItems.Count -eq 0) { Log '先在列表里选一个设备。'; return }
        $id = [string]$script:RecLv.SelectedItems[0].Tag
        $nm = $script:RecLv.SelectedItems[0].Text
        $rc = [Native]::SetDefaultCapture($id)
        if ($rc -eq 0) { Log ('已把默认录音设备设为：' + $nm) }
        elseif ($rc -eq -2) { Log '本系统不允许程序切换默认设备，请在 Windows 录音面板里手动设置。' }
        else { Log ('切换失败（代码 {0}），请在 Windows 录音面板里手动设置。' -f $rc) }
        Refresh-Devices
        Sync-RecList
    })
    $bCls.Add_Click({ $w.Close() })
    $w.Add_FormClosed({ $script:RecWin = $null; $script:RecLv = $null; $script:RecTip = $null })
    $script:RecWin = $w

    Refresh-Devices
    Sync-RecList
    $w.Show()
}

# ---------- 5.5) 格式转换：任意格式 → MP3（用系统自带 Media Foundation，不装任何东西） ----------
$script:WrtReady    = $false
$script:LastConvDir = ''

function Init-WinRT {
    if ($script:WrtReady) { return $true }
    try {
        [void][Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
        [void][Windows.Storage.StorageFolder, Windows.Storage, ContentType = WindowsRuntime]
        [void][Windows.Storage.CreationCollisionOption, Windows.Storage, ContentType = WindowsRuntime]
        [void][Windows.Media.Transcoding.MediaTranscoder, Windows.Media.Transcoding, ContentType = WindowsRuntime]
        [void][Windows.Media.MediaProperties.MediaEncodingProfile, Windows.Media.MediaProperties, ContentType = WindowsRuntime]
        [void][Windows.Media.MediaProperties.AudioEncodingQuality, Windows.Media.MediaProperties, ContentType = WindowsRuntime]
        $script:WrtReady = $true
    } catch {
        Log ('本机没有可用的转码组件（需要 Windows 10 及以上）：' + $_.Exception.Message)
        $script:WrtReady = $false
    }
    return $script:WrtReady
}

# WinRT 的异步调用：边等边让界面刷新，避免假死
function Await-Op($op, [int]$timeoutSec) {
    if ($timeoutSec -le 0) { $timeoutSec = 300 }
    $end = (Get-Date).AddSeconds($timeoutSec)
    while ([int]$op.Status -eq 0) {
        if ((Get-Date) -gt $end) { try { $op.Cancel() } catch { }; throw '转换超时' }
        [Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 60
    }
    if ([int]$op.Status -eq 2) { throw '转换被取消' }
    if ([int]$op.Status -eq 3) { throw ('系统转码报错：' + $op.ErrorCode) }
    try { return $op.GetResults() } catch { return $null }
}

function Get-UniquePath([string]$p) {
    if (-not (Test-Path -LiteralPath $p)) { return $p }
    $dir  = [IO.Path]::GetDirectoryName($p)
    $base = [IO.Path]::GetFileNameWithoutExtension($p)
    $ext  = [IO.Path]::GetExtension($p)
    for ($k = 2; $k -lt 999; $k++) {
        $c = Join-Path $dir ('{0} ({1}){2}' -f $base, $k, $ext)
        if (-not (Test-Path -LiteralPath $c)) { return $c }
    }
    return $p
}

function Get-EncProfile([string]$fmt) {
    $q = [Windows.Media.MediaProperties.AudioEncodingQuality]::High
    switch ($fmt) {
        'mp3'  { return [Windows.Media.MediaProperties.MediaEncodingProfile]::CreateMp3($q) }
        'wav'  { return [Windows.Media.MediaProperties.MediaEncodingProfile]::CreateWav($q) }
        'wma'  { return [Windows.Media.MediaProperties.MediaEncodingProfile]::CreateWma($q) }
        'm4a'  { return [Windows.Media.MediaProperties.MediaEncodingProfile]::CreateM4a($q) }
        'aac'  { return [Windows.Media.MediaProperties.MediaEncodingProfile]::CreateM4a($q) }
        'flac' { try { return [Windows.Media.MediaProperties.MediaEncodingProfile]::CreateFlac($q) } catch { return $null } }
    }
    return $null
}

# 平台加密格式：系统转码器读不了，本工具也不去破解
$script:DrmExt = @('.ncm', '.qmc', '.qmc0', '.qmc2', '.qmc3', '.qmcflac', '.qmcogg',
                   '.mflac', '.mgg', '.mgg1', '.kgm', '.kgma', '.kwm', '.xm', '.tm0', '.tm2', '.tm3', '.tm6')

function Test-DrmFile([string]$path) {
    $e = [IO.Path]::GetExtension($path).ToLower()
    return ($e -in $script:DrmExt)
}

function Convert-Audio([string]$src, [string]$dst, [string]$fmt) {
    if (-not (Init-WinRT)) { return $false }
    $fmt = $fmt.ToLower()
    try {
        if ([IO.Path]::GetExtension($src) -ieq ('.' + $fmt)) {
            Copy-Item -LiteralPath $src -Destination $dst -Force
            return $true
        }
        $prof = Get-EncProfile $fmt
        if ($prof -eq $null) {
            Log ('本机转码器不支持输出 {0}，换一种格式试试。' -f $fmt.ToUpper())
            return $false
        }
        $inFile  = Await-Op ([Windows.Storage.StorageFile]::GetFileFromPathAsync($src)) 0
        $outDir  = Await-Op ([Windows.Storage.StorageFolder]::GetFolderFromPathAsync([IO.Path]::GetDirectoryName($dst))) 0
        $outFile = Await-Op ($outDir.CreateFileAsync([IO.Path]::GetFileName($dst), [Windows.Storage.CreationCollisionOption]::ReplaceExisting)) 0
        $tc = New-Object Windows.Media.Transcoding.MediaTranscoder
        $prep = Await-Op ($tc.PrepareFileTranscodeAsync($inFile, $outFile, $prof)) 0
        if (-not $prep.CanTranscode) {
            Log ('系统认不出这个格式，转不了：{0}（{1}）' -f [IO.Path]::GetFileName($src), $prep.FailureReason)
            return $false
        }
        [void](Await-Op ($prep.TranscodeAsync()) 0)
        return $true
    } catch {
        Log ('转换失败：{0} —— {1}' -f [IO.Path]::GetFileName($src), $_.Exception.Message)
        return $false
    }
}

function Convert-ToMp3([string]$src, [string]$dst) {
    return (Convert-Audio $src $dst 'mp3')
}

# ---- 窗口三：转换其他格式（独立窗口，可批量） ----
$script:ConvWin  = $null
$script:ConvList = $null
$script:ConvFmt  = $null
$script:ConvStat = $null
$script:ConvRbCover = $null
$script:ConvRbAdd   = $null
$script:ConvRbSave  = $null

function Show-ConvWindow {
    if ($script:ConvWin -ne $null -and -not $script:ConvWin.IsDisposed) {
        $script:ConvWin.Activate(); return
    }
    $w = New-Object Windows.Forms.Form
    $w.Text = '转换其他格式 · B站MC小游戏'
    $w.ClientSize = New-Object Drawing.Size -ArgumentList 620, 480
    $w.MinimumSize = New-Object Drawing.Size -ArgumentList 620, 480
    $w.StartPosition = 'CenterScreen'
    $w.ShowIcon = $false
    $w.MinimizeBox = $false

    $tip = New-Object Windows.Forms.Label
    $tip.SetBounds(14, 12, 592, 18)
    $tip.Text = '选要转换的音频（可多选，系统能读的都能转）：'
    $w.Controls.Add($tip)

    $lb = New-Object Windows.Forms.ListBox
    $lb.SetBounds(14, 34, 428, 184)
    $lb.SelectionMode = 'MultiExtended'
    $lb.HorizontalScrollbar = $true
    $w.Controls.Add($lb)
    $script:ConvList = $lb

    $bPick = New-Object Windows.Forms.Button; $bPick.SetBounds(452, 34, 154, 30); $bPick.Text = '添加文件…'
    $bRm   = New-Object Windows.Forms.Button; $bRm.SetBounds(452, 70, 154, 30);   $bRm.Text = '移除所选'
    $bClr  = New-Object Windows.Forms.Button; $bClr.SetBounds(452, 106, 154, 30); $bClr.Text = '清空列表'
    foreach ($b in @($bPick, $bRm, $bClr)) { $w.Controls.Add($b) }

    $lblFmt = New-Object Windows.Forms.Label
    $lblFmt.SetBounds(14, 232, 78, 20); $lblFmt.Text = '输出格式：'
    $w.Controls.Add($lblFmt)

    $cbo = New-Object Windows.Forms.ComboBox
    $cbo.SetBounds(94, 228, 160, 24)
    $cbo.DropDownStyle = 'DropDownList'
    [void]$cbo.Items.AddRange([object[]]@('MP3', 'WAV', 'FLAC', 'M4A', 'WMA'))
    $cbo.SelectedIndex = 0
    $w.Controls.Add($cbo)
    $script:ConvFmt = $cbo

    $lblAfter = New-Object Windows.Forms.Label
    $lblAfter.SetBounds(14, 264, 78, 20); $lblAfter.Text = '转换完成后：'
    $w.Controls.Add($lblAfter)

    $rbCover = New-Object Windows.Forms.RadioButton; $rbCover.SetBounds(96, 262, 190, 22); $rbCover.Text = '覆盖原文件'
    $rbAdd   = New-Object Windows.Forms.RadioButton; $rbAdd.SetBounds(96, 286, 220, 22);   $rbAdd.Text = '添加到音频列表'
    $rbSave  = New-Object Windows.Forms.RadioButton; $rbSave.SetBounds(96, 310, 190, 22);  $rbSave.Text = '另存为…'
    $rbAdd.Checked = $true
    foreach ($r in @($rbCover, $rbAdd, $rbSave)) { $w.Controls.Add($r) }
    $script:ConvRbCover = $rbCover
    $script:ConvRbAdd   = $rbAdd
    $script:ConvRbSave  = $rbSave

    $note1 = New-Object Windows.Forms.Label
    $note1.SetBounds(14, 340, 592, 18)
    $note1.Text = '覆盖原文件：转好之后删掉原文件；原本就是目标格式的会直接跳过。'
    $w.Controls.Add($note1)

    $note2 = New-Object Windows.Forms.Label
    $note2.SetBounds(14, 360, 592, 18)
    $note2.Text = '另存为：一个文件弹保存框，多个文件选目标文件夹（重名自动加序号）。'
    $w.Controls.Add($note2)

    $note3 = New-Object Windows.Forms.Label
    $note3.SetBounds(14, 380, 592, 18)
    $note3.Text = 'QQ音乐 / 网易云的 .ncm .qmc .mflac .kgm 等是平台加密格式，系统读不了，本工具也不绕过加密。'
    $w.Controls.Add($note3)

    $stat = New-Object Windows.Forms.Label
    $stat.SetBounds(14, 406, 592, 20); $stat.Text = '等待开始。'
    $w.Controls.Add($stat)
    $script:ConvStat = $stat

    $bGo  = New-Object Windows.Forms.Button; $bGo.SetBounds(14, 432, 140, 34);  $bGo.Text = '开始转换'
    $bCls = New-Object Windows.Forms.Button; $bCls.SetBounds(466, 432, 140, 34); $bCls.Text = '关闭'
    $w.Controls.Add($bGo); $w.Controls.Add($bCls)

    Apply-WinTheme $w @($bPick, $bRm, $bClr, $bGo, $bCls) `
        @($tip, $lblFmt, $lblAfter, $note1, $note2, $note3, $stat) @($lb) @() @($rbCover, $rbAdd, $rbSave)
    $cbo.Font = $w.Font
    if ($script:Layout -eq 'new') {
        $cbo.FlatStyle = 'Flat'; $cbo.BackColor = [Drawing.Color]::White
        $cbo.ForeColor = [Drawing.Color]::FromArgb(28, 28, 30)
    }

    $bPick.Add_Click({
        $ofd = New-Object Windows.Forms.OpenFileDialog
        $ofd.Multiselect = $true
        $ofd.Filter = '音频文件|*.mp3;*.wav;*.flac;*.m4a;*.aac;*.wma;*.aiff;*.aif;*.amr;*.ape;*.ogg;*.opus;*.ncm;*.qmc0;*.qmcflac;*.mflac;*.mgg;*.kgm;*.kwm|所有文件|*.*'
        if ($script:LastConvDir -ne '' -and (Test-Path -LiteralPath $script:LastConvDir)) { $ofd.InitialDirectory = $script:LastConvDir }
        if ($ofd.ShowDialog() -ne 'OK') { return }
        foreach ($f in $ofd.FileNames) {
            if (-not $script:ConvList.Items.Contains($f)) { [void]$script:ConvList.Items.Add($f) }
        }
        if ($ofd.FileNames.Count -gt 0) { $script:LastConvDir = [IO.Path]::GetDirectoryName($ofd.FileNames[0]) }
        $script:ConvStat.Text = ('待转换 {0} 个文件。' -f $script:ConvList.Items.Count)
    })
    $bRm.Add_Click({
        $picked = @()
        foreach ($i in $script:ConvList.SelectedIndices) { $picked += $i }
        [array]::Reverse($picked)
        foreach ($i in $picked) { $script:ConvList.Items.RemoveAt($i) }
        $script:ConvStat.Text = ('待转换 {0} 个文件。' -f $script:ConvList.Items.Count)
    })
    $bClr.Add_Click({
        $script:ConvList.Items.Clear()
        $script:ConvStat.Text = '等待开始。'
    })
    $bGo.Add_Click({ Do-ConvBatch })
    $bCls.Add_Click({ $w.Close() })
    $w.Add_FormClosed({ $script:ConvWin = $null; $script:ConvList = $null; $script:ConvFmt = $null; $script:ConvStat = $null })
    $script:ConvWin = $w
    $w.Show()
}

function Do-ConvBatch {
    if ($script:ConvList -eq $null) { return }
    $files = @()
    foreach ($o in $script:ConvList.Items) { $files += [string]$o }
    if ($files.Count -eq 0) { $script:ConvStat.Text = '先添加要转换的文件。'; return }

    $fmt = 'mp3'
    if ($script:ConvFmt.SelectedItem -ne $null) { $fmt = ([string]$script:ConvFmt.SelectedItem).ToLower() }

    $mode = 'list'
    if ($script:ConvRbCover.Checked) { $mode = 'cover' }
    elseif ($script:ConvRbSave.Checked) { $mode = 'save' }

    $saveTo = ''
    if ($mode -eq 'save') {
        if ($files.Count -eq 1) {
            $sfd = New-Object Windows.Forms.SaveFileDialog
            $sfd.Filter = ('{0} 音频|*.{1}' -f $fmt.ToUpper(), $fmt)
            $sfd.FileName = ([IO.Path]::GetFileNameWithoutExtension($files[0]) + '.' + $fmt)
            $d0 = [IO.Path]::GetDirectoryName($files[0])
            if ($d0 -ne '') { $sfd.InitialDirectory = $d0 }
            if ($sfd.ShowDialog() -ne 'OK') { return }
            $saveTo = $sfd.FileName
        } else {
            $fbd = New-Object Windows.Forms.FolderBrowserDialog
            $fbd.Description = '选择存放转换后文件的文件夹'
            if ($fbd.ShowDialog() -ne 'OK') { return }
            $saveTo = $fbd.SelectedPath
        }
    }

    $ok = 0; $skip = 0; $bad = 0
    $added = @()
    $idx = 0
    foreach ($f in $files) {
        $idx++
        $bn = [IO.Path]::GetFileName($f)
        $script:ConvStat.Text = ('正在转换 {0}/{1}：{2}' -f $idx, $files.Count, $bn)
        [Windows.Forms.Application]::DoEvents()

        if (-not (Test-Path -LiteralPath $f)) { Log ('找不到文件：' + $bn); $bad++; continue }
        if (Test-DrmFile $f) {
            Log ('跳过（平台加密格式，系统转码器读不了）：' + $bn)
            $bad++; continue
        }
        $curExt = [IO.Path]::GetExtension($f).ToLower()
        if ($curExt -eq ('.' + $fmt)) {
            Log ('已经是 {0}，跳过：{1}' -f $fmt.ToUpper(), $bn)
            $skip++
            if ($mode -eq 'list') { $added += $f }
            continue
        }

        $dir  = [IO.Path]::GetDirectoryName($f)
        $base = [IO.Path]::GetFileNameWithoutExtension($f)
        $dst  = ''
        if ($mode -eq 'cover') {
            $dst = Join-Path $dir ($base + '.' + $fmt)
        } elseif ($mode -eq 'save') {
            if ($files.Count -eq 1) { $dst = $saveTo }
            else { $dst = Get-UniquePath (Join-Path $saveTo ($base + '.' + $fmt)) }
        } else {
            $dst = Get-UniquePath (Join-Path $dir ($base + '.' + $fmt))
        }

        if (Convert-Audio $f $dst $fmt) {
            if ((Test-Path -LiteralPath $dst) -and ((Get-Item -LiteralPath $dst).Length -eq 0)) {
                Remove-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue
                Log ('输出是空文件，已删除：' + [IO.Path]::GetFileName($dst))
                $bad++
            } else {
                $ok++
                Log ('已转换：{0} → {1}' -f $bn, [IO.Path]::GetFileName($dst))
                if ($mode -eq 'cover') {
                    Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
                    Log ('原文件已删除：' + $bn)
                }
                if ($mode -eq 'list') { $added += $dst }
            }
        } else {
            $bad++
            if ((Test-Path -LiteralPath $dst) -and ((Get-Item -LiteralPath $dst).Length -eq 0)) {
                Remove-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue
            }
        }
        [Windows.Forms.Application]::DoEvents()
    }

    if ($added.Count -gt 0) { Add-Files $added }
    $script:ConvStat.Text = ('完成：成功 {0}，跳过 {1}，失败 {2}。' -f $ok, $skip, $bad)
    Log ('批量转换结束：成功 {0}，跳过 {1}，失败 {2}' -f $ok, $skip, $bad)
}

# ---------- 6) 界面：新版三栏 / 旧版 Windows 原生 ----------
$script:Layout  = 'new'
$script:Vol     = 85
$script:Loop    = $false
$script:Auto    = $true
$script:SelIdx  = -1
$script:Syncing = $false
$script:Seq     = $false
$script:LenMs   = 0
$script:LastSec = -1
$script:Paused  = $false
$script:Marked  = -1
$script:StartTick = 0
$script:seps    = New-Object Collections.ArrayList

# 启动设置：记住上次设置 / 启动固定旧版界面
$script:Remember = [bool](Get-Cfg 'Remember' 0)
$script:BootOld  = [bool](Get-Cfg 'StartOld' 0)
if ($script:Remember) {
    $script:Vol  = [int](Get-Cfg 'Vol'  $script:Vol)
    $script:Loop = [bool](Get-Cfg 'Loop' 0)
    $script:Auto = [bool](Get-Cfg 'Auto' 1)
    $script:Seq  = [bool](Get-Cfg 'Seq' 0)
    if ($script:Vol -lt 0) { $script:Vol = 0 }
    if ($script:Vol -gt 100) { $script:Vol = 100 }
}

$form = New-Object Windows.Forms.Form
$form.Text = '麦克风放音工具 · B站MC小游戏'
$form.ClientSize = New-Object Drawing.Size -ArgumentList 1010, 700
$form.MinimumSize = New-Object Drawing.Size -ArgumentList 1010, 700
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object Drawing.Font -ArgumentList 'Microsoft YaHei UI', 9
$form.AllowDrop = $true
$script:form = $form

$panelNew = New-Object Windows.Forms.Panel
$panelNew.SetBounds(0, 0, 1010, 700)
$panelNew.AllowDrop = $true
$form.Controls.Add($panelNew)

$script:panelNew = $panelNew

# 两套界面共用同一批文字控件：按语义键写，谁存在就写谁
function UI-Text([string]$key, [string]$text, $color) {
    $targets = @()
    if     ($key -eq 'def')   { $targets = @($lblDefault) }
    elseif ($key -eq 'sm')    { $targets = @($lblSm) }
    elseif ($key -eq 'cur')   { $targets = @($script:lblCur) }
    elseif ($key -eq 'total') { $targets = @($script:lblTotal) }
    elseif ($key -eq 'now')   { $targets = @($script:lblNow) }
    elseif ($key -eq 'mic')   { $targets = @($script:lblMic) }
    elseif ($key -eq 'mode')  { $targets = @($script:lblMode) }
    # 旧版（Windows 原生）样式下文字统一用黑色，保持传统控件观感
    $useColor = ($color -ne $null -and $script:Layout -eq 'new')
    foreach ($c in $targets) {
        if ($c -eq $null) { continue }
        try {
            $c.Text = $text
            if ($useColor) { $c.ForeColor = $color }
        } catch { }
    }
}

function New-Sep([int]$x, [int]$y, [int]$w, [string]$text) {
    $l = New-Object Windows.Forms.Label
    $l.SetBounds($x, $y, $w, 16)
    $l.Text = $text
    $l.TextAlign = 'MiddleCenter'
    $l.ForeColor = [Drawing.Color]::Gray
    $l.Font = New-Object Drawing.Font -ArgumentList 'Microsoft YaHei UI', 8.25
    try { [void]$script:seps.Add($l) } catch { }
    return $l
}

# ==================== 新版：三栏 ====================
$grpT = New-Object Windows.Forms.GroupBox
$grpT.SetBounds(12, 10, 152, 476); $grpT.Text = ' 工具栏 '
$panelNew.Controls.Add($grpT)

$btnAdd = New-Object Windows.Forms.Button
$btnAdd.SetBounds(12, 24, 128, 36); $btnAdd.Text = '添加音频'
$btnAdd.Font = New-Object Drawing.Font -ArgumentList 'Microsoft YaHei UI', 9.75, ([Drawing.FontStyle]::Bold)
$btnDel  = New-Object Windows.Forms.Button; $btnDel.SetBounds(12, 66, 62, 26);   $btnDel.Text = '删除'
$btnUp   = New-Object Windows.Forms.Button; $btnUp.SetBounds(78, 66, 62, 26);    $btnUp.Text = '上移'
$btnDown = New-Object Windows.Forms.Button; $btnDown.SetBounds(12, 96, 128, 26); $btnDown.Text = '下移'
$grpT.Controls.Add($btnAdd); $grpT.Controls.Add($btnDel)
$grpT.Controls.Add($btnUp); $grpT.Controls.Add($btnDown)

$grpT.Controls.Add((New-Sep 12 126 128 '— 设备 —'))
$btnRefresh = New-Object Windows.Forms.Button; $btnRefresh.SetBounds(12, 146, 128, 26); $btnRefresh.Text = '重新检测'
$btnSound   = New-Object Windows.Forms.Button; $btnSound.SetBounds(12, 176, 128, 26);   $btnSound.Text = '打开录制设置'
$btnVol     = New-Object Windows.Forms.Button; $btnVol.SetBounds(12, 206, 128, 26);     $btnVol.Text = '系统音量'
$grpT.Controls.Add($btnRefresh); $grpT.Controls.Add($btnSound); $grpT.Controls.Add($btnVol)

$grpT.Controls.Add((New-Sep 12 238 128 '— 播放 —'))
$btnPlay = New-Object Windows.Forms.Button
$btnPlay.SetBounds(12, 258, 128, 66)
$btnPlay.Text = '放给对方听' + [Environment]::NewLine + '（切混音并播放）'
$btnPlay.Font = New-Object Drawing.Font -ArgumentList 'Microsoft YaHei UI', 10.5, ([Drawing.FontStyle]::Bold)
$btnPlay.BackColor = [Drawing.Color]::FromArgb(255, 232, 150)
$btnStop = New-Object Windows.Forms.Button; $btnStop.SetBounds(12, 328, 62, 28); $btnStop.Text = '停止'
$btnPrev = New-Object Windows.Forms.Button; $btnPrev.SetBounds(78, 328, 62, 28); $btnPrev.Text = '试听'
$btnTalk = New-Object Windows.Forms.Button; $btnTalk.SetBounds(12, 360, 128, 30); $btnTalk.Text = '切回真麦克风'
$btnTalk.BackColor = [Drawing.Color]::FromArgb(198, 239, 206)
$grpT.Controls.Add($btnPlay); $grpT.Controls.Add($btnStop)
$grpT.Controls.Add($btnPrev); $grpT.Controls.Add($btnTalk)

$btnConv2 = New-Object Windows.Forms.Button
$btnConv2.SetBounds(12, 398, 128, 22); $btnConv2.Text = '转换其他格式…'
$grpT.Controls.Add($btnConv2)
$lblTbHint = New-Object Windows.Forms.Label
$lblTbHint.SetBounds(12, 424, 128, 20)
$lblTbHint.Text = '试听＝只自己听，不占麦克风'
$lblTbHint.ForeColor = [Drawing.Color]::Gray
$lblTbHint.Font = New-Object Drawing.Font -ArgumentList 'Microsoft YaHei UI', 8.25
$grpT.Controls.Add($lblTbHint)

# 顺序播放开关（打开=播完自动接下一首；关闭=只播当前这一条）
$script:chkSeq = New-Object Windows.Forms.CheckBox
$script:chkSeq.SetBounds(12, 446, 128, 20)
$script:chkSeq.Text = '顺序播放'
$script:chkSeq.Checked = [bool]$script:Seq
$grpT.Controls.Add($script:chkSeq)

$grp = New-Object Windows.Forms.GroupBox
$grp.SetBounds(170, 10, 500, 476); $grp.Text = ' 音频栏（把录音放这里） '
$panelNew.Controls.Add($grp)

$lvw = New-Object Windows.Forms.ListView
$lvw.SetBounds(12, 24, 476, 396)
$lvw.View = 'Details'; $lvw.FullRowSelect = $true; $lvw.MultiSelect = $false; $lvw.HideSelection = $false
[void]$lvw.Columns.Add('文件名', 320)
[void]$lvw.Columns.Add('时长', 58)
[void]$lvw.Columns.Add('状态', 74)
$grp.Controls.Add($lvw)

$btnConv = New-Object Windows.Forms.Button
$btnConv.SetBounds(12, 424, 118, 26); $btnConv.Text = '格式转换…'
$grp.Controls.Add($btnConv)

$btnBack5 = New-Object Windows.Forms.Button
$btnBack5.SetBounds(136, 423, 38, 24); $btnBack5.Text = '-5s'
$grp.Controls.Add($btnBack5)

$script:trkSeek = New-Object Windows.Forms.TrackBar
$script:trkSeek.SetBounds(180, 421, 262, 26)
$script:trkSeek.Minimum = 0; $script:trkSeek.Maximum = 1000
$script:trkSeek.TickStyle = 'None'; $script:trkSeek.SmallChange = 1; $script:trkSeek.LargeChange = 10
$grp.Controls.Add($script:trkSeek)

$btnFwd5 = New-Object Windows.Forms.Button
$btnFwd5.SetBounds(448, 423, 38, 24); $btnFwd5.Text = '+5s'
$grp.Controls.Add($btnFwd5)

$lblHint = New-Object Windows.Forms.Label
$lblHint.SetBounds(12, 450, 476, 26)
$lblHint.Text = '把文件拖进这个框即可添加；单击选中，双击播放；在列表上点右键可以另存为。'
$lblHint.ForeColor = [Drawing.Color]::Gray
$grp.Controls.Add($lblHint)

$grpd = New-Object Windows.Forms.GroupBox
$grpd.SetBounds(680, 10, 318, 476); $grpd.Text = ' 调试栏 '
$panelNew.Controls.Add($grpd)

$lblDefault = New-Object Windows.Forms.Label
$lblDefault.SetBounds(12, 22, 294, 40)
$lblDefault.Text = '正在检测设备…'
$lblDefault.Font = New-Object Drawing.Font -ArgumentList 'Microsoft YaHei UI', 9.75, ([Drawing.FontStyle]::Bold)
$grpd.Controls.Add($lblDefault)

$lblSm = New-Object Windows.Forms.Label
$lblSm.SetBounds(12, 64, 294, 54); $lblSm.Text = '…'
$grpd.Controls.Add($lblSm)

$grpd.Controls.Add((New-Sep 12 120 294 '— 当前播放 —'))
$script:lblCur = New-Object Windows.Forms.Label
$script:lblCur.SetBounds(12, 138, 294, 18); $script:lblCur.Text = '未选择文件'
$grpd.Controls.Add($script:lblCur)

$script:lblTotal = New-Object Windows.Forms.Label
$script:lblTotal.SetBounds(12, 160, 140, 16); $script:lblTotal.Text = '总长 --:--'
$script:lblTotal.ForeColor = [Drawing.Color]::Gray
$grpd.Controls.Add($script:lblTotal)
$script:lblNow = New-Object Windows.Forms.Label
$script:lblNow.SetBounds(158, 160, 148, 16); $script:lblNow.Text = '已放 00:00'
$script:lblNow.ForeColor = [Drawing.Color]::Gray
$grpd.Controls.Add($script:lblNow)

$lblVol = New-Object Windows.Forms.Label
$lblVol.SetBounds(12, 182, 200, 16); $lblVol.Text = '放音音量'
$grpd.Controls.Add($lblVol)
$trkVol = New-Object Windows.Forms.TrackBar
$trkVol.SetBounds(12, 198, 294, 28)
$trkVol.Minimum = 0; $trkVol.Maximum = 100; $trkVol.Value = [int]$script:Vol; $trkVol.TickStyle = 'None'
$grpd.Controls.Add($trkVol)
$script:trkVol = $trkVol

$script:chkLoop = New-Object Windows.Forms.CheckBox
$script:chkLoop.SetBounds(12, 228, 220, 20); $script:chkLoop.Text = '放完后循环播放'
$script:chkLoop.Checked = [bool]$script:Loop
$script:chkAuto = New-Object Windows.Forms.CheckBox
$script:chkAuto.SetBounds(12, 248, 294, 20); $script:chkAuto.Checked = [bool]$script:Auto
$script:chkAuto.Text = '放完自动切回真麦克风'
$grpd.Controls.Add($script:chkLoop); $grpd.Controls.Add($script:chkAuto)

$grpd.Controls.Add((New-Sep 12 274 294 '— 设备诊断 —'))
$script:lblMic = New-Object Windows.Forms.Label
$script:lblMic.SetBounds(12, 292, 294, 40); $script:lblMic.Text = '真麦克风：检测中…'
$script:lblMic.ForeColor = [Drawing.Color]::DimGray
$grpd.Controls.Add($script:lblMic)

$script:lblMode = New-Object Windows.Forms.Label
$script:lblMode.SetBounds(12, 336, 294, 18); $script:lblMode.Text = '当前状态：空闲'
$script:lblMode.Font = New-Object Drawing.Font -ArgumentList 'Microsoft YaHei UI', 9, ([Drawing.FontStyle]::Bold)
$grpd.Controls.Add($script:lblMode)

$lblHot = New-Object Windows.Forms.Label
$lblHot.SetBounds(12, 358, 294, 34)
$lblHot.Text = '热键：Ctrl+Alt+1 播放/停止　Ctrl+Alt+2 切回真麦克风（窗口在后台也有效）'
$lblHot.ForeColor = [Drawing.Color]::Gray
$lblHot.Font = New-Object Drawing.Font -ArgumentList 'Microsoft YaHei UI', 8.25
$grpd.Controls.Add($lblHot)

$btnHelp    = New-Object Windows.Forms.Button; $btnHelp.SetBounds(12, 398, 140, 28);   $btnHelp.Text = '使用说明'
$btnSaveLog = New-Object Windows.Forms.Button; $btnSaveLog.SetBounds(160, 398, 146, 28); $btnSaveLog.Text = '保存日志'
$btnSwitch  = New-Object Windows.Forms.Button; $btnSwitch.SetBounds(12, 432, 294, 28);  $btnSwitch.Text = '切换到旧版界面（Windows 原生）'
$grpd.Controls.Add($btnHelp); $grpd.Controls.Add($btnSaveLog); $grpd.Controls.Add($btnSwitch)

$lblLog = New-Object Windows.Forms.Label
$lblLog.SetBounds(12, 496, 420, 18); $lblLog.Text = '运行日志（出问题时把这段发给助手）'
$panelNew.Controls.Add($lblLog)

$script:chkRemember = New-Object Windows.Forms.CheckBox
$script:chkRemember.SetBounds(470, 494, 136, 20)
$script:chkRemember.Text = '记住上次设置'
$script:chkRemember.Checked = [bool]$script:Remember
$panelNew.Controls.Add($script:chkRemember)

$script:chkStartOld = New-Object Windows.Forms.CheckBox
$script:chkStartOld.SetBounds(626, 494, 168, 20)
$script:chkStartOld.Text = '启动用旧版界面'
$script:chkStartOld.Checked = [bool]$script:BootOld
$panelNew.Controls.Add($script:chkStartOld)

$txtLog = New-Object Windows.Forms.TextBox
$txtLog.SetBounds(12, 516, 986, 172)
$txtLog.Multiline = $true; $txtLog.ReadOnly = $true; $txtLog.ScrollBars = 'Vertical'
$txtLog.Font = New-Object Drawing.Font -ArgumentList 'Consolas', 9
$txtLog.Anchor = 'Top,Left,Right,Bottom'
$panelNew.Controls.Add($txtLog)
$script:txtLog = $txtLog

# ==================== 样式：新版（现代平铺）/ 旧版（Windows 原生控件样式） ====================
# 注意：两套样式共用同一批控件、同一套坐标。切换只改字体、颜色、边框、按钮风格，位置一律不动。

function New-Font([string]$n, [double]$sz, [bool]$b) {
    # 固定用 4 参数构造函数，避免 PowerShell 选错重载
    $st = if ($b) { [Drawing.FontStyle]::Bold } else { [Drawing.FontStyle]::Regular }
    return (New-Object Drawing.Font -ArgumentList $n, ([single]$sz), $st, ([Drawing.GraphicsUnit]::Point))
}

$script:FontCache = @{}
function Get-ThemeFonts([string]$t) {
    if ($script:FontCache.ContainsKey($t)) { return $script:FontCache[$t] }
    if ($t -eq 'old') {
        # Windows 原生观感：宋体 + 常规字号
        $h1 = @{
            base  = (New-Font 'SimSun' 9 $false)
            bold  = (New-Font 'SimSun' 9 $true)
            big   = (New-Font 'SimSun' 10 $true)
            small = (New-Font 'SimSun' 8.25 $false)
            mono  = (New-Font 'SimSun' 9 $false)
        }
        $script:FontCache['old'] = $h1
        return $h1
    }
    $h2 = @{
        base  = (New-Font 'Microsoft YaHei UI' 9 $false)
        bold  = (New-Font 'Microsoft YaHei UI' 9.75 $true)
        big   = (New-Font 'Microsoft YaHei UI' 10.5 $true)
        small = (New-Font 'Microsoft YaHei UI' 8.25 $false)
        mono  = (New-Font 'Consolas' 9 $false)
    }
    $script:FontCache['new'] = $h2
    return $h2
}

function Set-Theme([string]$t) {
    $script:Layout = $t
    $F = Get-ThemeFonts $t
    $plain  = @($btnAdd, $btnDel, $btnUp, $btnDown, $btnRefresh, $btnSound, $btnVol,
                $btnStop, $btnPrev, $btnHelp, $btnSaveLog, $btnSwitch, $btnConv,
                $btnBack5, $btnFwd5, $btnConv2)
    $accent = @($btnPlay, $btnTalk)
    $labels = @($lblDefault, $lblSm, $script:lblCur, $script:lblTotal, $script:lblNow,
                $script:lblMic, $script:lblMode, $lblVol)
    $hints  = @($lblTbHint, $lblHint, $lblHot)
    $boxes  = @($grpT, $grp, $grpd)
    $checks = @($script:chkLoop, $script:chkAuto, $script:chkSeq, $script:chkRemember, $script:chkStartOld)

    if ($t -eq 'new') {
        # ---- 现代简约：近白底 + 白色卡片 + 发丝线边框 + 单一蓝色强调，不堆色块 ----
        $bg     = [Drawing.Color]::FromArgb(245, 245, 247)
        $card   = [Drawing.Color]::White
        $line   = [Drawing.Color]::FromArgb(227, 227, 230)
        $ink    = [Drawing.Color]::FromArgb(28, 28, 30)
        $sub    = [Drawing.Color]::FromArgb(134, 134, 139)
        $accent = [Drawing.Color]::FromArgb(11, 99, 246)

        $panelNew.BackColor = $bg
        $form.BackColor     = $bg
        $form.Font          = $F.base

        foreach ($b in $plain) {
            $b.FlatStyle = 'Flat'
            $b.UseVisualStyleBackColor = $false
            $b.BackColor = $card
            $b.ForeColor = $ink
            $b.FlatAppearance.BorderSize = 1
            $b.FlatAppearance.BorderColor = $line
            $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(246, 246, 248)
            $b.FlatAppearance.MouseDownBackColor = [Drawing.Color]::FromArgb(238, 238, 241)
            $b.Font = $F.base
        }
        $btnAdd.Font = $F.bold
        $btnSwitch.ForeColor = $sub

        # 唯一的主按钮：实心蓝
        $btnPlay.FlatStyle = 'Flat'
        $btnPlay.UseVisualStyleBackColor = $false
        $btnPlay.BackColor = $accent
        $btnPlay.ForeColor = [Drawing.Color]::White
        $btnPlay.FlatAppearance.BorderSize = 0
        $btnPlay.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(30, 115, 250)
        $btnPlay.FlatAppearance.MouseDownBackColor = [Drawing.Color]::FromArgb(8, 82, 210)
        $btnPlay.Font = $F.big

        # 次按钮：白底描边
        $btnTalk.FlatStyle = 'Flat'
        $btnTalk.UseVisualStyleBackColor = $false
        $btnTalk.BackColor = $card
        $btnTalk.ForeColor = $ink
        $btnTalk.FlatAppearance.BorderSize = 1
        $btnTalk.FlatAppearance.BorderColor = $line
        $btnTalk.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(246, 246, 248)
        $btnTalk.Font = $F.base

        foreach ($b in $boxes) {
            $b.BackColor = $card
            $b.ForeColor = $sub
            $b.Font = $F.base
        }
        $grpT.Text = ' 工具栏 '
        $grp.Text  = ' 音频栏（把录音放这里） '
        $grpd.Text = ' 调试栏 '

        foreach ($l in $labels) { $l.Font = $F.base; $l.ForeColor = $ink }
        $lblDefault.Font = $F.bold
        $script:lblMode.Font = $F.bold
        $script:lblTotal.ForeColor = $sub
        $script:lblNow.ForeColor   = $sub
        $script:lblMic.ForeColor   = $sub
        $lblVol.ForeColor = $ink

        foreach ($h in $hints) { $h.Font = $F.small; $h.ForeColor = $sub }
        $lblLog.Font = $F.base
        $lblLog.ForeColor = $ink
        foreach ($s in $script:seps) { $s.Font = $F.small; $s.ForeColor = [Drawing.Color]::FromArgb(174, 174, 178) }
        foreach ($c in $checks) { $c.Font = $F.base; $c.ForeColor = $ink }

        if ($script:menu -ne $null) {
            $script:menu.Renderer = New-Object Windows.Forms.ToolStripProfessionalRenderer
            $script:menu.Font = $F.base
            $script:menu.ForeColor = $ink
            foreach ($mi in $script:menu.Items) { $mi.ForeColor = $ink }
        }

        $lvw.BorderStyle = 'FixedSingle'
        $lvw.BackColor   = $card
        $lvw.ForeColor   = $ink
        $lvw.Font        = $F.base
        $script:txtLog.BorderStyle = 'FixedSingle'
        $script:txtLog.BackColor = $card
        $script:txtLog.ForeColor = $ink
        $script:txtLog.Font = $F.mono

        $btnSwitch.Text = '切换到旧版界面（Windows 原生样式）'
        $form.Text = '麦克风放音工具 · B站MC小游戏（新版）'
    } else {
        # ---- Windows 原生：系统灰底、宋体、立体按钮、3D 边框、纯黑文字 ----
        $panelNew.BackColor = [Drawing.Color]::FromArgb(240, 240, 240)
        $form.BackColor     = [Drawing.Color]::FromArgb(240, 240, 240)
        $form.Font          = $F.base

        foreach ($b in ($plain + $accent)) {
            $b.FlatStyle = 'System'
            $b.BackColor = [Drawing.Color]::FromArgb(240, 240, 240)
            $b.ForeColor = [Drawing.Color]::Black
            $b.Font = $F.base
            $b.UseVisualStyleBackColor = $true
        }
        $btnAdd.Font = $F.bold
        $btnPlay.Font = $F.big

        foreach ($b in $boxes) {
            $b.BackColor = [Drawing.Color]::FromArgb(240, 240, 240)
            $b.ForeColor = [Drawing.Color]::Black
            $b.Font = $F.base
        }
        $grpT.Text = ' 工具栏 '
        $grp.Text  = ' 音频列表 '
        $grpd.Text = ' 设备与播放 '

        foreach ($l in $labels) { $l.Font = $F.base; $l.ForeColor = [Drawing.Color]::Black }
        $lblDefault.Font = $F.bold
        $script:lblMode.Font = $F.bold
        $script:lblTotal.ForeColor = [Drawing.Color]::FromArgb(64, 64, 64)
        $script:lblNow.ForeColor   = [Drawing.Color]::FromArgb(64, 64, 64)
        $script:lblMic.ForeColor   = [Drawing.Color]::FromArgb(64, 64, 64)

        foreach ($h in $hints) { $h.Font = $F.small; $h.ForeColor = [Drawing.Color]::FromArgb(64, 64, 64) }
        $lblLog.Font = $F.base
        $lblLog.ForeColor = [Drawing.Color]::Black
        foreach ($s in $script:seps) { $s.Font = $F.small; $s.ForeColor = [Drawing.Color]::FromArgb(64, 64, 64) }
        foreach ($c in $checks) { $c.Font = $F.base; $c.ForeColor = [Drawing.Color]::Black }

        if ($script:menu -ne $null) {
            $script:menu.Renderer = New-Object Windows.Forms.ToolStripSystemRenderer
            $script:menu.Font = $F.base
            $script:menu.ForeColor = [Drawing.Color]::Black
            foreach ($mi in $script:menu.Items) { $mi.ForeColor = [Drawing.Color]::Black }
        }

        $lvw.BorderStyle = 'Fixed3D'
        $lvw.BackColor   = [Drawing.Color]::White
        $lvw.Font        = $F.base
        $script:txtLog.BorderStyle = 'Fixed3D'
        $script:txtLog.Font = $F.mono

        $btnSwitch.Text = '切换到新版界面（现代样式）'
        $form.Text = '麦克风放音工具 · B站MC小游戏（旧版）'
    }
}
Set-Theme 'new'
if ($script:BootOld) { Set-Theme 'old' }

# ---------- 7) 列表 ----------
function Probe-Duration([string]$path) {
    $a = 'probe' + (Get-Random -Minimum 100 -Maximum 999)
    $r = Open-Mci $path $a
    if ($r.rc -ne 0) { return -1 }
    $len = (Invoke-Mci ('status {0} length' -f $a)).out
    [void](Invoke-Mci ('close {0}' -f $a))
    $n = 0
    if (-not [int]::TryParse([string]$len, [ref]$n)) { return 0 }
    return $n
}

function Add-Files([string[]]$paths) {
    $ok = 0
    foreach ($p in $paths) {
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $name = [IO.Path]::GetFileName($p)
        $ext = [IO.Path]::GetExtension($p).ToLower()
        if ($ext -notin @('.mp3', '.wav', '.wma', '.aif', '.aiff')) {
            Log ("跳过：{0}（{1} 不能直接播，先用「格式转换…」转成 mp3 再加进来）" -f $name, $ext); continue
        }
        $dup = $false
        foreach ($it in $script:Items) { if ($it.Path -ieq $p) { $dup = $true; break } }
        if ($dup) { continue }
        $d = Probe-Duration $p
        if ($d -lt 0) {
            Log ("跳过：{0} —— 系统放不出来（可能实际不是 {1} 格式，或解码器缺失）" -f $name, $ext); continue
        }
        [void]$script:Items.Add(@{ Path = $p; Name = $name; Dur = $d })
        $ok++
    }
    if ($ok -gt 0) { Log ("已添加 {0} 个文件。" -f $ok) }
    Refresh-List
}

function Refresh-List {
    $script:Syncing = $true
    $lv = $script:lvw
    if ($lv -ne $null) {
        $lv.BeginUpdate()
        $lv.Items.Clear()
        foreach ($it in $script:Items) {
            $lvi = New-Object Windows.Forms.ListViewItem([string]$it.Name)
            [void]$lvi.SubItems.Add((Fmt-Time $it.Dur))
            [void]$lvi.SubItems.Add('待播放')
            [void]$lv.Items.Add($lvi)
        }
        $lv.EndUpdate()
        if ($script:SelIdx -ge 0 -and $script:SelIdx -lt $lv.Items.Count) { $lv.Items[$script:SelIdx].Selected = $true }
        if ($script:Playing -and $script:CurIdx -ge 0 -and $script:CurIdx -lt $lv.Items.Count) {
            $lv.Items[$script:CurIdx].SubItems[2].Text = '播放中'
        }
    }
    $script:Syncing = $false
}

function Sel-Index { return $script:SelIdx }

function Set-RowState([int]$i, [string]$s) {
    $lv = $script:lvw
    if ($lv -ne $null -and $i -ge 0 -and $i -lt $lv.Items.Count) { $lv.Items[$i].SubItems[2].Text = $s }
}

function On-ListSel($src) {
    if ($script:Syncing) { return }
    $i = -1
    if ($src.SelectedIndices.Count -gt 0) { $i = $src.SelectedIndices[0] }
    $script:SelIdx = $i
    if ($i -lt 0) { return }
    $script:Syncing = $false
    if ($i -lt $script:Items.Count) { UI-Text 'cur' ('选中：' + $script:Items[$i].Name) $null }
}

# ---------- 8) 操作（两套界面共用的函数） ----------
function Do-Add {
    $dlg = New-Object Windows.Forms.OpenFileDialog
    $dlg.Title = '选择要放进去的录音'
    $dlg.Filter = '音频文件 (*.mp3;*.wav;*.wma)|*.mp3;*.wav;*.wma|所有文件 (*.*)|*.*'
    $dlg.Multiselect = $true
    if ($dlg.ShowDialog($script:form) -eq [Windows.Forms.DialogResult]::OK) { Add-Files $dlg.FileNames }
    $dlg.Dispose()
}

function Do-Del {
    $i = $script:SelIdx
    if ($i -lt 0) { Log '先选中要删除的一条。'; return }
    $nm = $script:Items[$i].Name
    if ($i -eq $script:CurIdx -and $script:Playing) { Stop-Playback }
    $script:Items.RemoveAt($i)
    if ($script:CurIdx -gt $i) { $script:CurIdx = $script:CurIdx - 1 }
    if ($script:SelIdx -ge $script:Items.Count) { $script:SelIdx = $script:Items.Count - 1 }
    Refresh-List
    Log ("已移除：{0}" -f $nm)
}

function Do-Up {
    $i = $script:SelIdx
    if ($i -le 0) { return }
    $t = $script:Items[$i]; $script:Items[$i] = $script:Items[$i - 1]; $script:Items[$i - 1] = $t
    if ($script:CurIdx -eq $i) { $script:CurIdx = $i - 1 }
    elseif ($script:CurIdx -eq ($i - 1)) { $script:CurIdx = $i }
    $script:SelIdx = $i - 1
    Refresh-List
}

function Do-Down {
    $i = $script:SelIdx
    if ($i -lt 0 -or $i -ge ($script:Items.Count - 1)) { return }
    $t = $script:Items[$i]; $script:Items[$i] = $script:Items[$i + 1]; $script:Items[$i + 1] = $t
    if ($script:CurIdx -eq $i) { $script:CurIdx = $i + 1 }
    elseif ($script:CurIdx -eq ($i + 1)) { $script:CurIdx = $i }
    $script:SelIdx = $i + 1
    Refresh-List
}

function Do-Play {
    if ($script:Playing) { Stop-Playback; return }
    $i = $script:SelIdx
    if ($i -lt 0) {
        if ($script:Items.Count -eq 1) { $i = 0 }
        else { Log '先在列表里选中一条音频（也可以双击它）。'; return }
    }
    Play-File $i $true
}

function Do-Stop { Stop-Playback }

function Do-Talk {
    if ($script:Playing) { Stop-Playback }
    if ($script:Mode -ne 'play' -and $script:Dev.defMic -ne $script:Dev.defSm) { Log '本来就在真麦克风上，不用切。'; return }
    Back-To-Mic $true
}

function Do-Prev {
    $i = $script:SelIdx
    if ($i -lt 0) {
        if ($script:Items.Count -eq 1) { $i = 0 }
        else { Log '先选中一条音频。'; return }
    }
    Play-File $i $false
}

function Do-Refresh { Log '重新检测设备…'; Refresh-Devices }

# 一条播完后：顺序播放开着就接下一首，关着就停下
function Next-Or-Stop {
    if ($script:Seq -and ($script:CurIdx + 1) -lt $script:Items.Count -and ($script:CurIdx + 1) -ge 0) {
        $nx = $script:CurIdx + 1
        Log ('顺序播放：接着放 ' + $script:Items[$nx].Name)
        Play-File $nx $true
        return
    }
    if ($script:Seq -and $script:CurIdx -ge 0 -and ($script:CurIdx + 1) -ge $script:Items.Count) {
        Log '列表已经播到最后一条。'
    }
    Log '这段已经播完。'
    Stop-Playback
}

function Do-Seq([bool]$on) {
    $script:Seq = $on
    Save-Cfg
    if ($on) { Log '顺序播放：已开启（播完自动接下一首）。' }
    else { Log '顺序播放：已关闭（只播当前这一条，播完就停）。' }
}

# 暂停 / 继续
function Do-Pause {
    if (-not $script:Playing) { Log '现在没有在播放。'; return }
    if ($script:Paused) {
        $r = Invoke-Mci ('resume ' + $script:Alias)
        if ($r.rc -eq 0) { $script:Paused = $false; Log '继续播放。' }
        else { Log '这个文件不支持暂停续播，只能用「停止」和「放给对方听」重新开始。' }
    } else {
        $r = Invoke-Mci ('pause ' + $script:Alias)
        if ($r.rc -eq 0) { $script:Paused = $true; Log '已暂停。空格键继续。' }
        else { Log '这个文件不支持暂停，只能用「停止」。' }
    }
}

# 拖动进度条定位
function Do-Seek([int]$v) {
    if ($script:Syncing -or -not $script:Playing) { return }
    if ($script:LenMs -le 0) { return }
    $ms = [int]($script:LenMs * $v / 1000)
    [void](Invoke-Mci ('seek {0} to {1}' -f $script:Alias, $ms))
    $script:LastSec = -1
    UI-Text 'now' ('已放 ' + (Fmt-Time $ms)) $null
}

# 快退 / 快进
function Do-Nudge([int]$deltaMs) {
    if (-not $script:Playing) { Log '先播放一条音频再快进/快退。'; return }
    $cur = 0
    [void][int]::TryParse([string](Invoke-Mci ('status {0} position' -f $script:Alias)).out, [ref]$cur)
    $to = $cur + $deltaMs
    if ($to -lt 0) { $to = 0 }
    if ($script:LenMs -gt 0 -and $to -gt $script:LenMs) { $to = $script:LenMs }
    [void](Invoke-Mci ('seek {0} to {1}' -f $script:Alias, $to))
    $script:LastSec = -1
    UI-Text 'now' ('已放 ' + (Fmt-Time $to)) $null
}

# 只转换、不加入列表
function Do-Convert {
    $dlg = New-Object Windows.Forms.OpenFileDialog
    $dlg.Title = '选择要转换成 MP3 的音频（可多选）'
    $dlg.Filter = '音频文件|*.mp3;*.wav;*.wma;*.m4a;*.aac;*.flac;*.aif;*.aiff;*.ogg;*.opus|所有文件 (*.*)|*.*'
    $dlg.Multiselect = $true
    if ($dlg.ShowDialog($script:form) -ne [Windows.Forms.DialogResult]::OK) { $dlg.Dispose(); return }
    $files = $dlg.FileNames
    $dlg.Dispose()

    $fb = New-Object Windows.Forms.FolderBrowserDialog
    $fb.Description = '选择 MP3 保存到哪个文件夹'
    if ($script:LastConvDir -and (Test-Path -LiteralPath $script:LastConvDir)) { $fb.SelectedPath = $script:LastConvDir }
    if ($fb.ShowDialog($script:form) -ne [Windows.Forms.DialogResult]::OK) { return }
    $outDir = $fb.SelectedPath
    $script:LastConvDir = $outDir

    $n = 0
    try {
        $script:form.Cursor = [Windows.Forms.Cursors]::WaitCursor
        foreach ($f in $files) {
            $dst = Get-UniquePath (Join-Path $outDir (([IO.Path]::GetFileNameWithoutExtension($f)) + '.mp3'))
            Log ('转换中：{0}' -f [IO.Path]::GetFileName($f))
            if (Convert-ToMp3 $f $dst) {
                $n++
                Log ('已生成：{0}' -f [IO.Path]::GetFileName($dst))
            } elseif (Test-Path -LiteralPath $dst) {
                try { Remove-Item -LiteralPath $dst -Force } catch { }
            }
        }
    } finally {
        $script:form.Cursor = [Windows.Forms.Cursors]::Default
    }
    Log ('转换结束，成功 {0} 个（这次没有加入播放列表）。' -f $n)
}

# 右键 → 另存为 MP3（转好并加入列表）
function Do-SaveAsMp3 {
    $i = $script:SelIdx
    if ($i -lt 0 -or $i -ge $script:Items.Count) { Log '先在列表里选中一条音频。'; return }
    $it = $script:Items[$i]
    $sfd = New-Object Windows.Forms.SaveFileDialog
    $sfd.Title = '另存为 MP3'
    $sfd.Filter = 'MP3 音频 (*.mp3)|*.mp3'
    $sfd.FileName = [IO.Path]::GetFileNameWithoutExtension($it.Name) + '.mp3'
    if ($script:LastConvDir -and (Test-Path -LiteralPath $script:LastConvDir)) { $sfd.InitialDirectory = $script:LastConvDir }
    if ($sfd.ShowDialog($script:form) -ne [Windows.Forms.DialogResult]::OK) { $sfd.Dispose(); return }
    $dst = $sfd.FileName
    $sfd.Dispose()
    $script:LastConvDir = [IO.Path]::GetDirectoryName($dst)

    $ok = $false
    try {
        $script:form.Cursor = [Windows.Forms.Cursors]::WaitCursor
        Log ('转换为 MP3：{0} → {1}' -f $it.Name, $dst)
        if (Convert-ToMp3 $it.Path $dst) { $ok = $true }
    } finally {
        $script:form.Cursor = [Windows.Forms.Cursors]::Default
    }
    if (-not $ok) {
        try { if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Force } } catch { }
        return
    }
    Log ('已存为 MP3：{0}' -f $dst)
    if ($dst -ine $it.Path) {
        Add-Files @($dst)
        Log '转换后的 MP3 已自动加入播放列表。'
    }
}

# 右键 → 另存为原文件（原样复制到别处）
function Do-SaveAsCopy {
    $i = $script:SelIdx
    if ($i -lt 0 -or $i -ge $script:Items.Count) { Log '先在列表里选中一条音频。'; return }
    $it = $script:Items[$i]
    $ext = [IO.Path]::GetExtension($it.Path)
    $sfd = New-Object Windows.Forms.SaveFileDialog
    $sfd.Title = '另存为（原样复制）'
    $sfd.Filter = ('音频文件 (*{0})|*{0}|所有文件 (*.*)|*.*' -f $ext)
    $sfd.FileName = $it.Name
    if ($script:LastConvDir -and (Test-Path -LiteralPath $script:LastConvDir)) { $sfd.InitialDirectory = $script:LastConvDir }
    if ($sfd.ShowDialog($script:form) -ne [Windows.Forms.DialogResult]::OK) { $sfd.Dispose(); return }
    $dst = $sfd.FileName
    $sfd.Dispose()
    $script:LastConvDir = [IO.Path]::GetDirectoryName($dst)
    try {
        if ($dst -ieq $it.Path) { Log '这就是原文件本身，没有复制。'; return }
        Copy-Item -LiteralPath $it.Path -Destination $dst -Force
        Log ('已另存为：{0}' -f $dst)
    } catch { Log ('另存失败：{0}' -f $_.Exception.Message) }
}

function Do-SaveLog {
    try {
        $d = if ($env:USERPROFILE) { $env:USERPROFILE + '\Desktop' } else { '.' }
        if (-not (Test-Path -LiteralPath $d)) { $d = '.' }
        $f = Join-Path $d ('麦克风放音工具_日志_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.txt')
        [IO.File]::WriteAllText($f, $script:LogBuf.ToString(), (New-Object Text.UTF8Encoding $true))
        Log ("日志已保存到桌面：{0}" -f $f)
        Start-Process explorer.exe -ArgumentList ('/select,"' + $f + '"') | Out-Null
    } catch { Log ("保存日志失败：{0}" -f $_.Exception.Message) }
}

function Do-Volume([int]$v) {
    if ($script:Syncing) { return }
    $script:Vol = $v
    if ($script:Playing) {
        $r = Invoke-Mci ('setaudio {0} volume to {1}' -f $script:Alias, ($v * 10))
        if ($r.rc -ne 0) { Log '这个文件不支持单独调音量，请用「系统音量」调节。' }
    }
}

function Do-Loop([bool]$on) {
    if ($script:Syncing) { return }
    $script:Loop = $on
    Save-Cfg
    if ($script:chkLoop -ne $null -and $script:chkLoop.Checked -ne $on) {
        $script:Syncing = $true
        $script:chkLoop.Checked = $on
        $script:Syncing = $false
    }
}

function Do-Auto([bool]$on) {
    if ($script:Syncing) { return }
    $script:Auto = $on
    Save-Cfg
    if ($script:chkAuto -ne $null -and $script:chkAuto.Checked -ne $on) {
        $script:Syncing = $true
        $script:chkAuto.Checked = $on
        $script:Syncing = $false
    }
}

function Do-Switch {
    # 只换样式，不动任何控件坐标，也不改窗口尺寸
    foreach ($cw in @($script:HelpWin, $script:RecWin, $script:ConvWin)) {
        if ($cw -ne $null -and -not $cw.IsDisposed) { try { $cw.Close() } catch { } }
    }
    if ($script:Layout -eq 'new') {
        Set-Theme 'old'
        Log '已切换到旧版界面：Windows 原生控件样式（布局位置不变）。'
    } else {
        Set-Theme 'new'
        Log '已切换到新版界面：现代平铺样式（布局位置不变）。'
    }
    Update-Status
}

# 挂事件
$btnAdd.Add_Click({ Do-Add })
$btnDel.Add_Click({ Do-Del })
$btnUp.Add_Click({ Do-Up })
$btnDown.Add_Click({ Do-Down })
$btnPlay.Add_Click({ Do-Play })
$btnStop.Add_Click({ Do-Stop })
$btnTalk.Add_Click({ Do-Talk })
$btnPrev.Add_Click({ Do-Prev })
$btnRefresh.Add_Click({ Do-Refresh })
$btnSound.Add_Click({ Show-RecPanel })
$btnVol.Add_Click({ Open-VolumeMixer })
$btnConv2.Add_Click({ Show-ConvWindow })
$btnHelp.Add_Click({ Show-Help })
$btnSaveLog.Add_Click({ Do-SaveLog })
$btnSwitch.Add_Click({ Do-Switch })
$btnConv.Add_Click({ Do-Convert })
$btnBack5.Add_Click({ Do-Nudge -5000 })
$btnFwd5.Add_Click({ Do-Nudge 5000 })
$script:chkSeq.Add_CheckedChanged({ param($s, $e) if (-not $script:Syncing) { Do-Seq ([bool]$s.Checked) } })
$script:chkRemember.Add_CheckedChanged({
    param($s, $e)
    if ($script:Syncing) { return }
    $script:Remember = [bool]$s.Checked
    Set-Cfg 'Remember' ([int]$s.Checked)
    if ($s.Checked) {
        Save-Cfg
        Log '已开启「记住上次设置」：下次启动沿用音量、循环、自动切回、顺序播放这几项。'
    } else {
        Log '已关闭「记住上次设置」：每次启动都是默认值（音频列表本来就不会保存）。'
    }
})
$script:chkStartOld.Add_CheckedChanged({
    param($s, $e)
    if ($script:Syncing) { return }
    $script:BootOld = [bool]$s.Checked
    Set-Cfg 'StartOld' ([int]$s.Checked)
    if ($s.Checked) { Log '已设置：每次启动都用「旧版界面（Windows 原生样式）」。' }
    else { Log '已设置：每次启动都用「新版界面（现代简约样式）」。' }
})
$script:trkSeek.Add_ValueChanged({ param($s, $e) Do-Seek ([int]$s.Value) })

$lvw.Add_SelectedIndexChanged({ param($s, $e) On-ListSel $s })
$lvw.Add_MouseDoubleClick({ param($s, $e) if ($script:SelIdx -ge 0) { Play-File $script:SelIdx $true } })

# 列表右键：先选中光标下的那一行，再弹菜单
$lvw.Add_MouseDown({
    param($s, $e)
    if ($e.Button -eq [Windows.Forms.MouseButtons]::Right) {
        $hit = $s.GetItemAt($e.X, $e.Y)
        if ($hit -ne $null) { $hit.Selected = $true; $script:SelIdx = $hit.Index }
    }
})

$menu = New-Object Windows.Forms.ContextMenuStrip
$menu.ShowImageMargin = $false
$miPlay = New-Object Windows.Forms.ToolStripMenuItem '放给对方听'
$miPrev = New-Object Windows.Forms.ToolStripMenuItem '只在自己这里试听'
$miPause = New-Object Windows.Forms.ToolStripMenuItem '暂停 / 继续（空格）'
$miReplay = New-Object Windows.Forms.ToolStripMenuItem '从头重播'
$miS1   = New-Object Windows.Forms.ToolStripSeparator
$miMp3  = New-Object Windows.Forms.ToolStripMenuItem '另存为 MP3（转换后加入列表）'
$miCopy = New-Object Windows.Forms.ToolStripMenuItem '另存为原文件（复制一份，不进列表）'
$miS2   = New-Object Windows.Forms.ToolStripSeparator
$miUp   = New-Object Windows.Forms.ToolStripMenuItem '上移'
$miDown = New-Object Windows.Forms.ToolStripMenuItem '下移'
$miDel  = New-Object Windows.Forms.ToolStripMenuItem '从列表移除'
$menu.Items.AddRange(@($miPlay, $miPrev, $miPause, $miReplay, $miS1, $miMp3, $miCopy, $miS2, $miUp, $miDown, $miDel))
$miPlay.Add_Click({ Do-Play })
$miPause.Add_Click({ Do-Pause })
$miReplay.Add_Click({
    if ($script:SelIdx -ge 0) { Play-File $script:SelIdx $true }
    elseif ($script:Playing) { [void](Invoke-Mci ('seek {0} to 0' -f $script:Alias)); [void](Invoke-Mci ('play {0}' -f $script:Alias)) }
})
$miPrev.Add_Click({ Do-Prev })
$miMp3.Add_Click({ Do-SaveAsMp3 })
$miCopy.Add_Click({ Do-SaveAsCopy })
$miUp.Add_Click({ Do-Up })
$miDown.Add_Click({ Do-Down })
$miDel.Add_Click({ Do-Del })
$menu.Add_Opening({
    $has = ($script:SelIdx -ge 0 -and $script:SelIdx -lt $script:Items.Count)
    foreach ($mi in @($miPlay, $miPrev, $miMp3, $miCopy, $miUp, $miDown, $miDel)) { $mi.Enabled = $has }
    $miPause.Enabled = [bool]$script:Playing
    $miReplay.Enabled = ($has -or [bool]$script:Playing)
    $miUp.Enabled = ($has -and $script:SelIdx -gt 0)
    $miDown.Enabled = ($has -and $script:SelIdx -lt ($script:Items.Count - 1))
})
$lvw.ContextMenuStrip = $menu
$script:menu = $menu
Set-Theme $script:Layout   # 菜单是这之后才建好的，这里补刷一次样式

$trkVol.Add_ValueChanged({ param($s, $e) Do-Volume ([int]$s.Value) })
$script:chkLoop.Add_CheckedChanged({ param($s, $e) Do-Loop ([bool]$s.Checked) })
$script:chkAuto.Add_CheckedChanged({ param($s, $e) Do-Auto ([bool]$s.Checked) })

$dragEnter = {
    param($s, $e)
    if ($e.Data.GetDataPresent([Windows.Forms.DataFormats]::FileDrop)) { $e.Effect = [Windows.Forms.DragDropEffects]::Copy }
    else { $e.Effect = [Windows.Forms.DragDropEffects]::None }
}
$dragDrop = { param($s, $e) Add-Files @([string[]]$e.Data.GetData([Windows.Forms.DataFormats]::FileDrop)) }
foreach ($c in @($script:form, $script:panelNew, $script:lvw)) {
    $c.Add_DragEnter($dragEnter)
    $c.Add_DragDrop($dragDrop)
}

$script:form.KeyPreview = $true
$script:form.Add_KeyDown({
    if ($_.Control -and $_.Alt -and $_.KeyCode -eq 'D1') { Do-Play; $_.SuppressKeyPress = $true; return }
    if ($_.Control -and $_.Alt -and $_.KeyCode -eq 'D2') { Do-Talk; $_.SuppressKeyPress = $true; return }
    if ($_.KeyCode -eq 'Space' -and -not $_.Control -and -not $_.Alt) { Do-Pause; $_.SuppressKeyPress = $true; return }
    if ($_.KeyCode -eq 'Left' -and $script:Playing) { Do-Nudge -5000; $_.SuppressKeyPress = $true; return }
    if ($_.KeyCode -eq 'Right' -and $script:Playing) { Do-Nudge 5000; $_.SuppressKeyPress = $true; return }
    if ($_.KeyCode -eq 'Escape' -and $script:Playing) { Stop-Playback }
})

# ---------- 9) 定时器 / 热键 / 收尾 ----------
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 150
$timer.Add_Tick({
    $p = [HotkeyState]::Pending
    if ($p -ne 0) {
        [HotkeyState]::Pending = 0
        if ($p -eq 1) { Do-Play } elseif ($p -eq 2) { Do-Talk }
    }
    if ($script:Playing) {
        $m = Get-MciMode
        if ($m -eq 'paused') {
            # 暂停中：什么都不做，等用户继续
        } elseif ($m -eq 'playing') {
            $pos = 0
            [void][int]::TryParse([string](Invoke-Mci ('status {0} position' -f $script:Alias)).out, [ref]$pos)
            $sec = [int]($pos / 1000)
            if ($sec -ne $script:LastSec) {
                $script:LastSec = $sec
                UI-Text 'now' ('已放 ' + (Fmt-Time $pos)) $null
                if ($script:LenMs -gt 0) {
                    $v = [int]([Math]::Round($pos * 1000 / $script:LenMs))
                    if ($v -lt 0) { $v = 0 }
                    if ($v -gt 1000) { $v = 1000 }
                    $script:Syncing = $true
                    try { $script:trkSeek.Value = $v } finally { $script:Syncing = $false }
                }
            }
            if ($script:CurIdx -ge 0 -and $script:CurIdx -ne $script:Marked) {
                Set-RowState $script:CurIdx '播放中'
                $script:Marked = $script:CurIdx
            }
        } elseif ($m -eq 'stopped') {
            if (([Environment]::TickCount - $script:StartTick) -lt 350) { return }
            if ($script:Loop) {
                [void](Invoke-Mci ('seek {0} to start' -f $script:Alias))
                [void](Invoke-Mci ('play {0}' -f $script:Alias))
            } else {
                Next-Or-Stop
            }
        }
    }
})
$timer.Start()

$script:Sink = $null
$script:HkOk = $false
try {
    $h = $script:form.Handle
    $script:Sink = New-Object MicSink
    $script:Sink.AssignHandle($h)
    $r1 = [Native]::RegisterHotKey($h, 1, 0x4003, 0x31)   # Ctrl+Alt+1（MOD_NOREPEAT|CONTROL|ALT）
    $r2 = [Native]::RegisterHotKey($h, 2, 0x4003, 0x32)   # Ctrl+Alt+2
    $script:HkOk = ($r1 -and $r2)
} catch { Log ("热键初始化异常：{0}" -f $_.Exception.Message) }

$script:form.Add_Shown({
    Log '=========================================='
    Log '麦克风放音工具　签名：B站MC小游戏'
    Log '　　　　　　　　　公司：CCB'
    Log '单文件 BAT，不装驱动；设置只存在 HKCU\Software\B站MC小游戏 一个键里。'
    Log ('当前界面：' + $(if ($script:Layout -eq 'old') { '旧版（Windows 原生样式）' } else { '新版（现代简约样式）' }) +
         '；记住上次设置：' + $(if ($script:Remember) { '开' } else { '关' }) + '。')
    Log '=========================================='
    try { Show-Notice } catch { Log ('启动提示没弹出：{0}' -f $_.Exception.Message) }
    if ($script:HkOk) { Log '全局热键可用：Ctrl+Alt+1 播放/停止，Ctrl+Alt+2 切回真麦克风。' }
    else { Log '全局热键没注册上（可能被别的程序占用），只能在窗口里点按钮。' }
    Log '右上「调试栏」底部可在「新版样式 / 旧版 Windows 原生样式」之间切换（位置不变，只换外观）。'
    Log '音频列表：右键可「另存为 MP3」或「另存为原文件」。左栏勾「顺序播放」= 一条接一条；不勾 = 只放当前这一条。'
    Refresh-Devices
    if (-not $script:Dev.defSm) { Log '顶部状态是橙色/红色的话，请先点「使用说明」。' }
})

$script:form.Add_FormClosed({
    try { Save-Cfg } catch { }
    try { $timer.Stop(); $timer.Dispose() } catch { }
    try { if ($script:HkOk) { [void][Native]::UnregisterHotKey($script:form.Handle, 1); [void][Native]::UnregisterHotKey($script:form.Handle, 2) } } catch { }
    try { Close-Mci } catch { }
    try { if ($script:Dev.goodMic) { [void][Native]::SetDefaultCapture($script:Dev.goodMic) } } catch { }
    try { if ($script:Sink) { $script:Sink.ReleaseHandle() } } catch { }
})

try { $Host.UI.RawUI.WindowTitle = 'B站MC小游戏 - 麦克风放音工具' } catch { }

try {
    [Windows.Forms.Application]::Run($script:form)
} catch {
    [Native]::RestoreConsole()
    Write-Host ''
    Write-Host "[运行出错] $($_.Exception.Message)"
    exit 1
}
