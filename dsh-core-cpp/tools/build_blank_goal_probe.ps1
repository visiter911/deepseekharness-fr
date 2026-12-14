$ErrorActionPreference = 'Stop'
# 构建 task-94 的空白会话目标探针（tools/blank_goal_probe.cc）。
#
# 并发约定：中间产物落在 build-android-x64/task94/ 子目录，不覆盖别人的 .o；
# 静态库只读（由调用方先 ninja -C build-android-x64 src/core/libdsh_core_engine.a）。
#
# 用法：
#   pwsh -File tools\build_blank_goal_probe.ps1
#   adb push build-android-x64\task94\blank_goal_probe /data/local/tmp/
#   adb shell chmod 755 /data/local/tmp/blank_goal_probe
#   adb shell /data/local/tmp/blank_goal_probe
$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-android-x64'
$out = Join-Path $b 'task94'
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

& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc -c "$proj\tools\blank_goal_probe.cc" -o "$out\blank_goal_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }

$link = @("-Wl,--start-group") + $libs + @("-Wl,--end-group", "-lz", "-ldl", "-lm")
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$out\blank_goal_probe.o" "-Wl,-s,--gc-sections" @link -o "$out\blank_goal_probe"
Write-Output "LINK EXIT $LASTEXITCODE"
Test-Path "$out\blank_goal_probe"
