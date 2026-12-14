$ErrorActionPreference = 'Stop'
# 构建「WS 客户端 + 桥接一元转发」真机探针。只链 foundation/wire/net 三个库：
# 这个探针不碰 Engine，所以不必把整套 core 拖进来（产物小、编译快）。
# 用法见 tools/bridge_roundtrip_probe.cc 顶部注释。
$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-android-x64'
$inc = @(
  "-I$proj\include",
  "-I$proj\src\wire\include"
)
# 先确保静态库是最新的（net 是新增模块，老 build 目录里可能还没有）。
& '%USERPROFILE%\AppData\Local\Android\Sdk\cmake\3.22.1\bin\cmake.exe' --build $b --target dsh_net 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Output "LIB BUILD FAILED $LASTEXITCODE"; exit 1 }

& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc -c "$proj\tools\bridge_roundtrip_probe.cc" -o "$b\bridge_roundtrip_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\bridge_roundtrip_probe.o" "-Wl,--start-group" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\foundation\libdsh_foundation.a" "-Wl,--end-group" -ldl -lm -o "$b\bridge_roundtrip_probe"
Write-Output "LINK1 EXIT $LASTEXITCODE"
Test-Path "$b\bridge_roundtrip_probe"

# ---- 第二个探针：装配层（Engine 的 bridge/status + bridge/probe）----
# 它要真起 Engine 并走 /api/，所以链接整套模块（与 build_goal_round_probe.ps1 同列）。
$inc2 = @(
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
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\bridge_endpoint_probe.cc" -o "$b\bridge_endpoint_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE2 FAILED $LASTEXITCODE"; exit 1 }
# 必须 strip + gc-sections：不 strip 时这个探针有 31 MB（静态库的 DWARF 全被拖进来），
# strip 后 3.97 MB。仓库里不该出现一条 31 MB 的产物路径（详见本探针的源码头注释）。
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\bridge_endpoint_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\bridge_endpoint_probe"
Write-Output "LINK2 EXIT $LASTEXITCODE"
Test-Path "$b\bridge_endpoint_probe"

# ---- 第三个探针：bridge/import（把本地会话搬到电脑）----
# 同样必须链整套 core：它要真起 Engine 才有 SessionStore 里的会话可搬，
# 并且要走 /api/bridge/import 的完整路由（cookie + Router 分发 + handler）。
# 链接参数与上一个探针同列，同样固定加 -Wl,-s,--gc-sections
# （bridge_endpoint_probe 不 strip 时实测 31 MB，strip 后 3.97 MB）。
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\bridge_import_probe.cc" -o "$b\bridge_import_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE3 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\bridge_import_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\bridge_import_probe"
Write-Output "LINK3 EXIT $LASTEXITCODE"
Test-Path "$b\bridge_import_probe"

# ---- 第四个探针：bridge/pair + bridge/ticket + bridge/rekey（配对与换票）----
# 同样链整套 core：它要真起 Engine、走完整 /api 路由，并且要用内核自己的
# dlopen ed25519（ed25519.cc 在 dsh_net 里）。
# 对端用 lan-bridge/tools/stand-in-desktop.mjs --no-self-pair：真插件、真 TLS，
# 但不替设备配对，所以配对是探针自己完成的。
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\bridge_pair_probe.cc" -o "$b\bridge_pair_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE4 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\bridge_pair_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\bridge_pair_probe"
Write-Output "LINK4 EXIT $LASTEXITCODE"
Test-Path "$b\bridge_pair_probe"

# ---- 第五个探针：原生 generate_image 工具 + image 设置命名空间 ----
# 不需要外部对端：假生图端点与假模型网关都在探针进程里，用 127.0.0.1 随机端口。
# 但要先确保 dsh_core_engine（含新增的 src/tools/image_gen.cc）编到最新。
& '%USERPROFILE%\AppData\Local\Android\Sdk\cmake\3.22.1\bin\cmake.exe' --build $b --target dsh_core_engine 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Output "LIB5 BUILD FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\image_gen_probe.cc" -o "$b\image_gen_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE5 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\image_gen_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\image_gen_probe"
Write-Output "LINK5 EXIT $LASTEXITCODE"
Test-Path "$b\image_gen_probe"

# ---- 第六个探针：插件工具服务（ctx.tools）
# 不需要外部对端（假模型网关在探针进程里）。要真起 Engine，所以链接参数与上面几个同列。
& '%USERPROFILE%\AppData\Local\Android\Sdk\cmake\3.22.1\bin\cmake.exe' --build $b --target dsh_core_engine 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Output "LIB6 BUILD FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\plugin_tools_probe.cc" -o "$b\plugin_tools_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE6 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\plugin_tools_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\plugin_tools_probe"
Write-Output "LINK6 EXIT $LASTEXITCODE"
Test-Path "$b\plugin_tools_probe"

# ---- 第七个探针：内核内置 PowerShell 7（PwshHosted / fork + dlopen hostfxr）----
# 需要先有 pwsh 运行时目录（tools/pwsh-android/build.ps1 产出的 pwsh-bionic-x64），
# 部署脚本会把它推到 /data/local/tmp/pwsh_probe_home/pwsh。
# 与前面几个探针同列链接整套 core：它要真起 Engine（假网关在本进程里），
# 走完整 /api 路由验证「模型发 tool_call: pwsh -> 内核真跑 PowerShell」。
& '%USERPROFILE%\AppData\Local\Android\Sdk\cmake\3.22.1\bin\cmake.exe' --build $b --target dsh_core_engine 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Output "LIB7 BUILD FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\pwsh_hosted_probe.cc" -o "$b\pwsh_hosted_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE7 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\pwsh_hosted_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\pwsh_hosted_probe"
Write-Output "LINK7 EXIT $LASTEXITCODE"
Test-Path "$b\pwsh_hosted_probe"

# ---- 第八个探针：原版插件 dsh-image-gen 的 generate_image 顶掉原生那条 ----
# 真机上先把原版插件目录推上去（必须保持原版，不许改）：
#   adb push "G:\deepseek harness\dsh-image-gen" /data/local/tmp/dsh-image-gen
# 假模型网关与两个假生图端点都在探针进程里（127.0.0.1 随机端口），不需要外部对端。
# 链接参数与前面几个探针同列：它要真起 Engine、走完整 /api 路由、真装插件。
#
# 本轮新增 [g]/[h]/[i] 三段（图生图 multipart）：
#   [g] 真图生图：generate_image(images:[真 PNG]) -> 插件 FormData/Blob -> 内核
#       multipart -> POST /images/edits。假端点自己解析 multipart 并断言 boundary
#       首尾一致、image[] 带 filename/image-png/PNG 魔数。
#   [h] 蒙版分支：images + mask -> 同一 multipart 里有 mask part（靠 Buffer 的
#       latin1 魔数比较与 readUInt32BE 尺寸比较才走得通）。
#   [i] Buffer 单测：latin1/binary 的 toString、readUInt32BE/16BE/BE 与越界 RangeError。
# 只改 shim 的 JS 也要重配（embed_shims.cmake 在 configure 期内嵌 shim 源码），
# 所以第 8 段开头的 cmake --build 同时负责让新 shim 进 libdsh_pluginhost.a。
& '%USERPROFILE%\AppData\Local\Android\Sdk\cmake\3.22.1\bin\cmake.exe' --build $b --target dsh_core_engine 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Output "LIB8 BUILD FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\image_plugin_probe.cc" -o "$b\image_plugin_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE8 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\image_plugin_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\image_plugin_probe"
Write-Output "LINK8 EXIT $LASTEXITCODE"
Test-Path "$b\image_plugin_probe"

# ---- 第九个探针：session/cancel 真取消 + thinking_format + reasoning cap 修复 ----
# 假模型网关在探针进程里（127.0.0.1 随机端口），不需要外部对端。它有两副面孔：
#   * 普通模式：立刻回完整 SSE，用来抓请求体（[a] thinking_format 三段、[b] cap 修复）；
#   * 慢速模式：先回头，再每 100ms 吐一个 SSE 帧、共 300 帧（约 30 秒），
#     用来证明 session/cancel 是真打断（[c] 取消到 turn/end < 3000ms），
#     而不是「等 30 秒读完」。
# 链接参数与前面几个探针同列：它要真起 Engine、走完整 /api 路由、等 turn/end 落盘。
# 所以第 9 段开头的 cmake --build 也负责把本轮改动的 core/llm/loop 静态库编到最新。
& '%USERPROFILE%\AppData\Local\Android\Sdk\cmake\3.22.1\bin\cmake.exe' --build $b --target dsh_core_engine 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Output "LIB9 BUILD FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\cancel_thinking_probe.cc" -o "$b\cancel_thinking_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE9 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\cancel_thinking_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\cancel_thinking_probe"
Write-Output "LINK9 EXIT $LASTEXITCODE"
Test-Path "$b\cancel_thinking_probe"

# ---- 第十个探针：7 个原版 DSH 插件的兼容性矩阵（安装/编译/载入/apply/工具/槽位/卸载）----
# 真机上先把 7 个插件目录推上去（每个都保持原样，不许改）：
#   adb push "G:\deepseek harness\dsh-chat-preset"                     /data/local/tmp/dsh-chat-preset
#   adb push "G:\deepseek harness\dsh-custom-sysprompt"                /data/local/tmp/dsh-custom-sysprompt
#   adb push "%USERPROFILE%\.dsh\plugins-src\dsh-agenthub"          /data/local/tmp/dsh-agenthub
#   adb push "%USERPROFILE%\.dsh\plugins-src\dsh-lceda"             /data/local/tmp/dsh-lceda
#   adb push "%USERPROFILE%\.dsh\plugins-src\dsh-live-tps"          /data/local/tmp/dsh-live-tps
#   adb push "%USERPROFILE%\.dsh\plugins-src\dsh-session-firstpaint" /data/local/tmp/dsh-session-firstpaint
#   adb push "%USERPROFILE%\.dsh\plugins-src\dsh-thinking-guard"    /data/local/tmp/dsh-thinking-guard
# 假模型网关在探针进程里（127.0.0.1 随机端口），不需要外部对端。
# 它跑两遍：A 原样安装（内核按 package.json 自选入口，= 用户点「安装」的实际结果）；
#           B 宿主入口（副本只改写 package.json 的 main/exports/dsh，.js 源码字节不动）。
# 链接参数与前面几个探针同列：它要真起 Engine、走完整 /api 路由、真装插件、真卸载。
& '%USERPROFILE%\AppData\Local\Android\Sdk\cmake\3.22.1\bin\cmake.exe' --build $b --target dsh_core_engine 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Output "LIB10 BUILD FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\plugin_matrix_probe.cc" -o "$b\plugin_matrix_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE10 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\plugin_matrix_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\plugin_matrix_probe"
Write-Output "LINK10 EXIT $LASTEXITCODE"
Test-Path "$b\plugin_matrix_probe"



# ---- 第十一个探针：ctx.webServer 端到端（插件真挂 HTTP 路由）----
# 三个原版插件（dsh-live-tps / dsh-thinking-guard / dsh-custom-sysprompt）的全部
# 功能都压在 ctx.webServer.register 上。本轮之前它是空桩，所以「界面在、功能死」。
# 这个探针真起 dsh::Server（真 socket、真 cookie 交换），装一个自造插件钉住：
#   (a) 插件里 ctx.webServer 存在且 register 是函数；
#   (b) exact 路由 GET /probe/echo 命中并回 handler 正文；
#   (c) GET /probe/echo/extra 落 404（exact 不做前缀匹配）；
#   (d) prefix 路由命中（且服务是经 ctx.inject(['webServer']) 拿到的）；
#   (e) 卸载后路由消失（再请求 404、路由表清空）；
#   (f) handler 返回 Promise（内 await 100ms）时内核真的等到 settle（响应 >=100ms）；
#   (g) 未带 cookie 仍 401；
#   (h) req.headers 能读到 x-probe: 1 与 host。
# 收尾再装一次真插件 dsh-thinking-guard（B 遍宿主入口），断言它的 /dsh-thinking-guard
# prefix 路由能回 200 —— 这才是「真插件真挂上」的最终验证。
# 真机上先 adb push 这个插件目录（原样，不许改）：
#   adb push "%USERPROFILE%\.dsh\plugins-src\dsh-thinking-guard" /data/local/tmp/dsh-thinking-guard
& '%USERPROFILE%\AppData\Local\Android\Sdk\cmake\3.22.1\bin\cmake.exe' --build $b --target dsh_core_engine 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Output "LIB11 BUILD FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\webserver_probe.cc" -o "$b\webserver_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE11 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\webserver_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\webserver_probe"
Write-Output "LINK11 EXIT $LASTEXITCODE"
Test-Path "$b\webserver_probe"


# ---- 第十二个探针：llm/stream 中间件链（真流式）----
# 桌面 DSH 把 llm/stream 当 waterfall（handler (options, next)）；dsh-thinking-guard
# 的缝合 / 封装 / 去重全挂在这条链上。手机内核此前只登记不驱动（cordis.js 把
# handler 塞进 __dshEvents 就再没人读），插件修复层是死代码。这个探针钉死七件事：
#   (a) handler 只调一次、options.sessionId 与会话 id 一致；
#   (b) options.messages 条数等于内核原始条数；
#   (c) 插件删掉的那条消息真的没进假网关请求体；
#   (d) reasoning-delta 被改写（帧里带【R】）；
#   (e) 真流式：假网关 5 帧 x 100 ms，客户端收帧时间戳必须铺开；
#   (f) 卸载插件后回原路径（思考文本不带【R】）；
#   (g) handler 抛错仍能让本轮成功（有失败日志、流照常收尾）。
# 它真起 Engine + 真起 dsh::Server + WsClient 收 assistant-stream chunk 帧，
# 不需要任何外部对端。
& '%USERPROFILE%\AppData\Local\Android\Sdk\cmake\3.22.1\bin\cmake.exe' --build $b --target dsh_core_engine 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Output "LIB12 BUILD FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\llm_stream_probe.cc" -o "$b\llm_stream_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE12 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\llm_stream_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\llm_stream_probe"
Write-Output "LINK12 EXIT $LASTEXITCODE"
Test-Path "$b\llm_stream_probe"

# ---- 第十三个探针：CommonJS 兄弟模块（cjs_module_probe）----
# 验证 .cjs 具名/默认导出、求值一次、链式 require、CJS 里 require 内建模块、
# 纯 ESM 与 .mjs 不回归、语法坏的 .cjs 给可读错误。
& '%USERPROFILE%\AppData\Local\Android\Sdk\cmake\3.22.1\bin\cmake.exe' --build $b --target dsh_core_engine 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Output "LIB13 BUILD FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\cjs_module_probe.cc" -o "$b\cjs_module_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE13 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\cjs_module_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\cjs_module_probe"
Write-Output "LINK13 EXIT $LASTEXITCODE"
Test-Path "$b\cjs_module_probe"
# ---- 第十四段：node:http（真监听端口）/ node:net.isIP / node:zlib ----
# 三个卡住插件的东西：dsh-agenthub 的 webhook 接收器（node:http）、dsh-lceda 的
# bridge-server（node:http + node:net.isIP）、dsh-session-firstpaint 的 .jsonl.zstd
# 解码（node:zlib，本平台明确不支持 zstd、inflate/gunzip 是真的）。
# 探针自造一个插件，起真 loopback 监听端口并由 C++ 侧用真 TCP 打进去断言 (a)-(k)。
# 链接参数与前面几个探针同列：它要真起 Engine、走完整 plugin/load 与工具分发。
& '%USERPROFILE%\AppData\Local\Android\Sdk\cmake\3.22.1\bin\cmake.exe' --build $b --target dsh_core_engine 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Output "LIB14 BUILD FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\http_module_probe.cc" -o "$b\http_module_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE14 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\http_module_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\http_module_probe"
Write-Output "LINK14 EXIT $LASTEXITCODE"
Test-Path "$b\http_module_probe"

# ---- 第十五段：真插件 dsh-lceda 的 bridge-server 是否真的 listen ----
# node:http / node:net.isIP 补齐后 dsh-lceda 从 load=FAIL 推进到 load=ok/apply=ok，
# 但它真正的价值是 bridge-server.cjs 在 49520 上真的起 HTTP 服务。这个探针复制一份
# 设备上的真插件目录（原样不改）到自己的 home，载入后真 TCP 打它的 /info。
# 前置：adb push "%USERPROFILE%\.dsh\plugins-src\dsh-lceda" /data/local/tmp/dsh-lceda
& '%USERPROFILE%\AppData\Local\Android\Sdk\cmake\3.22.1\bin\cmake.exe' --build $b --target dsh_core_engine 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Output "LIB15 BUILD FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\lceda_bridge_probe.cc" -o "$b\lceda_bridge_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE15 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\lceda_bridge_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\lceda_bridge_probe"
Write-Output "LINK15 EXIT $LASTEXITCODE"
Test-Path "$b\lceda_bridge_probe"

# ---- 第十六段：ctx.systemPrompt（插件改写系统提示）+ agentPresets 只读桩 ----
# dsh-custom-sysprompt 的 apply 里 sub.systemPrompt.section({...}) 是它的全部功能；
# 内核以前没有这个服务，真机上报 TypeError: cannot read property 'section' of undefined。
# 本探针自造三个插件（三段探针段落 / 故意重名 / complete:true），再从假模型网关
# 的请求体里读 messages[0] 的 system 文本，断言：
#   (0) 不装插件时的基线提示（回归基准，改后必须逐字节一致）
#   (a) ctx.systemPrompt 存在且 section 是函数、inject 真拿到服务
#   (b) getSectionOrder 实测 -1000 / 0 / 10200
#   (c)(d)(e) identity 最前、prefix 其次、内核兜底在中、suffix 最后，兜底文案仍在
#   (f) 卸载后探针文本全消失，提示与基线逐字节相同
#   (g) 重名段落报错并点名
#   (h) text 是函数 -> 每次组装重新求值（计数递增）
#   (i) complete:true -> 唯一系统提示（兜底也丢）
#   (j) 真插件 dsh-custom-sysprompt（role=preset）install+compile+load+apply 全过
#       （设备上有 /data/local/tmp/dsh-custom-sysprompt 时才跑）
# 前置：adb push "G:\deepseek harness\dsh-custom-sysprompt" /data/local/tmp/dsh-custom-sysprompt
& '%USERPROFILE%\AppData\Local\Android\Sdk\cmake\3.22.1\bin\cmake.exe' --build $b --target dsh_core_engine 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Output "LIB16 BUILD FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc2 -c "$proj\tools\sysprompt_probe.cc" -o "$b\sysprompt_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE16 FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\sysprompt_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\core\libdsh_core_engine.a" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\src\net\libdsh_net.a" "$b\src\wire\libdsh_wire.a" "$b\src\session\libdsh_session.a" "$b\src\llm\libdsh_llm.a" "$b\src\loop\libdsh_loop.a" "$b\src\tools\libdsh_tools.a" "$b\src\workspace\libdsh_workspace.a" "$b\src\questions\libdsh_questions.a" "$b\src\settings\libdsh_settings.a" "$b\src\schedule\libdsh_schedule.a" "$b\src\plugins\libdsh_plugins.a" "$b\src\foundation\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\sysprompt_probe"
Write-Output "LINK16 EXIT $LASTEXITCODE"
Test-Path "$b\sysprompt_probe"
