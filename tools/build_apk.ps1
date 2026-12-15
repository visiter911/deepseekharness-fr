# SPDX-License-Identifier: Apache-2.0
# tools/build_apk.ps1 —— 一键出分 ABI 的发布用 APK（含 pwsh 裁剪 + 对齐 + 重签名）。
#
# ==================== versionCode 陷阱（发布前必读，已实测出过事） ====================
#
# 发布必须走本脚本。直接 `flutter build apk --release`（不带 --split-per-abi）也能出包，
# 但那份 app-release.apk 的 versionCode 是 24（= pubspec `1.9.3+24` 里的基线 24），
# 而设备上现在装的 1.9.2（x86_64）是 4023。24 < 4023，装不上（实测）：
#
#   Failure [INSTALL_FAILED_VERSION_DOWNGRADE: Downgrade detected:
#            Update version code 24 is older than current 4023]
#
# 只能 `adb install -r -d` 强装（-d 允许降级）。装完设备上是 24，此后装回正常发布包
# （x86_64 = 4024）属于升级，能直接装（实测 Success）—— 但在那之前设备跑的是一个
# versionCode 倒退的包，任何按 versionCode 判新旧的流程（商店、灰度脚本）都会判错。
# 结论：快速迭代图省事可以 `flutter build apk` + `adb install -r -d`，发布一律走本脚本。
#
# 本脚本为什么没这个问题：它带 --split-per-abi，Flutter 会给每份 APK 一个
# 「ABI 基数 * 1000 + 基线」的 versionCode（实测 Flutter 3.50.1，源码可查）：
#   flutter_tools/gradle/src/main/kotlin/FlutterPlugin.kt:715-722  splitApkVersionCode()
#       versionCode = abiVersionCode * 1000 + baseVersionCode
#   flutter_tools/gradle/src/main/kotlin/FlutterPluginConstants.kt:39-45
#       ABI_VERSION = { arm32: 1, arm64: 2, x86_64: 4 }（3 原属 x86，支持已移除）
# 基线 24 时（aapt dump badging 实测，与公式逐条对上）：
#   arm64-v8a   2*1000+24 = 2024   （1.9.2 的 arm64 是 2023，属升级）
#   x86_64      4*1000+24 = 4024   （1.9.2 的 x86_64 是 4023，属升级）
#
# 两个容易踩的点：
#   1. 2024 与 4023 不能比大小 —— 不同 ABI 的号段互不相干，一台设备只认自己 ABI 那份。
#      拿 arm64 的 2024 去和 x86_64 设备的 4023 比，会得出「永远是降级」的错结论。
#   2. 不要为了让号变大去改 pubspec（例如写成 +4024）：公式是「基数*1000 + 基线」，
#      基线 4024 会让 x86_64 变成 8024，arm64 也跟着涨到 6024。
#
# 脚本末尾「[核对] versionCode」段会打印产出的号，并在只连了一台设备时与设备已装
# 版本比对，给出「能不能直接装」的提示 —— 只提示，不失败，不改打包行为。
#
# 为什么需要这个脚本而不是直接 flutter build apk --split-per-abi：
#   pubspec 里的 `assets/pwsh/` 是目录级声明，Flutter 会把目录下所有文件打进
#   每一份 APK，不按 ABI 过滤。于是 arm64 包里也塞了 x64 那份 27.56 MB ——
#   每个包白白多带约 28 MB。Gradle 的 packaging.assets.excludes 是全局的
#   （一排除就两个包都没了），表达不了「只删不属于本 ABI 的那份」，
#   所以只能在打包后按 ABI 逐包裁。裁完 zip 结构变了，必须重新
#   zipalign + apksigner（apksigner 用 debug keystore，与项目现有 release
#   签名配置一致 —— build.gradle.kts 里 release 用的就是 signingConfigs.debug）。
#
# 用法：pwsh tools/build_apk.ps1 [-Stage]
#   -Stage  只处理已存在的 flutter 产物，不重新跑 flutter build（快速迭代用）

param([switch]$Stage)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$ApkDir = Join-Path $Root 'dsh-flutter\build\app\outputs\flutter-apk'
$ShareDir = Join-Path $Root '_share'
$BuildTools = Join-Path $env:USERPROFILE 'AppData\Local\Android\Sdk\build-tools\36.0.0'
$Keystore = Join-Path $env:USERPROFILE '.android\debug.keystore'

