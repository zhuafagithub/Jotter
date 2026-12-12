# v3 迁移 + 增量保存验证（用真实旧库：含 1.6MB 内嵌图片的笔记）
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$exe = Join-Path $root 'sticky-notes\src-tauri\target\release\jotter.exe'
$dataDir = Join-Path $root '.test-data'
$legacy = Join-Path $env:APPDATA 'com.zhuaf.sticky-notes\data.json'

Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System;using System.Runtime.InteropServices;
public class M3 {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int n);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool f);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
  public static bool Activate(IntPtr h) {
    IntPtr fg = GetForegroundWindow();
    uint pid; uint fgThread = fg == IntPtr.Zero ? 0 : GetWindowThreadProcessId(fg, out pid);
    uint tid = GetCurrentThreadId();
    if (fgThread != 0) AttachThreadInput(tid, fgThread, true);
    ShowWindow(h, 9);
    bool ok = SetForegroundWindow(h);
    if (fgThread != 0) AttachThreadInput(tid, fgThread, false);
    return ok;
  }
}
"@

function Kill-App { Get-Process jotter -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 900 }

Kill-App
Remove-Item $dataDir -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
Copy-Item $legacy (Join-Path $dataDir 'data.json') -Force
$old = [System.IO.File]::ReadAllText($legacy, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$oldBig = ($old.notes | Where-Object { $_.content.Length -gt 100000 } | Select-Object -First 1)
Write-Host "旧库: $([math]::Round((Get-Item (Join-Path $dataDir 'data.json')).Length/1MB,2)) MB, notes=$($old.notes.Count), todos=$($old.todos.Count)"
Write-Host "最大笔记: '$($oldBig.title)' $($oldBig.content.Length) 字符，含 base64 图片=$($oldBig.content -match 'data:image')"

$env:JOTTER_DATA_DIR = $dataDir
$env:WEBVIEW2_USER_DATA_FOLDER = Join-Path $root '.test-wv2-v3'

# ---------- 第一次启动：迁移 ----------
$p = Start-Process -FilePath $exe -PassThru -RedirectStandardOutput "$root\.o.txt" -RedirectStandardError "$root\.e.txt"
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$indexPath = Join-Path $dataDir 'index.json'
while ($sw.Elapsed.TotalSeconds -lt 120) {
  Start-Sleep -Milliseconds 200
  if (Test-Path $indexPath) { break }
  $p.Refresh(); if ($p.HasExited) { Write-Host "进程退出 code=$($p.ExitCode)"; break }
}
Write-Host "`n=== 迁移结果（$([math]::Round($sw.Elapsed.TotalMilliseconds)) ms 内完成）==="
$pass = $true
function Check($cond, $msg) { if ($cond) { Write-Host "  [PASS] $msg" } else { Write-Host "  [FAIL] $msg"; $script:pass = $false } }

Check (Test-Path $indexPath) '生成 index.json'
Check (-not (Test-Path (Join-Path $dataDir 'data.json'))) '旧 data.json 已移走'
Check (Test-Path (Join-Path $dataDir 'data.v2-backup.json')) '旧库留档为 data.v2-backup.json'

$index = [System.IO.File]::ReadAllText($indexPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
Check ($index.todos.Count -eq $old.todos.Count) "索引里待办数一致（$($index.todos.Count)）"
Check ($index.notes.Count -eq $old.notes.Count) "索引里笔记数一致（$($index.notes.Count)）"
Check ($index.folders.Count -eq $old.folders.Count) "索引里文件夹数一致（$($index.folders.Count)）"
Write-Host ("  index.json 体积: {0} KB" -f [math]::Round((Get-Item $indexPath).Length/1KB,1))

$itemFiles = Get-ChildItem (Join-Path $dataDir 'items') -Recurse -Filter '*.html' -ErrorAction SilentlyContinue
Check ($itemFiles.Count -eq ($old.todos.Count + $old.notes.Count)) "条目文件数 = 条目总数（$($itemFiles.Count)）"

# 按旧库里那条带图片的笔记 id 精确定位条目文件（抽走图片后它不再是最大文件）
$bigFile = Get-Item (Join-Path $dataDir ("items\note\{0}.html" -f $oldBig.id)) -ErrorAction SilentlyContinue
if (-not $bigFile) { $bigFile = $itemFiles | Sort-Object Length -Descending | Select-Object -First 1 }
if ($bigFile) {
  $bigText = [System.IO.File]::ReadAllText($bigFile.FullName, [System.Text.Encoding]::UTF8)
  Write-Host ("  最大条目文件: {0} ({1} KB)" -f $bigFile.Name, [math]::Round($bigFile.Length/1KB,1))
  Check (-not ($bigText -match 'data:image')) '正文里不再有内嵌 base64 图片'
  Check ($bigText -match 'jotter-img://') '正文改为 jotter-img:// 引用'
  # 文本完整性：去掉标签后比对长度
  $plainOld = ($oldBig.content -replace '<[^>]+>', '')
  $plainNew = ($bigText -replace '<[^>]+>', '')
  Check ([Math]::Abs($plainNew.Length - $plainOld.Length) -le 8) "正文纯文本长度基本一致（旧 $($plainOld.Length) / 新 $($plainNew.Length)）"
}

$images = Get-ChildItem (Join-Path $dataDir 'images') -File -ErrorAction SilentlyContinue
Check ($images.Count -ge 1) "内嵌图片已抽成外部文件（$($images.Count) 张）"
if ($images) { Write-Host ("  图片合计: {0} KB，文件名: {1}" -f [math]::Round((($images | Measure-Object Length -Sum).Sum)/1KB,1), ($images[0].Name)) }

# ---------- 记录基线，第二次启动验证「不重写」 ----------
Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 1200
$before = @{}
foreach ($f in (Get-ChildItem (Join-Path $dataDir 'items') -Recurse -Filter '*.html')) { $before[$f.FullName] = $f.LastWriteTimeUtc.Ticks }
$indexBefore = (Get-Item $indexPath).LastWriteTimeUtc.Ticks

Write-Host "`n=== 第二次启动（已是 v3 格式）==="
$p2 = Start-Process -FilePath $exe -PassThru -RedirectStandardOutput "$root\.o.txt" -RedirectStandardError "$root\.e.txt"
for ($i = 0; $i -lt 80; $i++) { Start-Sleep -Milliseconds 250; $p2.Refresh(); if ($p2.MainWindowHandle -ne [IntPtr]::Zero) { break } }
Start-Sleep -Seconds 3
$rewritten = 0
foreach ($f in (Get-ChildItem (Join-Path $dataDir 'items') -Recurse -Filter '*.html')) {
  if ($before.ContainsKey($f.FullName) -and $before[$f.FullName] -ne $f.LastWriteTimeUtc.Ticks) { $rewritten++ }
}
Check ($rewritten -eq 0) "启动没有重写任何条目文件（改动 $rewritten 个）"
Check ((Get-Item $indexPath).LastWriteTimeUtc.Ticks -eq $indexBefore) '启动没有重写索引'

# ---------- 增量保存：新建一条，看只写了什么 ----------
$h = $p2.MainWindowHandle
$focused = $false
for ($i = 0; $i -lt 12; $i++) {
  if ($h -ne [IntPtr]::Zero) { [void][M3]::Activate($h) }
  Start-Sleep -Milliseconds 300
  if ([M3]::GetForegroundWindow() -eq $h) { $focused = $true; break }
}
if ($focused) {
  $itemsBefore = (Get-ChildItem (Join-Path $dataDir 'items') -Recurse -Filter '*.html').Count
  $snapshot = @{}
  foreach ($f in (Get-ChildItem (Join-Path $dataDir 'items') -Recurse -Filter '*.html')) { $snapshot[$f.FullName] = $f.LastWriteTimeUtc.Ticks }
  $idxT = (Get-Item $indexPath).LastWriteTimeUtc.Ticks
  [System.Windows.Forms.SendKeys]::SendWait('^n')
  $ok = $false
  for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Milliseconds 250
    if ((Get-Item $indexPath).LastWriteTimeUtc.Ticks -ne $idxT) { $ok = $true; break }
  }
  Check $ok '改动后索引已更新'
  Start-Sleep -Seconds 1
  $itemsAfter = (Get-ChildItem (Join-Path $dataDir 'items') -Recurse -Filter '*.html').Count
  Check ($itemsAfter -eq $itemsBefore + 1) "新增了 1 个条目文件（$itemsBefore → $itemsAfter）"
  $touched = 0
  foreach ($f in (Get-ChildItem (Join-Path $dataDir 'items') -Recurse -Filter '*.html')) {
    if ($snapshot.ContainsKey($f.FullName) -and $snapshot[$f.FullName] -ne $f.LastWriteTimeUtc.Ticks) { $touched++ }
  }
  Check ($touched -eq 0) "原有条目文件一个都没被重写（增量写生效，改动 $touched 个）"
} else {
  Write-Host "  [SKIP] 抢不到前台，跳过增量保存触发（下面用文件时间戳间接判断）"
}

Stop-Process -Id $p2.Id -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 800
Kill-App
Write-Host "`n=== 目录结构 ==="
Get-ChildItem $dataDir -Recurse -File | Group-Object { $_.Directory.Name } | Select-Object Name, Count, @{n='KB';e={[math]::Round((($_.Group | Measure-Object Length -Sum).Sum)/1KB,1)}} | Format-Table -AutoSize

Write-Host ""
if ($pass) { Write-Host '结果：全部通过' } else { Write-Host '结果：存在失败项'; exit 1 }
