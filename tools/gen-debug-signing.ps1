# 生成本地调试签名材料（OpenHarmony 调试证书链 + debug profile + p7b）。
#
# 产物（默认放在仓库的 signing/ 目录）：
#   tvshell-debug.p12   应用私钥
#   tvshell-debug.cer   应用证书链（leaf -> OpenHarmony Application CA -> Root CA）
#   tvshell-debug.p7b   已签名的 debug profile（bundle-name 取自 AppScope/app.json5）
#   root.pem / appca.pem 从 SDK 的 OpenHarmony.p12 导出的 CA 证书
#
# 注意：这是 OpenHarmony 社区调试签名，主要供模拟器 / 开发者模式使用。
# 鸿蒙真机一般只信任华为签发的 profile，请在 DevEco Studio 里用「自动生成签名」。
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File .\tools\gen-debug-signing.ps1
#   powershell -ExecutionPolicy Bypass -File .\tools\gen-debug-signing.ps1 -Udid 1234...
param(
  [string]$Ide = $(if ($env:DEVECO_STUDIO_HOME) { $env:DEVECO_STUDIO_HOME } else { 'C:\Program Files\Huawei\DevEco Studio' }),
  [string]$OutDir = '',
  # 仅本地调试用的临时口令；不是发布签名，也不会随仓库分发。
  [string]$KeyPwd = 'tvshell123',
  [string]$Udid = '',

  [switch]$Force
)

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = Join-Path $root 'signing' }
$lib = Join-Path $Ide 'sdk\default\openharmony\toolchains\lib'
$java = Join-Path $Ide 'jbr\bin\java.exe'
$keytool = Join-Path $Ide 'jbr\bin\keytool.exe'
$jar = Join-Path $lib 'hap-sign-tool.jar'
$ohP12 = Join-Path $lib 'OpenHarmony.p12'
$profileCert = Join-Path $lib 'OpenHarmonyProfileDebug.pem'
$template = Join-Path $lib 'UnsgnedDebugProfileTemplate.json'

foreach ($p in @($java, $keytool, $jar, $ohP12, $profileCert, $template)) {
  if (-not (Test-Path -LiteralPath $p)) { throw "Not found: $p (use -Ide to point at the DevEco Studio folder)" }
}

New-Item -ItemType Directory -Force $OutDir | Out-Null
$rootPem = Join-Path $OutDir 'root.cer'
$caPem = Join-Path $OutDir 'appca.cer'
$appP12 = Join-Path $OutDir 'tvshell-debug.p12'
$appCer = Join-Path $OutDir 'tvshell-debug.cer'
$profileJson = Join-Path $OutDir 'tvshell-debug-profile.json'
$profileP7b = Join-Path $OutDir 'tvshell-debug.p7b'

$node = Join-Path $Ide 'tools\node\node.exe'
$configScript = Join-Path $PSScriptRoot 'gen-signing-config.cjs'

$reuse = (-not $Force) -and (Test-Path -LiteralPath $appP12) -and
  (Test-Path -LiteralPath $appCer) -and (Test-Path -LiteralPath $profileP7b)