# 版本号从 pubspec.yaml 现读，不写死。
#
# 为什么：以前这里硬编码 'DSH-1.9.2-…'，而 pubspec 的 versionCode 也长期没动，
# 于是连续几轮内核改动打出来的包 versionCode 一模一样——手机上覆盖安装会被
# 安装器判定「版本没变」，装了却仍是旧行为，而且从文件名完全看不出来。
# 现在 pubspec 是唯一事实来源，文件名跟着它走。
$Pubspec = Join-Path $Root 'dsh-flutter\pubspec.yaml'
$VersionLine = (Select-String -Path $Pubspec -Pattern '^version:\s*(\S+)').Matches[0].Groups[1].Value
$Semver = ($VersionLine -split '\+')[0]   # 1.9.3+24 -> 1.9.3
if ([string]::IsNullOrWhiteSpace($Semver)) { throw "读不到 pubspec.yaml 的 version" }

# 基线 versionCode（1.9.3+24 -> 24）。只用于末尾的 versionCode 核对提示，不参与打包。
# 分 ABI 后每份 APK 的实际号是「ABI 基数*1000 + 本值」，见文件顶部说明。
$BaseVersionCode = 0
$VerCodePart = ($VersionLine -split '\+')[-1]
if ($VerCodePart -match '^\d+$') { $BaseVersionCode = [int]$VerCodePart }

# 每个 ABI 名称 -> (输出名, 要裁掉的 pwsh zip 条目)
#
# armeabi-v7a 不在列表里：内核只构建了 arm64-v8a 与 x86_64 两个 ABI
# （见 build.gradle.kts 的 abiFilters），v7a 包里有 libapp.so / libflutter.so
# 但**没有 libdsh_core.so** —— 那是只有 Flutter 外壳、没有 DSH 内核的废包，
# 装上也跑不起来。所以不发布它。
$Targets = @(
  @{ Abi = 'arm64-v8a'; Out = "DSH-$Semver-arm64-v8a.apk"; Src = 'app-arm64-v8a-release.apk'; Drop = @('assets/flutter_assets/assets/pwsh/pwsh-bionic-x64.zip') },
  @{ Abi = 'x86_64';    Out = "DSH-$Semver-x86_64.apk";    Src = 'app-x86_64-release.apk';    Drop = @('assets/flutter_assets/assets/pwsh/pwsh-bionic-arm64.zip') }
)

if (-not $Stage) {
  Write-Host '[1/4] flutter build apk --split-per-abi --release' -ForegroundColor Cyan
  Push-Location (Join-Path $Root 'dsh-flutter')
  # Flutter 位置：优先 $env:FLUTTER_ROOT，其次 PATH 上的 flutter，都没有就报错退出。
  $FlutterCmd = if ($env:FLUTTER_ROOT) {
    Join-Path $env:FLUTTER_ROOT 'bin\flutter.bat'
  } else {
    $c = Get-Command flutter -ErrorAction SilentlyContinue
    if ($c) { $c.Source } else {
      Write-Error 'Flutter not found: set FLUTTER_ROOT or put flutter on PATH.'
      exit 1
    }
  }
  & $FlutterCmd build apk --release --split-per-abi --no-pub
  if ($LASTEXITCODE -ne 0) { Pop-Location; throw "flutter build 失败 (exit $LASTEXITCODE)" }
  Pop-Location
} else {
  Write-Host '[1/4] 跳过 flutter build（-Stage）' -ForegroundColor DarkGray
}

New-Item -ItemType Directory -Force -Path $ShareDir | Out-Null
$Tmp = Join-Path $ShareDir '_tmp'
if (Test-Path $Tmp) { Remove-Item $Tmp -Recurse -Force }
New-Item -ItemType Directory -Force -Path $Tmp | Out-Null

Write-Host '[2/4] 裁掉不属于本 ABI 的 pwsh zip' -ForegroundColor Cyan
foreach ($t in $Targets) {
  $src = Join-Path $ApkDir $t.Src
  if (-not (Test-Path $src)) { throw "缺 flutter 产物: $src" }
  $slim = Join-Path $Tmp ($t.Abi + '.apk')
  $args = @((Join-Path $Root 'tools\slim_split_apk.py'), $src, $slim) + $t.Drop
  & python @args
  if ($LASTEXITCODE -ne 0) { throw "裁剪失败: $($t.Abi)" }
  $before = (Get-Item $src).Length / 1MB
  $after = (Get-Item $slim).Length / 1MB
  Write-Host ('  {0,-12} {1:N2} MB -> {2:N2} MB  (省 {3:N2} MB)' -f $t.Abi, $before, $after, ($before - $after)) -ForegroundColor Green
}

