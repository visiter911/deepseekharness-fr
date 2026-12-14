$ErrorActionPreference = 'Stop'
# tools/build_forwarded_events_probe.ps1 —— task-72 两个探针的构建脚本。
#
# 产物：
#   $b\forwarded_events_probe      只测插件层（帧形状 / 白名单闸门 / 不合并）
#   $b\forwarded_events_e2e        真起 Engine+Server+WS 的端到端（每条 emit 到线）
#
# 用法：
#   powershell -File tools\build_forwarded_events_probe.ps1
#   adb push <产物> /data/local/tmp/ ; adb shell chmod 755 ... ; adb shell ...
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

function Build-Probe([string]$name) {
  $src = Join-Path $proj "tools\$name.cc"
  $obj = Join-Path $b "$name.o"
  $exe = Join-Path $b $name
  & $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O1 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc -c $src -o $obj
  if ($LASTEXITCODE -ne 0) { Write-Output "$name COMPILE FAILED $LASTEXITCODE"; return $false }
  & $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ $obj "-Wl,-s,--gc-sections" "-Wl,--start-group" @libs "-Wl,--end-group" -lz -ldl -lm -o $exe
  if ($LASTEXITCODE -ne 0) { Write-Output "$name LINK FAILED $LASTEXITCODE"; return $false }
  Write-Output "$name OK -> $exe"
  return $true
}

$ok = (Build-Probe 'forwarded_events_probe') -and (Build-Probe 'forwarded_events_e2e')
if (-not $ok) { exit 1 }
