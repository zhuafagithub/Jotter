# 界面截图检查：把窗口摆到 (0,0)，按固定坐标切换页签/设置/主题并截图
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$home2 = Split-Path -Parent $root
$exe = Join-Path $root 'src-tauri\target\debug\jotter.exe'
$dataDir = Join-Path $home2 '.test-data'
$shotDir = Join-Path $home2 '.test-shots'
New-Item -ItemType Directory -Force -Path $shotDir | Out-Null

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class Win2 {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr ctx);
  [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr h, int x, int y, int w, int hh, bool repaint);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool f);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint dx, uint dy, uint d, IntPtr e);
  public static void Activate(IntPtr h) {
    IntPtr fg = GetForegroundWindow();
    uint pid;
    uint fgThread = fg == IntPtr.Zero ? 0 : GetWindowThreadProcessId(fg, out pid);
    uint tid = GetCurrentThreadId();
    if (fgThread != 0) AttachThreadInput(tid, fgThread, true);
    SetForegroundWindow(h);
    if (fgThread != 0) AttachThreadInput(tid, fgThread, false);
  }
}
"@

# 本进程按物理像素取坐标/截图，避免 125% 缩放导致点击与截图错位
[void][Win2]::SetProcessDpiAwarenessContext([IntPtr]::new(-4))

function ClickAt($x, $y) {
  # 每次点击前重新抢前台，桌面环境里别的窗口随时会把焦点拿走
  for ($i = 0; $i -lt 8; $i++) {
    [Win2]::Activate($script:h)
    Start-Sleep -Milliseconds 250
    if ([Win2]::GetForegroundWindow() -eq $script:h) { break }
  }
  if ([Win2]::GetForegroundWindow() -ne $script:h) { Write-Host "  warn: 抢不到前台，跳过点击 $x,$y"; return $false }
  [void][Win2]::SetCursorPos($x, $y)
  Start-Sleep -Milliseconds 150
  [Win2]::mouse_event(0x0002, 0, 0, 0, [IntPtr]::Zero)
  [Win2]::mouse_event(0x0004, 0, 0, 0, [IntPtr]::Zero)
  Start-Sleep -Milliseconds 1000
  return $true
}

$env:JOTTER_DATA_DIR = $dataDir
$env:WEBVIEW2_USER_DATA_FOLDER = Join-Path $home2 ('.test-wv2-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$proc = Start-Process -FilePath $exe -PassThru
for ($i = 0; $i -lt 40; $i++) {
  Start-Sleep -Milliseconds 500
  $proc.Refresh()
  if ($proc.HasExited) { Write-Host "app exited $($proc.ExitCode)"; exit 1 }
  if ($proc.MainWindowHandle -ne [IntPtr]::Zero) { break }
}
Start-Sleep -Seconds 4
$h = $proc.MainWindowHandle; $script:h = $h
$vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
$winW = [Math]::Min(1120, $vs.Width - 8)
$winH = [Math]::Min(740, $vs.Height - 8)
[void][Win2]::MoveWindow($h, 0, 0, $winW, $winH, $true)
[Win2]::Activate($h)
Start-Sleep -Seconds 2

function Shot($name) {
  # 窗口已贴到 (0,0)，按屏幕坐标截取整窗
  $bmp = New-Object System.Drawing.Bitmap $winW, $winH
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen(0, 0, 0, 0, $bmp.Size)
  $bmp.Save((Join-Path $shotDir "$name.png"), [System.Drawing.Imaging.ImageFormat]::Png)
  $g.Dispose(); $bmp.Dispose()
  Write-Host "shot: $name (${winW}x${winH})"
}

Shot 'ui-todo'
ClickAt 52 340          # 笔记页签
Shot 'ui-note'
ClickAt 52 604 # 设置
Shot 'ui-settings'
ClickAt 600 400         # 点别处关闭设置面板
ClickAt 52 690 # 切换深色
Shot 'ui-dark'

Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