Write-Host '[3/4] zipalign + apksigner' -ForegroundColor Cyan
foreach ($t in $Targets) {
  $slim = Join-Path $Tmp ($t.Abi + '.apk')
  $aligned = Join-Path $Tmp ($t.Abi + '-aligned.apk')
  $out = Join-Path $ShareDir $t.Out
  & (Join-Path $BuildTools 'zipalign.exe') -p -f 4 $slim $aligned
  if ($LASTEXITCODE -ne 0) { throw "zipalign 失败: $($t.Abi)" }
  if (Test-Path $out) { Remove-Item $out -Force }
  & (Join-Path $BuildTools 'apksigner.bat') sign --ks $Keystore --ks-pass pass:android --key-pass pass:android --ks-key-alias androiddebugkey --out $out $aligned 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "apksigner 失败: $($t.Abi)" }
  & (Join-Path $BuildTools 'apksigner.bat') verify $out 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "签名校验失败: $($t.Abi)" }
}

Write-Host '[4/4] 结果' -ForegroundColor Cyan
Get-ChildItem $ShareDir -Filter "DSH-$Semver-*.apk" | ForEach-Object {
  $mb = $_.Length / 1MB
  $sha = (Get-FileHash $_.FullName -Algorithm SHA256).Hash.Substring(0, 16)
  $verdict = if ($mb -gt 100) { 'RED  超预算' } elseif ($mb -gt 60) { 'YELLOW' } else { 'GREEN' }
  Write-Host ('  {0,-28} {1,7:N2} MB  {2}  {3}' -f $_.Name, $mb, $sha, $verdict)
}
Remove-Item $Tmp -Recurse -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------
# [核对] versionCode —— 只提示，不改打包行为、不失败。
#
# 读每份产出的真实 versionCode（aapt 优先，读不到就按 Flutter 的公式算），
# 再与「设备上已装的同 ABI 版本」比一次，直接告诉你 adb install 要不要加 -d。
# 背景见文件顶部「versionCode 陷阱」。
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host '[核对] versionCode' -ForegroundColor Cyan
# Flutter 的 ABI 基数（FlutterPluginConstants.ABI_VERSION）：arm32=1 arm64=2 x86_64=4
$AbiBase = @{ 'arm64-v8a' = 2; 'x86_64' = 4; 'armeabi-v7a' = 1 }
$aapt = Join-Path $BuildTools 'aapt.exe'
# build-tools/<ver> -> 上两级才是 SDK 根，再进 platform-tools（少退一级会指到 build-tools 里）
$SdkRoot = Split-Path -Parent (Split-Path -Parent $BuildTools)
$adb = Join-Path $SdkRoot 'platform-tools/adb.exe'
if (-not (Test-Path -LiteralPath $adb)) {
  $cmd = Get-Command adb -ErrorAction SilentlyContinue
  if ($cmd) { $adb = $cmd.Source }
}
$PackageId = 'com.deepseek.dsh_flutter'
$CheckPref = $ErrorActionPreference
$ErrorActionPreference = 'Continue'   # 核对段不允许因为外部命令非零退出而中断整个脚本

function Get-ApkVersionCode([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path)) { return $null }
  if (Test-Path -LiteralPath $aapt) {
    $line = & $aapt dump badging $Path 2>$null |
            Select-String -Pattern "^package: name='([^']*)' versionCode='(\d+)'" |
            Select-Object -First 1
    if ($line) { return [int]$line.Matches[0].Groups[2].Value }
  }
  return $null
}

