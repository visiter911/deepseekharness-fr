$ErrorActionPreference = 'Stop'
# tools/build_web_list_providers_probe.ps1 —— 编译并链接 web/listProviders 真机探针。
#
# 测的是 dsh-core-cpp/src/core/endpoints.cc 里注册的 web/listProviders 端点
# （实现在 src/tools/web_tools.cc 的 WebListProviders，原版 dsh-web/src/index.ts:173-179）。
#
# 并发约定：中间产物全部落到 build-android-x64/<own>/ 子目录，绝不覆盖共享的
# CMake 目标文件；endpoints.cc 的 .o 也单独编一份（注册改动只影响它自己）。
# 链接前若遇 SIGSEGV，先确认 libdsh_*.a 的 mtime 稳定再重链。
$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-android-x64'
$obj = Join-Path $b 'task56'
New-Item -ItemType Directory -Force -Path $obj | Out-Null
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
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc -c "$proj\tools\web_list_providers_probe.cc" -o "$obj\web_list_providers_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc -c "$proj\src\core\endpoints.cc" -o "$obj\endpoints.o"
if ($LASTEXITCODE -ne 0) { Write-Output "ENDPOINTS COMPILE FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$obj\web_list_providers_probe.o" "$obj\endpoints.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$obj\web_list_providers_probe"
Write-Output "LINK EXIT $LASTEXITCODE"
Test-Path "$obj\web_list_providers_probe"
