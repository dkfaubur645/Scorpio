# 把 PandaTv 的移动端构建产物同步到鸿蒙工程的 rawfile。
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File .\tools\sync-web.ps1
#   powershell -ExecutionPolicy Bypass -File .\tools\sync-web.ps1 -Source ..\PandaTv\dist-mobile
#   powershell -ExecutionPolicy Bypass -File .\tools\sync-web.ps1 -Ide "C:\Program Files\Huawei\DevEco Studio"
#
# 默认约定 PandaTv 源码与本仓库同级（..\PandaTv），构建产物在 dist-mobile。
param(
    [string]$Source = '',
    [string]$Ide = ''
)

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($Source)) {
    $Source = Join-Path (Split-Path -Parent $root) 'PandaTv\dist-mobile'
}
$src = [IO.Path]::GetFullPath($Source)
$dst = Join-Path $root 'entry\src\main\resources\rawfile\web'

if (-not (Test-Path (Join-Path $src 'index.html'))) {
    throw "找不到 $src\index.html，请先在 PandaTv 里执行 vite build --config vite.mobile.config.ts"
}

if (Test-Path $dst) {
    Remove-Item $dst -Recurse -Force
}
New-Item -ItemType Directory -Force $dst | Out-Null

Copy-Item -Path (Join-Path $src '*') -Destination $dst -Recurse -Force

# 本项目不内置任何片源（失效后维护繁琐）：同步后清空 play-sources.json 的 sources，
# 并把官方内置源备份到 exports/，需要时可通过「导入 JSON 文件」导回来。
$rules = Join-Path $dst 'resources\play-sources.json'
if (Test-Path -LiteralPath $rules) {
    $exports = Join-Path $root 'exports'
    New-Item -ItemType Directory -Force $exports | Out-Null
    $backup = Join-Path $exports 'play-sources.builtin.json'
    if (-not (Test-Path -LiteralPath $backup)) {
        Copy-Item -LiteralPath $rules -Destination $backup -Force
    }
    $empty = @'
{
  "version": 7,
  "verifiedAt": "2026-12-10",
  "maxDropRatio": 0.15,
  "foreignBlockMaxSeconds": 60,
  "sources": []
}
'@
    [IO.File]::WriteAllText($rules, $empty, (New-Object System.Text.UTF8Encoding($false)))
}

$files = Get-ChildItem $dst -Recurse -File
$size = ($files | Measure-Object Length -Sum).Sum
"已同步 {0} 个文件，共 {1:N1} MB -> {2}" -f $files.Count, ($size / 1MB), $dst

# 找 node：-Ide → DEVECO_STUDIO_HOME → 默认安装位置 → PATH
$nodeCandidates = @()
if ($Ide) { $nodeCandidates += (Join-Path $Ide 'tools\node\node.exe') }
if ($env:DEVECO_STUDIO_HOME) { $nodeCandidates += (Join-Path $env:DEVECO_STUDIO_HOME 'tools\node\node.exe') }
$nodeCandidates += 'C:\Program Files\Huawei\DevEco Studio\tools\node\node.exe'
$cmd = Get-Command node.exe -ErrorAction SilentlyContinue
if ($cmd) { $nodeCandidates += $cmd.Source }

$node = $nodeCandidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
if (-not $node) {
    throw '找不到 node.exe。请安装 Node，把 DevEco Studio 加入 PATH，或用 -Ide 指定安装目录。'
}

# 给前端加「线路和源管理 / 导入 JSON / 源管理订阅」补丁。
& $node (Join-Path $PSScriptRoot 'patch-web.cjs') (Join-Path $dst 'assets')
if ($LASTEXITCODE -ne 0) {
    throw 'patch-web.cjs 执行失败'
}
