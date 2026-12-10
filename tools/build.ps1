# Build the HAP with a locally installed DevEco Studio toolchain.
#
# 流程：hvigor 编译出未签名 HAP → 如果 signing/ 里有本地调试签名材料，
#       就用 hap-sign-tool 签出 entry-default-signed.hap → 可选安装到设备。
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File .\tools\build.ps1
#   powershell -ExecutionPolicy Bypass -File .\tools\build.ps1 -Install
#   powershell -ExecutionPolicy Bypass -File .\tools\build.ps1 -Mode release
#   powershell -ExecutionPolicy Bypass -File .\tools\build.ps1 -NoSign
#
# 首次使用前先生成本地签名材料（模拟器 / 开发者模式）：
#   powershell -ExecutionPolicy Bypass -File .\tools\gen-debug-signing.ps1
#
# The IDE path can be overridden with -Ide "D:\path\to\DevEco Studio".

param(
  [ValidateSet('debug', 'release')]
  [string]$Mode = 'debug',

  [switch]$Install,

  [switch]$Reinstall,

  [switch]$NoSign,

  [string]$Ide = $(if ($env:DEVECO_STUDIO_HOME) { $env:DEVECO_STUDIO_HOME } else { 'C:\Program Files\Huawei\DevEco Studio' })
)

$ErrorActionPreference = 'Stop'

$sdk = Join-Path $Ide 'sdk'
$node = Join-Path $Ide 'tools\node'
$jbr = Join-Path $Ide 'jbr'
$hvigor = Join-Path $Ide 'tools\hvigor\bin\hvigorw.bat'
$java = Join-Path $jbr 'bin\java.exe'
$signTool = Join-Path $sdk 'default\openharmony\toolchains\lib\hap-sign-tool.jar'

foreach ($p in @($sdk, $node, $jbr, $hvigor)) {
  if (-not (Test-Path -LiteralPath $p)) {
    throw "Not found: $p (use -Ide to point at the DevEco Studio folder)"
  }
}

# SDK / JDK 都用 IDE 自带的；hvigor 缓存默认放用户目录，可用 HVIGOR_USER_HOME 覆盖。
$env:DEVECO_SDK_HOME = $sdk
$env:JAVA_HOME = $jbr
if (-not $env:HVIGOR_USER_HOME) { $env:HVIGOR_USER_HOME = Join-Path $env:USERPROFILE '.hvigor' }
$env:Path = "$jbr\bin;$node;$env:Path"

$root = Split-Path -Parent $PSScriptRoot

# 本地调试签名（OpenHarmony 证书链 + debug profile）。
$signDir = Join-Path $root 'signing'
$keyStore = Join-Path $signDir 'tvshell-debug.p12'
$appCert = Join-Path $signDir 'tvshell-debug.cer'
$profile = Join-Path $signDir 'tvshell-debug.p7b'

# 第一次构建时自动生成本地签名材料（同时写好 .sign/sign-config.json5，供 DevEco Run 使用）。
if (-not $NoSign -and -not (Test-Path -LiteralPath $profile)) {
  Write-Host ''
  Write-Host 'No local signing material, generating ...' -ForegroundColor Cyan
  & powershell -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'gen-debug-signing.ps1') -Ide $Ide
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $profile)) {
    throw 'Failed to generate signing material. Run tools/gen-debug-signing.ps1 manually.'
  }
}

Push-Location $root
try {
  & $hvigor assembleHap --mode module -p product=default -p "buildMode=$Mode" --no-daemon
  if ($LASTEXITCODE -ne 0) {
    throw "hvigor failed with exit code $LASTEXITCODE"
  }
}
finally {
  Pop-Location
}

$outDir = Join-Path $root 'entry\build\default\outputs\default'
$unsigned = Join-Path $outDir 'entry-default-unsigned.hap'
$signed = Join-Path $outDir 'entry-default-signed.hap'

if (-not (Test-Path -LiteralPath $unsigned)) {
  throw "HAP not found: $unsigned"
}

if (-not $NoSign -and (Test-Path -LiteralPath $keyStore) -and (Test-Path -LiteralPath $appCert) -and (Test-Path -LiteralPath $profile)) {
  # 如果 hvigor 已经用 DevEco 的签名配置产出过 signed HAP（比 unsigned 新），就不再重复签名。
  $hvigorSigned = (Test-Path -LiteralPath $signed) -and
    ((Get-Item -LiteralPath $signed).LastWriteTime -ge (Get-Item -LiteralPath $unsigned).LastWriteTime)
  if ($hvigorSigned) {
    Write-Host ''
    Write-Host 'hvigor 已产出签名 HAP，跳过本地签名。' -ForegroundColor Cyan
  }
  else {
    if (Test-Path -LiteralPath $signed) {
      Remove-Item -LiteralPath $signed -Force
    }
    Write-Host ''
    Write-Host 'Signing HAP with signing/tvshell-debug.* ...' -ForegroundColor Cyan
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & $java -jar $signTool sign-app -mode localSign -keyAlias 'debugKey' -keyPwd 'tvshell123' `
      -appCertFile $appCert -profileFile $profile -inFile $unsigned -outFile $signed `
      -signAlg SHA256withECDSA -keystoreFile $keyStore -keystorePwd 'tvshell123' 2>&1 | Out-Null
    $signExit = $LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($signExit -ne 0 -or -not (Test-Path -LiteralPath $signed)) {
      Write-Warning "Signing failed (exit $signExit); only the unsigned HAP is available."
    }
  }
}
elseif (-not $NoSign) {
  Write-Host ''
  Write-Warning 'No local signing material. Run tools/gen-debug-signing.ps1 to create it.'
}

Write-Host ''
Write-Host "HAP: $unsigned" -ForegroundColor Green
if (Test-Path -LiteralPath $signed) {
  Write-Host "Signed HAP: $signed" -ForegroundColor Green
}

if ($Install) {
  $hdc = Join-Path $sdk 'default\openharmony\toolchains\hdc.exe'
  if (-not (Test-Path -LiteralPath $hdc)) {
    throw "hdc not found: $hdc"
  }

  if (Test-Path -LiteralPath $signed) {
    $target = $signed
  }
  else {
    $target = $unsigned
    Write-Warning 'Only an unsigned HAP exists; it cannot be installed on a device.'
  }

  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'

  if ($Reinstall) {
    Write-Host 'Uninstalling com.tvshell.app (app data will be removed) ...' -ForegroundColor Yellow
    & $hdc uninstall com.tvshell.app 2>&1 | ForEach-Object { Write-Host $_ }
  }

  $result = & $hdc install -r $target 2>&1
  $installExit = $LASTEXITCODE
  $ErrorActionPreference = $prev
  $result | ForEach-Object { Write-Host $_ }

  if ($installExit -ne 0 -or (($result -join ' ') -match 'failed')) {
    if (($result -join ' ') -match '9568332') {
      Write-Warning '签名信息与已安装版本不一致（DevEco 的签名和 signing/ 里的不是同一份）。'
      Write-Warning '二选一：'
      Write-Warning '  1) 继续用本脚本：加 -Reinstall 卸载后重装（会清空 App 数据）。'
      Write-Warning '  2) 让 DevEco 也用 signing/ 的证书：Project Structure > Signing Configs 手动选择这些文件。'
    }
    throw 'hdc install failed.'
  }
}

exit 0
