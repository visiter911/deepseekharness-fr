$ErrorActionPreference = 'Stop'
# tools/build_goal_round_probe.ps1 -- NDK 交叉编 goal_round_probe（真机探针）。
# 用法：pwsh -File tools/build_goal_round_probe.ps1
# 产物：build-android-x64/goal_round_probe
#
# 链接列表与 build_bridge_probe.ps1 / build_history_probe.ps1 的「整套 core」段
# 逐项对齐（15 个 .a 同序）。2026-12-04 补齐的三处既有缺陷（与 task-84 修
# ctx_data/todo 两个脚本同一缺陷）：
#   * libdsh_net.a 缺失 —— src/core/engine.cc 里 PluginHttp / BridgeImport /
#     BridgeProbe / BridgePair / BridgeAuthOnce 直接调 dsh::net::*，
#     core 的 CMake 声明 dsh_net 是 PUBLIC 依赖，脚本里漏了它就会报
#     undefined symbol: dsh::net::*（本脚本实测 5 个）。
#   * -ldl 缺失 —— src/net/ed25519.cc 用 dlopen/dlsym 取系统 libcrypto。
#   * -Wl,-s,--gc-sections 缺失 —— 不加时链接把静态库的 DWARF 全拖进来。
# 本脚本只编这一个探针，不跑全量 cmake（静态库若过期由调用方先 cmake --build）。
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
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc -c "$proj\tools\goal_round_probe.cc" -o "$b\goal_round_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\goal_round_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\goal_round_probe"
Write-Output "LINK EXIT $LASTEXITCODE"
Test-Path "$b\goal_round_probe"
