# 无头渲染验证（v3 契约）：文件夹筛选 + 图片标记解析 + 单击选中/双击放大
# 用打桩的 Tauri API 渲染真实前端，断言只看 #app 内部
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$dist = Join-Path $root 'sticky-notes\dist'
$py = 'C:\Users\zhuaf\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe'
$edge = @(
  'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
  'C:\Program Files\Microsoft\Edge\Application\msedge.exe'
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $edge) { Write-Host '找不到 msedge.exe'; exit 1 }

$index = @{
  version = 3
  todos = @(
    @{ id = 't1'; title = '顶层待办'; folderId = 'f-work'; status = 'active'; dueAt = $null; order = 0; createdAt = 1; updatedAt = 1 },
    @{ id = 't2'; title = '子级待办'; folderId = 'f-projA'; status = 'pending'; dueAt = $null; order = 1; createdAt = 2; updatedAt = 2 },
    @{ id = 't3'; title = '未分类待办'; folderId = $null; status = 'pending'; dueAt = $null; order = 2; createdAt = 3; updatedAt = 3 }
  )
  notes = @(
    @{ id = 'n1'; title = '带图笔记'; folderId = 'f-doc'; order = 0; createdAt = 9; updatedAt = 9 },
    @{ id = 'n2'; title = '未分类笔记'; folderId = $null; order = 1; createdAt = 5; updatedAt = 5 }
  )
  folders = @(
    @{ id = 'f-work'; name = '工作'; kind = 'todo'; parentId = $null; order = 0; createdAt = 1 },
    @{ id = 'f-projA'; name = '项目A'; kind = 'todo'; parentId = 'f-work'; order = 0; createdAt = 2 },
    @{ id = 'f-life'; name = '生活'; kind = 'todo'; parentId = $null; order = 1; createdAt = 3 },
    @{ id = 'f-doc'; name = '资料'; kind = 'note'; parentId = $null; order = 0; createdAt = 4 }
  )
}
$items = @(
  @{ kind = 'todo'; id = 't1'; content = '<p>顶层正文</p>' },
  @{ kind = 'todo'; id = 't2'; content = '<p>子级正文</p>' },
  @{ kind = 'todo'; id = 't3'; content = '' },
  # 图片以 jotter-img:// 标记存储，前端应换成 joggerimg 协议 URL
  @{ kind = 'note'; id = 'n1'; content = '<p>图片上方</p><img src="jotter-img://abc123.png" alt="t"><p>图片下方</p>' },
  @{ kind = 'note'; id = 'n2'; content = '<p>随手记</p>' }
)
$seedJson = @{ index = $index; items = $items } | ConvertTo-Json -Depth 10 -Compress

$indexHtml = [System.IO.File]::ReadAllText((Join-Path $dist 'index.html'), [System.Text.Encoding]::UTF8)
$js = ([regex]::Match($indexHtml, 'src="([^"]*index-[^"]*\.js)"')).Groups[1].Value
$css = ([regex]::Match($indexHtml, 'href="([^"]*index-[^"]*\.css)"')).Groups[1].Value

