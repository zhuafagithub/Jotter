# 回归：写盘会话不能被交错（保存 vs 粘贴图片落盘）
# 桩里给 write_append 加延迟，制造「保存还在写」的窗口，然后在窗口内粘图片
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$dist = Join-Path $root 'sticky-notes\dist'
$py = 'C:\Users\zhuaf\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe'
$edge = @(
  'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
  'C:\Program Files\Microsoft\Edge\Application\msedge.exe'
) | Where-Object { Test-Path $_ } | Select-Object -First 1

$index = @{ version = 3; todos = @(); notes = @(@{ id = 'n1'; title = '竞态测试'; folderId = $null; order = 0; createdAt = 1; updatedAt = 1 }); folders = @() }
$items = @(@{ kind = 'note'; id = 'n1'; content = '<p>正文</p>' })
$seedJson = @{ index = $index; items = $items } | ConvertTo-Json -Depth 10 -Compress

$indexHtml = [System.IO.File]::ReadAllText((Join-Path $dist 'index.html'), [System.Text.Encoding]::UTF8)
$js = ([regex]::Match($indexHtml, 'src="([^"]*index-[^"]*\.js)"')).Groups[1].Value
$css = ([regex]::Match($indexHtml, 'href="([^"]*index-[^"]*\.css)"')).Groups[1].Value

$page = @"
<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><title>BOOT</title>
<link rel="stylesheet" href="$css">
<script>
window.__SEED__ = $seedJson;
window.__LOG__ = [];
window.__LASTTARGET__ = '';
window.__ERR__ = [];
window.addEventListener('unhandledrejection', function (e) { window.__ERR__.push(String(e.reason && e.reason.message || e.reason)); });
function sleep(ms) { return new Promise(function (r) { setTimeout(r, ms); }); }
window.__TAURI_INTERNALS__ = {
  invoke: async function (cmd, args) {
    if (cmd === 'write_begin') { window.__LASTTARGET__ = args.target; window.__LOG__.push('B:' + args.target); return null; }
    if (cmd === 'write_append') { await sleep(120); window.__LOG__.push('A'); return null; }
    if (cmd === 'write_commit') {
      var t = window.__LASTTARGET__; window.__LOG__.push('C:' + t);
      return t.indexOf('image:') === 0 ? 'hash9.png' : '';
    }
    if (cmd === 'write_abort') { window.__LOG__.push('ABORT'); return null; }
    if (cmd === 'load_store') return { index: JSON.stringify(window.__SEED__.index), items: window.__SEED__.items, migrated: false, warning: '' };
    if (cmd === 'plugin:app|version') return '0.2.0';
    if (cmd === 'data_path') return 'C:/tmp';
    return null;
  },
  convertFileSrc: function (p, protocol) { return 'http://' + (protocol || 'asset') + '.localhost/' + encodeURIComponent(p); },
  transformCallback: function () { return 1; },
  metadata: { currentWindow: { label: 'main' }, currentWebview: { label: 'main', windowLabel: 'main' } }
};
localStorage.setItem('ui.view', JSON.stringify('note'));
localStorage.setItem('ui.folderNote', 'null');

function makePng(cb) {
  var c = document.createElement('canvas');
  c.width = 120; c.height = 90;
  var g = c.getContext('2d');
  g.fillStyle = '#5B8DEF'; g.fillRect(0, 0, 120, 90);
  c.toBlob(function (b) { cb(b); }, 'image/png');
}

