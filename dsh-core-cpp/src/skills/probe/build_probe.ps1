$ErrorActionPreference = 'Stop'
# src/skills/probe/build_probe.ps1 -- NDK cross-compile of the skills probe.
#
# 编译单元：skills/discovery.cc + skills/skill_tool.cc + foundation 的 json.cc /
# status.cc / bytes.cc + wire/router.cc（探针要跑真实 Router 断言 skills/list 的
# args 形状），与 k-prompt-accuracy/build.ps1 同一套 NDK 参数
# （x86_64-linux-android24、-std=c++20、-O2、static-libstdc++）。
# 不跑全量 CMake：并行任务正在改 engine.cc / endpoints.cc。
#
# 用法：先设 ANDROID_NDK_HOME（或 ANDROID_HOME / ANDROID_SDK_ROOT），再运行
#       pwsh -NoProfile -File src/skills/probe/build_probe.ps1。
# 本脚本位于 <仓库根>/dsh-core-cpp/src/<模块>/probe/，故仓库根 = $PSScriptRoot 上溯三级。
$proj = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))

# NDK 位置：优先 $env:ANDROID_NDK_HOME，否则 $env:ANDROID_HOME/$env:ANDROID_SDK_ROOT 下的 ndk/<版本>。
# 取不到就报错退出（不静默回退到写死路径），版本号是常量，可在此按需升级。
$ndkVersion = '27.2.12479018'
$ndkRoot = $env:ANDROID_NDK_HOME
if (-not $ndkRoot) {
  $sdkRoot = if ($env:ANDROID_HOME) { $env:ANDROID_HOME } else { $env:ANDROID_SDK_ROOT }
  if (-not $sdkRoot) {
    Write-Error 'NDK not found: set ANDROID_NDK_HOME (or ANDROID_HOME / ANDROID_SDK_ROOT pointing at the Android SDK) before running this script.'
    exit 1
  }
  $ndkRoot = Join-Path $sdkRoot (Join-Path 'ndk' $ndkVersion)
}
$ndkToolchain = Join-Path $ndkRoot 'toolchains\llvm\prebuilt\windows-x86_64'
$ndk = Join-Path $ndkToolchain 'bin\clang++.exe'
$sysroot = Join-Path $ndkToolchain 'sysroot'
if (-not (Test-Path -LiteralPath $ndk)) { Write-Error "NDK clang++ not found: $ndk (set ANDROID_NDK_HOME to a valid NDK $ndkVersion)."; exit 1 }
if (-not (Test-Path -LiteralPath $sysroot)) { Write-Error "NDK sysroot not found: $sysroot (set ANDROID_NDK_HOME to a valid NDK $ndkVersion)."; exit 1 }

$out = Join-Path $proj 'build-android-x64\k-skills'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$target = Join-Path $out 'skills_probe'
$inc = @(
  ('-I' + $proj + '\include'),
  ('-I' + $proj + '\src\skills\include'),
  ('-I' + $proj + '\src\wire\include')
)
$sources = @(
  ("$proj\src\skills\probe\skills_probe.cc"),
  ("$proj\src\skills\discovery.cc"),
  ("$proj\src\skills\skill_tool.cc"),
  ("$proj\src\foundation\json.cc"),
  ("$proj\src\foundation\status.cc"),
  ("$proj\src\foundation\bytes.cc"),
  ("$proj\src\wire\router.cc")
)
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -Wall -Wextra -fPIE -pie -static-libstdc++ @inc @sources -o $target
if ($LASTEXITCODE -ne 0) { Write-Output "PROBE COMPILE FAILED $LASTEXITCODE"; exit 1 }
Write-Output "PROBE BUILD OK -> $target"
