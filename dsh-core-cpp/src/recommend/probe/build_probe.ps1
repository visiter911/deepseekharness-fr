# src/recommend/probe/build_probe.ps1 —— 探针的 NDK 交叉编译（x86_64 Android）。
#
# 只单编本模块的 3 个 TU（recommend 两个 + 探针），其余依赖直接吃
# build-android-x64 里已有的静态库（foundation / settings / net），因此不会
# 触发全量 CMake 构建（并行任务还在改别的文件）。
#
# 用法：先设 ANDROID_NDK_HOME（或 ANDROID_HOME / ANDROID_SDK_ROOT），再运行
#       pwsh -NoProfile -File src/recommend/probe/build_probe.ps1。
$ErrorActionPreference = 'Stop'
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

$b = Join-Path $proj 'build-android-x64'
$out = Join-Path $proj 'build-android-x64\k-recommend'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$inc = @(
  "-I$proj\include", "-I$proj\src\recommend\include",
  "-I$proj\src\settings\include", "-I$proj\src\net\include", "-I$proj\src\wire\include"
)
$tu = @('market_index', 'plugin_market')
foreach ($name in $tu) {
  & $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -Wall -Wextra -Wpedantic -fPIC @inc -c "$proj\src\recommend\$name.cc" -o "$out\$name.o"
  if ($LASTEXITCODE -ne 0) { Write-Output "$name COMPILE FAILED $LASTEXITCODE"; exit 1 }
  Write-Output "$name.o OK"
}
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -w -fPIE @inc -c "$proj\src\recommend\probe\recommend_probe.cc" -o "$out\recommend_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "PROBE COMPILE FAILED $LASTEXITCODE"; exit 1 }
Write-Output "recommend_probe.o OK"
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$out\recommend_probe.o" "$out\market_index.o" "$out\plugin_market.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\settings\libdsh_settings.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\foundation\libdsh_foundation.a" "-Wl,--end-group" -llog -ldl -lm -o "$out\recommend_probe"
Write-Output "LINK EXIT $LASTEXITCODE"
Test-Path "$out\recommend_probe"

& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -w -fPIE @inc -c "$proj\src\recommend\probe\recommend_wire_probe.cc" -o "$out\recommend_wire_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "WIRE PROBE COMPILE FAILED $LASTEXITCODE"; exit 1 }
Write-Output "recommend_wire_probe.o OK"
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$out\recommend_wire_probe.o" "$out\market_index.o" "$out\plugin_market.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\settings\libdsh_settings.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\foundation\libdsh_foundation.a" "-Wl,--end-group" -llog -ldl -lm -o "$out\recommend_wire_probe"
Write-Output "WIRE LINK EXIT $LASTEXITCODE"
