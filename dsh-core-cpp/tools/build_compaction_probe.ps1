$ErrorActionPreference = 'Stop'
# 构建 compaction 纯函数层自测（src/session/probes/compaction_probe.cc，task-101）。
#
# 只链接 dsh_session + dsh_foundation（不需要 Engine/网络/插件宿主）：
# compaction.cc 的设计就是纯函数层，探针能这样编起来本身就是分层的证据。
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File %REPO_ROOT%\dsh-core-cpp\tools\build_compaction_probe.ps1
#   <adb> push <build>\compaction_probe /data/local/tmp/
#   <adb> shell chmod 755 /data/local/tmp/compaction_probe
#   <adb> shell /data/local/tmp/compaction_probe
$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-android-x64'
$out = Join-Path $b 'compaction_probe'
$inc = @(
  "-I$proj\include",
  "-I$proj\src\session\include"
)
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ @inc -c "$proj\src\session\probes\compaction_probe.cc" -o "$b\compaction_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\compaction_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\session\libdsh_session.a" "$b\src\foundation\libdsh_foundation.a" "-Wl,--end-group" -lz -ldl -lm -o $out
Write-Output "LINK EXIT $LASTEXITCODE"
if ($LASTEXITCODE -ne 0) { exit 1 }
Write-Output (Test-Path $out)

# 设置面探针：同样只链纯函数层 + settings（不碰 Engine/网络）。
$settings_out = Join-Path $b 'compaction_settings_probe'
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ @inc "-I$proj\src\settings\include" -c "$proj\src\session\probes\compaction_settings_probe.cc" -o "$b\compaction_settings_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "SETTINGS COMPILE FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\compaction_settings_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\session\libdsh_session.a" "$b\src\settings\libdsh_settings.a" "$b\src\foundation\libdsh_foundation.a" "-Wl,--end-group" -lz -ldl -lm -o $settings_out
Write-Output "SETTINGS LINK EXIT $LASTEXITCODE"
Write-Output (Test-Path $settings_out)
