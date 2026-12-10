# 安装 DevEco Studio 到指定目录
# 用法：
#   powershell -ExecutionPolicy Bypass -File .\tools\install-deveco.ps1 -Package "$env:USERPROFILE\Downloads\devecostudio-windows-26.0.0.zip"
#   powershell -ExecutionPolicy Bypass -File .\tools\install-deveco.ps1 -Package "$env:USERPROFILE\Downloads\devecostudio-windows-26.0.0.exe"

param(
  [Parameter(Mandatory = $true)]
  [string]$Package,

  [string]$Dest = $(if ($env:DEVECO_STUDIO_HOME) { $env:DEVECO_STUDIO_HOME } else { 'C:\Program Files\Huawei\DevEco Studio' })
)

$ErrorActionPreference = 'Stop'

function Write-Step([string]$text) {
  Write-Host ""
  Write-Host ">>> $text" -ForegroundColor Cyan
}

if (-not (Test-Path -LiteralPath $Package)) {
  throw "找不到安装包: $Package"
}

$item = Get-Item -LiteralPath $Package
Write-Step "安装包: $($item.FullName)"
Write-Host ("大小: {0:N1} MB" -f ($item.Length / 1MB))

$ext = $item.Extension.ToLowerInvariant()

if ($ext -eq '.zip') {
  Write-Step "解压到临时目录"
  $temp = Join-Path $env:TEMP ("deveco_" + [Guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Force -Path $temp | Out-Null

  try {
    Expand-Archive -LiteralPath $item.FullName -DestinationPath $temp -Force

    # 找到真正包含 bin\ 的那一层（zip 可能带一个顶层目录）
    $root = $temp
    $binDir = Get-ChildItem -Path $temp -Recurse -Directory -Filter 'bin' |
      Where-Object { Test-Path (Join-Path $_.FullName 'devecostudio64.exe') } |
      Select-Object -First 1

    if ($binDir) {
      $root = $binDir.Parent.FullName
    }

    Write-Step "安装到: $Dest"
    if (Test-Path -LiteralPath $Dest) {
      $backup = "$Dest.bak_" + (Get-Date -Format 'yyyyMMddHHmmss')
      Write-Host "目标已存在，先备份到: $backup" -ForegroundColor Yellow
      Move-Item -LiteralPath $Dest -Destination $backup
    }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Dest) | Out-Null
    Move-Item -LiteralPath $root -Destination $Dest

    Write-Step "完成"
    $exe = Join-Path $Dest 'bin\devecostudio64.exe'
    if (Test-Path -LiteralPath $exe) {
      Write-Host "启动器: $exe" -ForegroundColor Green
      Write-Host "建议把 SDK 也放到 D 盘：打开 DevEco 后到 Settings > SDK 修改路径。" -ForegroundColor Yellow
    } else {
      Write-Host "已解压，但没找到 bin\devecostudio64.exe，请检查压缩包结构。" -ForegroundColor Yellow
    }
  }
  finally {
    if (Test-Path -LiteralPath $temp) {
      Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
}
elseif ($ext -eq '.exe') {
  Write-Step "运行图形安装程序"
  Write-Host "DevEco Studio 的 exe 安装器通常没有稳定的静默参数，这里直接启动，请在界面里选择安装目录：" -ForegroundColor Yellow
  Write-Host "  $Dest" -ForegroundColor Green
  Start-Process -FilePath $item.FullName -Wait
}
else {
  throw "不支持的安装包类型: $ext（只支持 .zip / .exe）"
}
