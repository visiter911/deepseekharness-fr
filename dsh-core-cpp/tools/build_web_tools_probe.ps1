$ErrorActionPreference = 'Stop'
# tools/build_web_tools_probe.ps1 -- NDK cross-compile web_tools_probe (task-66).
#
# Builds ONLY this probe (never a full cmake run), same as the other probe scripts.
#
# Important: this probe verifies the engine.cc changes themselves, while the shared
# libdsh_core_engine.a may not have been rebuilt yet (other agents are editing the
# same files). So engine.cc is compiled separately into
# build-android-x64/task66/engine.o, and the link line lists the 11 remaining core
# object files explicitly -- never the core archive -- so that:
#   a) the engine symbols come from THIS source tree, and
#   b) the shared archive is not modified (other agents link it concurrently).
#
# All intermediates stay in build-android-x64/task66/ (no collision with other
# agents' .o files).
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File tools\build_web_tools_probe.ps1
#   adb push <build>\web_tools_probe /data/local/tmp/
#   adb shell chmod 755 /data/local/tmp/web_tools_probe
#   adb shell /data/local/tmp/web_tools_probe
$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-android-x64'
$out = Join-Path $b 'task66'
New-Item -ItemType Directory -Force -Path $out | Out-Null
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
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIC @inc -c "$proj\src\core\engine.cc" -o "$out\engine.o"
if ($LASTEXITCODE -ne 0) { Write-Output "ENGINE COMPILE FAILED $LASTEXITCODE"; exit 1 }
Write-Output "engine.o OK"
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc -c "$proj\tools\web_tools_probe.cc" -o "$out\web_tools_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "PROBE COMPILE FAILED $LASTEXITCODE"; exit 1 }
Write-Output "probe.o OK"
$coreObjDir = Join-Path $b 'src\core\CMakeFiles\dsh_core_engine.dir'
$coreObjs = @(
  (Join-Path $coreObjDir 'endpoints.cc.o'),
  (Join-Path $coreObjDir 'server.cc.o'),
  (Join-Path $coreObjDir 'commands.cc.o'),
  (Join-Path $coreObjDir 'permission.cc.o'),
  (Join-Path $coreObjDir 'browser_auth.cc.o'),
  (Join-Path $coreObjDir 'session_ops.cc.o'),
  (Join-Path $coreObjDir 'agent_ops.cc.o'),
  (Join-Path $coreObjDir 'feedback_ops.cc.o'),
  (Join-Path $coreObjDir 'shell_ops.cc.o'),
  (Join-Path $coreObjDir '__\pluginhost\install_rpc.cc.o'),
  (Join-Path $coreObjDir '__\pluginhost\render_rpc.cc.o')
)
foreach ($o in $coreObjs) {
  if (-not (Test-Path $o)) { Write-Output "MISSING CORE OBJ: $o"; exit 1 }
}
Write-Output "core objs OK"
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$out\web_tools_probe.o" "$out\engine.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" $coreObjs "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\web_tools_probe"
Write-Output "LINK EXIT $LASTEXITCODE"
Test-Path "$b\web_tools_probe"