setTimeout(function () {
  var pm = document.querySelector('.ProseMirror');
  if (!pm) { document.title = 'NOPM'; return; }
  pm.focus();
  // 1) 粘一段文字：触发一次「保存」（append 每块 120ms，会持续一段时间）
  var dt1 = new DataTransfer();
  dt1.setData('text/plain', 'hello');
  pm.dispatchEvent(new ClipboardEvent('paste', { clipboardData: dt1, bubbles: true, cancelable: true }));
  // 2) 保存仍在进行时（600ms 防抖 + 写盘），插入图片
  setTimeout(function () {
    makePng(function (blob) {
      var file = new File([blob], 'shot.png', { type: 'image/png' });
      var dt2 = new DataTransfer();
      dt2.items.add(file);
      pm.dispatchEvent(new ClipboardEvent('paste', { clipboardData: dt2, bubbles: true, cancelable: true }));
      setTimeout(function () {
        var log = window.__LOG__;
        // 校验序列：每个 B: 之后到下一个 B: 之前，必须恰好有一个 C: 且没有 ABORT
        var breaks = 0, aborts = 0, sessions = 0;
        var open = false, closed = false;
        for (var i = 0; i < log.length; i++) {
          var e = log[i];
          if (e.indexOf('B:') === 0) {
            if (open && !closed) breaks++;
            sessions++; open = true; closed = false;
          } else if (e.indexOf('C:') === 0) {
            if (closed) breaks++;
            closed = true;
          } else if (e === 'ABORT') { aborts++; closed = true; }
        }
        if (open && !closed) breaks++;
        var d = document.createElement('div');
        d.id = 'probe';
        d.textContent = 'SESSIONS=' + sessions + ' INTERLEAVED=' + breaks + ' ABORTS=' + aborts +
                        ' IMG=' + document.querySelectorAll('.ProseMirror img').length +
                        ' ERR=' + window.__ERR__.join(';') +
                        ' LOG=' + log.join(',');
        document.body.appendChild(d);
        document.title = 'DONE';
      }, 4000);
    });
  }, 900);
}, 1500);
</script></head><body><div id="app"></div>
<script type="module" src="$js"></script></body></html>
"@
[System.IO.File]::WriteAllText((Join-Path $dist '__race.html'), $page, (New-Object System.Text.UTF8Encoding($false)))

$srv = Start-Process -FilePath $py -ArgumentList '-m','http.server','8129','--directory',$dist -PassThru -WindowStyle Hidden
Start-Sleep -Seconds 3
$out = Join-Path $env:TEMP ("race-" + [guid]::NewGuid().ToString('N') + ".html")
$profile = Join-Path $env:TEMP ("edge-" + [guid]::NewGuid().ToString('N'))
& $edge --headless=new --disable-gpu --no-first-run --user-data-dir="$profile" `
    --virtual-time-budget=30000 --dump-dom 'http://127.0.0.1:8129/__race.html' 2>$null |
    Out-File -FilePath $out -Encoding utf8
$dom = [System.IO.File]::ReadAllText($out, [System.Text.Encoding]::UTF8)
Stop-Process -Id $srv.Id -Force -ErrorAction SilentlyContinue
Remove-Item (Join-Path $dist '__race.html') -Force -ErrorAction SilentlyContinue
Remove-Item $out, $profile -Recurse -Force -ErrorAction SilentlyContinue

$title = [regex]::Match($dom, '<title>([^<]*)</title>').Groups[1].Value
$probe = [regex]::Match($dom, 'id="probe"[^>]*>(.*?)</div>', 'Singleline').Groups[1].Value
Write-Host "title=$title"
if (-not $probe) { Write-Host '没有 probe 输出'; exit 1 }
$kv = @{}
foreach ($part in ($probe -split ' ')) { if ($part -match '^([A-Z]+)=(.*)$') { $kv[$Matches[1]] = $Matches[2] } }
Write-Host ("会话数={0} 交错={1} 中断={2} 图片={3}" -f $kv['SESSIONS'], $kv['INTERLEAVED'], $kv['ABORTS'], $kv['IMG'])
Write-Host ("错误: " + $kv['ERR'])
Write-Host ("调用序列: " + $kv['LOG'])

$fail = $false
function Check($c, $m) { if ($c) { Write-Host "  [PASS] $m" } else { Write-Host "  [FAIL] $m"; $script:fail = $true } }
Check ($kv['INTERLEAVED'] -eq '0') '所有写盘会话都串行（没有互相插队）'
Check ($kv['ABORTS'] -eq '0') '没有写入被中断'
Check ([int]$kv['IMG'] -ge 1) '图片确实插进了编辑器'
Check (-not $kv['ERR']) '没有未捕获的异常'
if ($fail) { exit 1 } else { Write-Host '结果：全部通过'; exit 0 }
