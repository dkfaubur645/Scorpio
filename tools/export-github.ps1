# 导出可直接上传 GitHub 的干净副本。
#
# 为什么要导出：本地工作目录里有签名私钥、构建产物，以及 PandaTv 前端产物
# （dist-mobile 含 AGPL-3.0 弹幕组件）。这些都不应进入公开仓库。
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File .\tools\export-github.ps1
#   powershell -ExecutionPolicy Bypass -File .\tools\export-github.ps1 -Dest ..\Scorpio -Force
#
# 导出后把 Dest 目录里的内容上传即可（详见 README「来源、许可与免责声明」）。

[CmdletBinding()]
param(
  [string]$Dest = (Join-Path (Split-Path $PSScriptRoot -Parent) '..\Scorpio'),
  [switch]$Force
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$Dest = [IO.Path]::GetFullPath($Dest)

if (Test-Path $Dest) {
  if (-not $Force) {
    throw "$Dest 已存在。确认要重建请加 -Force。"
  }
  # 目标目录如果已经是 git 仓库（基准目录），保留 .git，避免 -Force 把提交历史删掉。
  if (Test-Path (Join-Path $Dest '.git')) {
    Get-ChildItem -LiteralPath $Dest -Force | Where-Object { $_.Name -ne '.git' } |
      Remove-Item -Recurse -Force
  } else {
    Remove-Item -LiteralPath $Dest -Recurse -Force
  }
}
New-Item -ItemType Directory -Path $Dest -Force | Out-Null

# 目录按「任意层级同名」或「相对路径」跳过。
$skipDirNames = @('.git', '.idea', '.hvigor', '.cache', '.preview', '.sign', 'signing', 'node_modules', 'oh_modules', 'build', '.test')
$skipDirPaths = @(
  'entry\src\main\resources\rawfile\web'
)
# 相对路径（相对仓库根）跳过的文件。
$skipFiles = @(
  'exports\play-sources.builtin.json',
  'exports\branding\logo-mark.svg'
)
$skipFilePatterns = @('*.hap', '*.app', '*.hsp', '*.log', '*.p12', '*.cer', '*.p7b')

$script:copied = 0
$script:bytes = 0

function Copy-Clean([string]$rel) {
  $src = if ($rel) { Join-Path $root $rel } else { $root }
  foreach ($item in Get-ChildItem -LiteralPath $src -Force) {
    $childRel = if ($rel) { Join-Path $rel $item.Name } else { $item.Name }

    if ($item.PSIsContainer) {
      if ($skipDirNames -contains $item.Name) { continue }
      if ($skipDirPaths -contains $childRel) { continue }
      Copy-Clean $childRel
      continue
    }

    if ($skipFiles -contains $childRel) { continue }
    $name = $item.Name
    if ($skipFilePatterns | Where-Object { $name -like $_ }) {
      Write-Host "  跳过 $childRel"
      continue
    }

    $target = Join-Path $Dest $childRel
    $parent = Split-Path $target -Parent
    if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    Copy-Item -LiteralPath $item.FullName -Destination $target -Force
    $script:copied++
    $script:bytes += $item.Length
  }
}

Copy-Clean ''

# ── 自检 ────────────────────────────────────────────────────────────
$problems = @()
foreach ($p in @(
  'entry\src\main\resources\rawfile\web',
  'signing', '.sign', '.idea', '.hvigor'
)) {
  if (Test-Path (Join-Path $Dest $p)) { $problems += "不该导出：$p" }
}
foreach ($pattern in @('*.p12', '*.p7b', '*.hap')) {
  $hit = Get-ChildItem -LiteralPath $Dest -Recurse -File -Filter $pattern -ErrorAction SilentlyContinue
  if ($hit) { $problems += "不该导出：$($hit[0].FullName)" }
}

# 私钥 / 设备号等明显泄漏（只做提示，不阻断）。
$leaks = Get-ChildItem -LiteralPath $Dest -Recurse -File -Include *.ets, *.ts, *.cjs, *.ps1, *.md, *.json5, *.json |
  Select-String -Pattern 'BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY|7XCYD[0-9A-Z]+' -ErrorAction SilentlyContinue

Write-Host ''
Write-Host "导出完成：$Dest"
Write-Host ("文件 {0} 个，共 {1:N1} MB" -f $script:copied, ($script:bytes / 1MB))
if ($problems.Count -gt 0) {
  Write-Host '自检失败：' -ForegroundColor Red
  $problems | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
  exit 1
}
if ($leaks) {
  Write-Host '可疑内容（请确认）：' -ForegroundColor Yellow
  $leaks | ForEach-Object { Write-Host "  - $($_.Path):$($_.LineNumber)" -ForegroundColor Yellow }
}
Write-Host '自检通过：无签名材料 / 前端产物 / 安装包。' -ForegroundColor Green
