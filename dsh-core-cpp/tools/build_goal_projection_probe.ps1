$ErrorActionPreference = 'Stop'
# 构建「goal 投影进 session/list」真机探针（tools/goal_projection_probe.cc，task-93）。
#
# 与 tools/build_session_header_probe.ps1 同款：要真起 Engine、走完整 /api 路由、
# 真读写落盘会话日志，所以必须链接整套模块。
#
# **并发约定（重要）**：中间产物一律落在 build-android-x64/task93/ 子目录，
# 不覆盖别人的 .o；静态库只读不重建（由调用方先 ninja 对应 target）。
#
# 用法：
#   ninja -C build-android-x64 src/session/libdsh_session.a src/core/libdsh_core_engine.a
#   powershell -ExecutionPolicy Bypass -File tools\build_goal_projection_probe.ps1
#   adb push build-android-x64\task93\goal_projection_probe /data/local/tmp/
#   adb shell chmod 755 /data/local/tmp/goal_projection_probe
#   adb shell /data/local/tmp/goal_projection_probe
$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-android-x64'
$out = Join-Path $b 'task93'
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
# 链接前确认所有静态库 mtime 稳定（并发构建期测过一次 SIGSEGV，重链即恢复）。
$libs = @(
  "$b\src\core\libdsh_core_engine.a",
  "$b\src\pluginhost\libdsh_pluginhost.a",
  "$b\src\net\libdsh_net.a",
  "$b\src\wire\libdsh_wire.a",
  "$b\src\session\libdsh_session.a",
  "$b\src\llm\libdsh_llm.a",
  "$b\src\loop\libdsh_loop.a",
  "$b\src\tools\libdsh_tools.a",
  "$b\src\workspace\libdsh_workspace.a",
  "$b\src\questions\libdsh_questions.a",
  "$b\src\settings\libdsh_settings.a",
  "$b\src\schedule\libdsh_schedule.a",
  "$b\src\plugins\libdsh_plugins.a",
  "$b\src\foundation\libdsh_foundation.a",
  "$b\third_party\quickjs\libquickjs.a"
)
foreach ($lib in $libs) {
  if (-not (Test-Path $lib)) { Write-Output "MISSING LIB $lib"; exit 1 }
}
function Snapshot-Mtimes { ($libs | ForEach-Object { (Get-Item $_).LastWriteTimeUtc.Ticks }) -join ',' }
$before = Snapshot-Mtimes
Start-Sleep -Milliseconds 400
$stable = Snapshot-Mtimes
if ($before -ne $stable) { Write-Output "WARN 静态库 mtime 在变（别的任务在构建），本次链接结果可能不可信" }

& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc -c "$proj\tools\goal_projection_probe.cc" -o "$out\goal_projection_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }

$link = @("-Wl,--start-group") + $libs + @("-Wl,--end-group", "-lz", "-ldl", "-lm")
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$out\goal_projection_probe.o" "-Wl,-s,--gc-sections" @link -o "$out\goal_projection_probe"
Write-Output "LINK EXIT $LASTEXITCODE"
Test-Path "$out\goal_projection_probe"
