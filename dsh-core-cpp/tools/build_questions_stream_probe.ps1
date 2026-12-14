$ErrorActionPreference = 'Stop'
# tools/build_questions_stream_probe.ps1 —— 编 tools/questions_stream_probe.cc（真机 x86_64）。
#
# 与 build_permission_probe.ps1 同一套 include 与库列表；唯一差别是探针源文件与产物名。
# 本探针验证的机制与全部原版出处见 tools/questions_stream_probe.cc 顶部注释。
#
# 用法：pwsh -File tools\build_questions_stream_probe.ps1
#       adb -s emulator-5554 push build-android-x64/questions_stream_probe /data/local/tmp/
#       adb -s emulator-5554 shell chmod 755 /data/local/tmp/questions_stream_probe
#       adb -s emulator-5554 shell /data/local/tmp/questions_stream_probe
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
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc -c "$proj\tools\questions_stream_probe.cc" -o "$b\questions_stream_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\questions_stream_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\questions_stream_probe"
Write-Output "LINK EXIT $LASTEXITCODE"
Test-Path "$b\questions_stream_probe"