if ($reuse) {
  Write-Host "复用已存在的签名材料: $OutDir（需要重新生成请加 -Force）"
}
else {

if (Test-Path -LiteralPath $appP12) { Remove-Item -LiteralPath $appP12 -Force }

Write-Host '1/5 导出 OpenHarmony CA 证书...'
cmd /c "`"$keytool`" -exportcert -rfc -alias `"openharmony application root ca`" -keystore `"$ohP12`" -storetype PKCS12 -storepass 123456 -file `"$rootPem`" 2>nul" | Out-Null
cmd /c "`"$keytool`" -exportcert -rfc -alias `"openharmony application ca`" -keystore `"$ohP12`" -storetype PKCS12 -storepass 123456 -file `"$caPem`" 2>nul" | Out-Null
if (-not (Test-Path -LiteralPath $rootPem) -or -not (Test-Path -LiteralPath $caPem)) {
  throw '导出 OpenHarmony CA 证书失败'
}

Write-Host '2/5 生成应用密钥对...'
& $java -jar $jar generate-keypair -keyAlias 'debugKey' -keyPwd $KeyPwd -keyAlg ECC -keySize NIST-P-256 -keystoreFile $appP12 -keystorePwd $KeyPwd | Out-Null

Write-Host '3/5 签发应用证书链...'
& $java -jar $jar generate-app-cert -keyAlias 'debugKey' -keyPwd $KeyPwd `
  -issuer 'C=CN,O=OpenHarmony,OU=OpenHarmony Team,CN=OpenHarmony Application CA' `
  -issuerKeyAlias 'openharmony application ca' -issuerKeyPwd '123456' `
  -issuerKeystoreFile $ohP12 -issuerKeystorePwd '123456' `
  -subject 'C=CN,O=OpenHarmony,OU=OpenHarmony Team,CN=TVShell Debug' `
  -validity 3650 -signAlg SHA256withECDSA -outForm certChain `
  -rootCaCertFile $rootPem -subCaCertFile $caPem `
  -keystoreFile $appP12 -keystorePwd $KeyPwd -outFile $appCer | Out-Null
if (-not (Test-Path -LiteralPath $appCer)) { throw 'generate-app-cert 没有产出证书' }

$cerText = [IO.File]::ReadAllText($appCer)
$leaf = [regex]::Match($cerText, '-----BEGIN CERTIFICATE-----[\s\S]*?-----END CERTIFICATE-----').Value
if ($leaf.Length -eq 0) { throw '解析应用证书失败' }
# hap-sign-tool 的 sign-app 在解析 profile 里的 development-certificate 时要求
# PEM 以换行结尾，否则会按 base64 解析并报 "Illegal base64 character 20"。
if (-not $leaf.EndsWith("`n")) { $leaf += "`n" }

if ([string]::IsNullOrWhiteSpace($Udid)) {
  $hdc = Join-Path $Ide 'sdk\default\openharmony\toolchains\hdc.exe'
  if (Test-Path -LiteralPath $hdc) {
    $out = & $hdc shell bm get -u 2>$null
    $m = [regex]::Match(($out -join ' '), '([0-9A-Fa-f]{64})')
    if ($m.Success) { $Udid = $m.Groups[1].Value }
  }
}

Write-Host '4/5 生成并签名 debug profile...'
$bundleName = 'com.tvshell.app'
$appJson = Join-Path $root 'AppScope\app.json5'
if (Test-Path -LiteralPath $appJson) {
  $m = [regex]::Match([IO.File]::ReadAllText($appJson), '"bundleName"\s*:\s*"([^"]+)"')
  if ($m.Success) { $bundleName = $m.Groups[1].Value }
}
$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$deviceIds = @()
if (-not [string]::IsNullOrWhiteSpace($Udid)) { $deviceIds = @($Udid) }

$profile = [ordered]@{
  'version-name' = '2.0.0'
  'version-code' = 2
  'uuid' = [guid]::NewGuid().ToString()
  'validity' = [ordered]@{ 'not-before' = ($now - 86400); 'not-after' = ($now + 315360000) }
  'type' = 'debug'
  'bundle-info' = [ordered]@{
    'developer-id' = 'OpenHarmony'
    'development-certificate' = $leaf
    'bundle-name' = $bundleName
    'apl' = 'normal'
    'app-feature' = 'hos_normal_app'
  }
  'acls' = [ordered]@{ 'allowed-acls' = @('') }
  'permissions' = [ordered]@{ 'restricted-permissions' = @('') }
  'debug-info' = [ordered]@{ 'device-ids' = $deviceIds; 'device-id-type' = 'udid' }
  'issuer' = 'pki_internal'
}
$json = $profile | ConvertTo-Json -Depth 10
[IO.File]::WriteAllText($profileJson, $json, (New-Object System.Text.UTF8Encoding($false)))

& $java -jar $jar sign-profile -mode localSign -keyAlias 'openharmony application profile debug' `
  -keyPwd '123456' -profileCertFile $profileCert -inFile $profileJson -signAlg SHA256withECDSA `
  -keystoreFile $ohP12 -keystorePwd '123456' -outFile $profileP7b | Out-Null
if (-not (Test-Path -LiteralPath $profileP7b)) { throw 'sign-profile 没有产出 p7b' }

Write-Host '5/5 完成。'
Write-Host "  应用密钥库: $appP12"
Write-Host "  应用证书链: $appCer"
Write-Host "  Profile:    $profileP7b"
Write-Host "  bundleName: $bundleName"
Write-Host "  UDID:       $(if ($deviceIds.Count -gt 0) { $deviceIds[0] } else { '(未获取到，真机可能需要重新生成)' })"
}

# hvigor / DevEco 的签名配置：密码必须用它自己的 material + AES-GCM 密文，
# 否则 DevEco 点 Run 会因为读不出密码而失败。
Write-Host '生成 hvigor / DevEco 签名配置（加密口令 + material）...'
& $node $configScript $root $KeyPwd $appP12 $appCer $profileP7b
if ($LASTEXITCODE -ne 0) { throw 'gen-signing-config.cjs 执行失败' }

Write-Host '完成：DevEco Run 与 tools\build.ps1 现在使用同一份证书。'
