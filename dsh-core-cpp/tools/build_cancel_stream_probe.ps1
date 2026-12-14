$ErrorActionPreference = 'Stop'
# 构建「按停止是否真的中止 LLM 流」真机探针（tools/cancel_stream_probe.cc）。
#
# 参数与 tools/build_history_probe.ps1 完全同列：它要真起 Engine、走完整 /api 路由、
# 真开 session/follow 流，所以必须链接整套模块（core/pluginhost/wire/session/llm/
# loop/tools/workspace/questions/settings/schedule/plugins/foundation + quickjs）。
#
# 本脚本只编这一个探针，不跑全量 cmake；静态库若已是最新就直接链接。
# 用法：
#   powershell -ExecutionPolicy Bypass -File %REPO_ROOT%\dsh-core-cpp\tools\build_cancel_stream_probe.ps1
#   adb -s emulator-5554 push <build>\cancel_stream_probe /data/local/tmp/
#   adb -s emulator-5554 shell chmod 755 /data/local/tmp/cancel_stream_probe
#   adb -s emulator-5554 shell /data/local/tmp/cancel_stream_probe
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
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc -c "$proj\tools\cancel_stream_probe.cc" -o "$b\cancel_stream_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\cancel_stream_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\cancel_stream_probe"
Write-Output "LINK EXIT $LASTEXITCODE"
Test-Path "$b\cancel_stream_probe"
