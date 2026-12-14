# 构建并推送 tls_body_probe（task-129 起带完整失败诊断）。
#
# 修掉的原脚本缺陷（task-129）：源文件名被拼成 "ls_body_probe.cc"（漏了 t 前缀），
# 输出也指向不存在的 "ls_body_probe" —— 该脚本一行都跑不成。所以 build 目录里
# 那个 tls_body_probe 一直是最早手工编的产物，与源码脱节。
#
# 用法：.\build_tls_body_probe.ps1 [-Push]
param([switch]$Push)

$ErrorActionPreference = 'Stop'

$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$adb = '%USERPROFILE%\AppData\Local\Android\Sdk\platform-tools\adb.exe'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-android-x64'
$out = Join-Path $b 'tls_body_probe'
$src = Join-Path $proj 'tools\tls_body_probe.cc'
$obj = Join-Path $b 'tls_body_probe.o'
$lib = Join-Path $b 'src\foundation\libdsh_foundation.a'

if (-not (Test-Path $src)) { Write-Output "缺源文件: $src"; exit 1 }
if (-not (Test-Path $lib)) { Write-Output "缺静态库: $lib"; exit 1 }

# 链接前确认静态库 mtime 稳定（多 agent 并发构建同一 build 目录）。
$t0 = (Get-Item $lib).LastWriteTime
Start-Sleep -Milliseconds 1500
$t1 = (Get-Item $lib).LastWriteTime
if ($t0 -ne $t1) { Write-Output "libdsh_foundation.a 正在被其它构建改写（mtime $t0 -> $t1），稍后重试"; exit 2 }

$common = @('--target=x86_64-linux-android24', "--sysroot=$sysroot")
& $ndk @common -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w "-I$proj\include" -c $src -o $obj
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }

& $ndk @common -fPIE -pie -static-libstdc++ $obj '-Wl,-s,--gc-sections' '-Wl,--start-group' $lib '-Wl,--end-group' -ldl -lm -o $out
if ($LASTEXITCODE -ne 0) { Write-Output "LINK FAILED $LASTEXITCODE"; exit 1 }

Write-Output "BUILD OK -> $out"
if (-not $Push) { Write-Output '（未推送；加 -Push 推送到设备）'; exit 0 }

& $adb -s emulator-5554 push $out /data/local/tmp/ 2>&1 | Select-Object -Last 1
& $adb -s emulator-5554 shell chmod 755 /data/local/tmp/tls_body_probe
Write-Output "PUSH EXIT $LASTEXITCODE"