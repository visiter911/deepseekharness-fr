$ErrorActionPreference = 'Stop'
# 构建「anthropic 协议工具链」真机探针（tools/anthropic_probe.cc）。
#
# 与 tools/build_cancel_stream_probe.ps1 同款：只编这一个探针 + 本次改动的
# anthropic.cc，不跑全量 cmake。
#
# 为什么把 anthropic.cc 单独编进来：build-android-x64/src/llm/libdsh_llm.a 是
# 上一轮的产物，里面还是改动前的 anthropic.o。显式把新编的 anthropic.o 放在
# 静态库**之前**，链接器就不会从归档里再取那份旧实现（符号已由显式对象满足）。
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File %REPO_ROOT%\dsh-core-cpp\tools\build_anthropic_probe.ps1
#   adb -s emulator-5554 push <build>\anthropic_probe /data/local/tmp/
#   adb -s emulator-5554 shell chmod 755 /data/local/tmp/anthropic_probe
#   adb -s emulator-5554 shell /data/local/tmp/anthropic_probe
$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-android-x64'
$inc = @(
  "-I$proj\include",
  "-I$proj\src\core\include",
  "-I$proj\src\pluginhost\include",
  "-I$proj\src\pluginhost",
  "-I$proj\src\wire\include",
  "-I$proj\src\session\include",
  "-I$proj\src\settings\include",
  "-I$proj\src\schedule\include",
  "-I$proj\src\plugins\include",
  "-I$proj\src\llm\include",
  "-I$proj\src\loop\include",
  "-I$proj\src\tools\include",
  "-I$proj\src\workspace\include",
  "-I$proj\src\questions\include",
  "-I$proj\third_party\quickjs",
  "-I$b\src\pluginhost\shims_generated"
)
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc -c "$proj\tools\anthropic_probe.cc" -o "$b\anthropic_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE PROBE FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc -c "$proj\src\llm\anthropic.cc" -o "$b\anthropic_probe_anthropic.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE ANTHROPIC FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\anthropic_probe.o" "$b\anthropic_probe_anthropic.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\llm\libdsh_llm.a" "$b\src\net\libdsh_net.a" "$b\src\foundation\libdsh_foundation.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\anthropic_probe"
Write-Output "LINK EXIT $LASTEXITCODE"
Test-Path "$b\anthropic_probe"