# 只连了一台设备时才比对（多设备/无设备都不猜）。
$installedCode = $null
$installedAbi = $null
$deviceState = 'no-adb'      # no-adb / no-device / multi-device / not-installed / unknown-abi / ok
try {
  if (Test-Path -LiteralPath $adb) {
    # 逐行 Trim 再比：有的 adb 版本会在行尾补空格，不 Trim 会一条都匹配不上
    $devices = @(& $adb devices 2>$null |
                 ForEach-Object { $_.Trim() } |
                 Where-Object { $_ -match '^\S+\s+device$' })
    if ($devices.Count -eq 0) {
      $deviceState = 'no-device'
    } elseif ($devices.Count -gt 1) {
      $deviceState = 'multi-device'
    } else {
      $serial = ($devices[0] -split '\s+')[0]
      $dump = & $adb -s $serial shell dumpsys package $PackageId 2>$null
      $m = ($dump | Select-String -Pattern 'versionCode=(\d+)' | Select-Object -First 1)
      if ($m) {
        $installedCode = [int]$m.Matches[0].Groups[1].Value
        $abiLine = (& $adb -s $serial shell getprop ro.product.cpu.abi 2>$null | Select-Object -First 1)
        if ($abiLine) { $installedAbi = $abiLine.Trim() }
        # 装是装了，但读不到 ABI 时不要谎报「没装」，另起一档
        $deviceState = if ($installedAbi) { 'ok' } else { 'unknown-abi' }
      } else {
        $deviceState = 'not-installed'
      }
    }
  }
} catch { }

foreach ($t in $Targets) {
  $apkPath = Join-Path $ShareDir $t.Out
  $measured = Get-ApkVersionCode $apkPath
  $formula = if ($AbiBase.ContainsKey($t.Abi)) { $AbiBase[$t.Abi] * 1000 + $BaseVersionCode } else { $null }
  $shown = if ($null -ne $measured) { $measured } else { $formula }
  if ($null -eq $shown) { $shown = '?' }   # ABI 不在基数表里且 aapt 不可用
  $how = if ($null -ne $measured) { 'aapt 实测' } else { '按公式推算（aapt 不可用）' }
  Write-Host ('  {0,-24} versionCode={1}  （{2}）' -f $t.Out, $shown, $how)

  if ($null -ne $measured -and $null -ne $formula -and $measured -ne $formula) {
    Write-Host ('    注意：与「ABI 基数*1000+基线」推算值 {0} 不一致；实际号以 aapt 为准（Flutter 换基数表时会这样）' -f $formula) -ForegroundColor Yellow
  }
  if ($null -ne $installedCode -and $null -ne $shown -and $installedAbi -eq $t.Abi) {
    if ($shown -gt $installedCode) {
      Write-Host ('    设备（{0}）已装 versionCode={1} -> 覆盖安装是升级，adb install -r 即可' -f $installedAbi, $installedCode) -ForegroundColor Green
    } elseif ($shown -eq $installedCode) {
      Write-Host ('    设备（{0}）已装 versionCode={1} -> 号相同，属于覆盖重装；不是升级' -f $installedAbi, $installedCode) -ForegroundColor Yellow
    } else {
      Write-Host ('    设备（{0}）已装 versionCode={1} > 本包 {2} -> 会 INSTALL_FAILED_VERSION_DOWNGRADE，需 adb install -r -d' -f $installedAbi, $installedCode, $shown) -ForegroundColor Yellow
      Write-Host '    （这是 ABI 号段不同或设备装的是更早的发布包，属正常；别为此去改 pubspec）' -ForegroundColor DarkGray
    }
  }
}
switch ($deviceState) {
  'no-adb'        { Write-Host '  （没找到 adb.exe，跳过与设备已装版本的比对）' -ForegroundColor DarkGray }
  'no-device'     { Write-Host '  （没有在线设备，跳过与设备已装版本的比对）' -ForegroundColor DarkGray }
  'multi-device'  { Write-Host '  （在线设备不止一台，不猜目标机，跳过比对）' -ForegroundColor DarkGray }
  'not-installed' { Write-Host ('  （设备上还没装 {0}，跳过比对）' -f $PackageId) -ForegroundColor DarkGray }
  'unknown-abi'   { Write-Host '  （读不到设备的 ABI，无法判断该和哪份 APK 比，跳过比对）' -ForegroundColor DarkGray }
}
if (-not (Test-Path -LiteralPath $aapt)) {
  Write-Host '  （找不到 aapt.exe，上面的号是按公式推算；真实号用 aapt dump badging 复核）' -ForegroundColor DarkGray
}
$ErrorActionPreference = $CheckPref

Write-Host ''
Write-Host '上传完成。下载页: http://192.168.1.114:8899/  (需 node tools/share_server.js 8899 在跑)' -ForegroundColor Cyan