function Make-Page($view, $filter, $action) {
  $viewJs = "'" + $view + "'"
  $filterJs = if ($filter -eq 'null') { 'null' } else { "'" + $filter + "'" }
  $page = @"
<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><title>BOOT</title>
<link rel="stylesheet" href="$css">
<script>
window.__SEED__ = $seedJson;
window.__TAURI_INTERNALS__ = {
  invoke: async function (cmd) {
    if (cmd === 'load_store') return { index: JSON.stringify(window.__SEED__.index), items: window.__SEED__.items, migrated: false, warning: '' };
    if (cmd === 'plugin:app|version') return '0.2.0';
    if (cmd === 'data_path') return 'C:/tmp';
    if (cmd === 'data_stats') return { path: 'C:/tmp', index_size: 1, items_size: 1, images_size: 1, item_count: 0, image_count: 0 };
    return null;
  },
  // 与 Tauri 的真实实现保持一致
  convertFileSrc: function (filePath, protocol) {
    var proto = protocol || 'asset';
    return 'http://' + proto + '.localhost/' + encodeURIComponent(filePath);
  },
  transformCallback: function () { return 1; },
  metadata: { currentWindow: { label: 'main' }, currentWebview: { label: 'main', windowLabel: 'main' } }
};
localStorage.setItem('ui.view', JSON.stringify($viewJs));
localStorage.setItem('ui.folderTodo', JSON.stringify($filterJs));
localStorage.setItem('ui.folderNote', JSON.stringify($filterJs));
$(if ($action) { @"
setTimeout(function () {
  var img = document.querySelector('.ProseMirror img');
  if (!img) { document.title = 'NOIMG'; return; }
  var src = img.getAttribute('src') || '';
  var r = img.getBoundingClientRect();
  var opt = { bubbles: true, cancelable: true, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2, button: 0, view: window };
  img.dispatchEvent(new MouseEvent('mousedown', opt));
  img.dispatchEvent(new MouseEvent('mouseup', opt));
  img.dispatchEvent(new MouseEvent('click', Object.assign({ detail: 1 }, opt)));
  setTimeout(function () {
    var sel = document.querySelector('.ProseMirror img.ProseMirror-selectednode');
    img.dispatchEvent(new MouseEvent('click', Object.assign({ detail: 2 }, opt)));
    img.dispatchEvent(new MouseEvent('dblclick', Object.assign({ detail: 2 }, opt)));
    setTimeout(function () {
      var lb = document.querySelector('.img-lightbox');
      document.title = 'SRC=' + (src.indexOf('jotterimg.localhost') >= 0 ? '1' : '0') +
                       ' sel=' + (sel ? '1' : '0') + ' zoom=' + (lb ? '1' : '0');
    }, 200);
  }, 200);
}, 1200);
"@ })
</script></head><body><div id="app"></div>
<script type="module" src="$js"></script></body></html>
"@
  [System.IO.File]::WriteAllText((Join-Path $dist '__v3.html'), $page, (New-Object System.Text.UTF8Encoding($false)))
}

Make-Page 'todo' 'null' ''
$srv = Start-Process -FilePath $py -ArgumentList '-m','http.server','8127','--directory',$dist -PassThru -WindowStyle Hidden
Start-Sleep -Seconds 3
try { $null = Invoke-WebRequest 'http://127.0.0.1:8127/__v3.html' -UseBasicParsing -TimeoutSec 5; Write-Host '静态服务器 OK' }
catch { Write-Host "静态服务器起不来: $($_.Exception.Message)"; Stop-Process -Id $srv.Id -Force; exit 1 }

$script:fail = $false
function Check($cond, $msg) { if ($cond) { Write-Host "  [PASS] $msg" } else { Write-Host "  [FAIL] $msg"; $script:fail = $true } }

function Render($label, $view, $filter, $action, $checks) {
  Make-Page $view $filter $action
  $out = Join-Path $env:TEMP ("v3-" + [guid]::NewGuid().ToString('N') + ".html")
  $profile = Join-Path $env:TEMP ("edge-" + [guid]::NewGuid().ToString('N'))
  & $edge --headless=new --disable-gpu --no-first-run --user-data-dir="$profile" `
      --virtual-time-budget=9000 --dump-dom 'http://127.0.0.1:8127/__v3.html' 2>$null |
      Out-File -FilePath $out -Encoding utf8
  $dom = [System.IO.File]::ReadAllText($out, [System.Text.Encoding]::UTF8)
  $a = $dom.IndexOf('<div id="app"'); $b = $dom.LastIndexOf('</body>')
  $scope = if ($a -ge 0 -and $b -gt $a) { $dom.Substring($a, $b - $a) } else { $dom }
  $title = [regex]::Match($dom, '<title>([^<]*)</title>').Groups[1].Value
  Write-Host "`n=== $label ==="
  if ($title -and $title -ne 'BOOT') { Write-Host "  title=$title" }
  foreach ($c in $checks) {
    $hit = [regex]::IsMatch($scope, $c[1])
    Check ($hit -eq [bool]$c[2]) $c[0]
  }
  if ($action) {
    Check ($title -match 'SRC=1') '正文里的 jotter-img:// 换成了 jotterimg 协议 URL'
    Check ($title -match 'sel=1') '单击图片后出现选中框'
    Check ($title -match 'zoom=1') '双击图片后打开大图预览'
  }
  Remove-Item $out -Force -ErrorAction SilentlyContinue
  Remove-Item $profile -Recurse -Force -ErrorAction SilentlyContinue
}

Render '筛选=工作（聚合子文件夹）' 'todo' 'f-work' '' @(
  @('有「全部」chip', 'chip-name">全部<', $true),
  @('有「未分类」chip', 'chip-name">未分类<', $true),
  @('有「工作」chip', 'chip-name">工作<', $true),
  @('展开子文件夹「项目A」', 'chip-name">项目A<', $true),
  @('显示顶层条目', '顶层待办', $true),
  @('聚合显示子文件夹条目', '子级待办', $true),
  @('不显示未分类条目', '未分类待办', $false)
)

Render '筛选=未分类' 'todo' '__unfiled__' '' @(
  @('显示未分类条目', '未分类待办', $true),
  @('不显示文件夹内条目', '顶层待办', $false)
)

Render '笔记视图 + 图片交互' 'note' 'null' 'image' @(
  @('笔记正文渲染', '图片上方', $true),
  @('列表里两篇笔记都在', '未分类笔记', $true)
)

Stop-Process -Id $srv.Id -Force -ErrorAction SilentlyContinue
Remove-Item (Join-Path $dist '__v3.html') -Force -ErrorAction SilentlyContinue

Write-Host ''
if ($script:fail) { Write-Host '结果：存在失败项'; exit 1 } else { Write-Host '结果：全部通过'; exit 0 }
