# 专测真实截图路径：大图 -> canvas 重编码 WebP -> 落盘 -> 协议提供 -> 是否真能显示
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$exe = Join-Path $root 'sticky-notes\src-tauri\target\release\jotter.exe'
$dataDir = Join-Path $root '.test-data'
$shot = Join-Path $root '.webp-check.png'

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type @"
using System;using System.Runtime.InteropServices;
public class WB {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr c);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int n);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint dx, uint dy, uint d, IntPtr e);
  public struct RECT { public int Left, Top, Right, Bottom; }
}
"@
[void][WB]::SetProcessDpiAwarenessContext([IntPtr]::new(-4))

Get-Process jotter -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 700
Remove-Item $dataDir -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path "$dataDir\items\note" | Out-Null
[System.IO.File]::WriteAllText("$dataDir\index.json",
  '{"version":3,"todos":[],"notes":[{"id":"n1","title":"截图测试","folderId":null,"order":0,"createdAt":1,"updatedAt":1}],"folders":[]}',
  (New-Object System.Text.UTF8Encoding($false)))
[System.IO.File]::WriteAllText("$dataDir\items\note\n1.html", '<p>正文</p>', (New-Object System.Text.UTF8Encoding($false)))

# 1400x1000：四周撒噪声（让 PNG 超过 160KB 从而触发 WebP 重编码），中间一大块纯色（便于像素比对）
$bmp = New-Object System.Drawing.Bitmap 1400, 1000
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.Clear([System.Drawing.Color]::White)
$g.FillRectangle((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255,0,255))), 200, 150, 1000, 700)
$g.Dispose()
$rnd = New-Object System.Random 42
for ($i = 0; $i -lt 60000; $i++) {
  $x = $rnd.Next(1400); $y = $rnd.Next(1000)
  if ($x -gt 190 -and $x -lt 1210 -and $y -gt 140 -and $y -lt 860) { continue }
  $bmp.SetPixel($x, $y, [System.Drawing.Color]::FromArgb($rnd.Next(256), $rnd.Next(256), $rnd.Next(256)))
}
$ms = New-Object System.IO.MemoryStream
$bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
Write-Host ("测试图片 PNG 体积: {0} KB（>160KB 会触发 WebP 重编码）" -f [math]::Round($ms.Length/1KB))
$ms.Position = 0
$img = [System.Drawing.Image]::FromStream($ms)
[System.Windows.Forms.Clipboard]::SetImage($img)

$env:JOTTER_DATA_DIR = $dataDir
$env:WEBVIEW2_USER_DATA_FOLDER = Join-Path $root '.test-wv2-webp'
Remove-Item $env:WEBVIEW2_USER_DATA_FOLDER -Recurse -Force -ErrorAction SilentlyContinue
$p = Start-Process -FilePath $exe -PassThru -RedirectStandardOutput "$root\.o.txt" -RedirectStandardError "$root\.e.txt"
for ($i = 0; $i -lt 80; $i++) { Start-Sleep -Milliseconds 250; $p.Refresh(); if ($p.MainWindowHandle -ne [IntPtr]::Zero) { break } }
Start-Sleep -Seconds 3
$h = $p.MainWindowHandle
$r = New-Object WB+RECT
[void][WB]::GetWindowRect($h, [ref]$r)
[void][WB]::ShowWindow($h, 9); [void][WB]::SetForegroundWindow($h)
Start-Sleep -Milliseconds 600
[void][WB]::SetCursorPos($r.Left + 52, $r.Top + 340)
Start-Sleep -Milliseconds 150
[WB]::mouse_event(0x0002,0,0,0,[IntPtr]::Zero); [WB]::mouse_event(0x0004,0,0,0,[IntPtr]::Zero)
Start-Sleep -Milliseconds 1500
[void][WB]::SetCursorPos($r.Left + [int](($r.Right-$r.Left)*0.65), $r.Top + [int](($r.Bottom-$r.Top)*0.45))
Start-Sleep -Milliseconds 150
[WB]::mouse_event(0x0002,0,0,0,[IntPtr]::Zero); [WB]::mouse_event(0x0004,0,0,0,[IntPtr]::Zero)
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('^v')
Start-Sleep -Seconds 6

Write-Host "`n=== 落盘结果 ==="
$images = Get-ChildItem (Join-Path $dataDir 'images') -File -ErrorAction SilentlyContinue
$images | Select-Object Name, Length | Format-Table -AutoSize
foreach ($f in $images) {
  $head = [System.IO.File]::ReadAllBytes($f.FullName)[0..15]
  $sig = ($head | ForEach-Object { [char]$_ }) -join ''
  $isWebp = ($head[0] -eq 0x52 -and $head[1] -eq 0x49 -and $head[8] -eq 0x57 -and $head[9] -eq 0x45)
  $isPng = ($head[0] -eq 0x89 -and $head[1] -eq 0x50)
  Write-Host ("  {0}: {1} 字节, WebP魔数={2}, PNG魔数={3}, 头={4}" -f $f.Name, $f.Length, $isWebp, $isPng, ($sig -replace '[^\x20-\x7E]','.'))
}
$item = Join-Path $dataDir 'items\note\n1.html'
$content = [System.IO.File]::ReadAllText($item, [System.Text.Encoding]::UTF8)
Write-Host ("正文: {0}" -f $content)

# 截图并统计蓝色像素（WebP 有损，容差放大）
$w = $r.Right - $r.Left; $hh = $r.Bottom - $r.Top
$bmp2 = New-Object System.Drawing.Bitmap $w, $hh
$g2 = [System.Drawing.Graphics]::FromImage($bmp2)
$g2.CopyFromScreen($r.Left, $r.Top, 0, 0, $bmp2.Size)
$g2.Dispose()
$bmp2.Save($shot, [System.Drawing.Imaging.ImageFormat]::Png)
$count = 0
for ($y = 0; $y -lt $hh; $y += 3) {
  for ($x = 0; $x -lt $w; $x += 3) {
    $c = $bmp2.GetPixel($x, $y)
    if ($c.R -gt 200 -and $c.G -lt 70 -and $c.B -gt 200) { $count++ }
  }
}
$bmp2.Dispose()
Write-Host ("`n截图里命中蓝色像素: {0}（每 9 像素取 1）" -f $count)
Write-Host ("截图: {0}" -f $shot)
Write-Host "=== stderr ==="
Get-Content "$root\.e.txt" -ErrorAction SilentlyContinue | Select-Object -First 8 | Out-String
Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
if ($count -gt 200) { Write-Host '结果：图片正常显示'; exit 0 } else { Write-Host '结果：没看到图片（破图）'; exit 1 }
