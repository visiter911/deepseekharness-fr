$ErrorActionPreference = 'Stop'
# src/skills/probe/build_probe.ps1 -- NDK cross-compile of the skills probe.
#
# 编译单元：skills/discovery.cc + skills/skill_tool.cc + foundation 的 json.cc /
# status.cc / bytes.cc + wire/router.cc（探针要跑真实 Router 断言 skills/list 的
# args 形状），与 k-prompt-accuracy/build.ps1 同一套 NDK 参数
# （x86_64-linux-android24、-std=c++20、-O2、static-libstdc++）。
# 不跑全量 CMake：并行任务正在改 engine.cc / endpoints.cc。
#
# 用法：pwsh -NoProfile -File src/skills/probe/build_probe.ps1
$ndk = 'C:\Users\cheny\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = 'C:\Users\cheny\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$proj = 'G:\deepseekharness_promote\dsh-core-cpp'
$out = Join-Path $proj 'build-android-x64\k-skills'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$target = Join-Path $out 'skills_probe'
$inc = @(
  ('-I' + $proj + '\include'),
  ('-I' + $proj + '\src\skills\include'),
  ('-I' + $proj + '\src\wire\include')
)
$sources = @(
  ("$proj\src\skills\probe\skills_probe.cc"),
  ("$proj\src\skills\discovery.cc"),
  ("$proj\src\skills\skill_tool.cc"),
  ("$proj\src\foundation\json.cc"),
  ("$proj\src\foundation\status.cc"),
  ("$proj\src\foundation\bytes.cc"),
  ("$proj\src\wire\router.cc")
)
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -Wall -Wextra -fPIE -pie -static-libstdc++ @inc @sources -o $target
if ($LASTEXITCODE -ne 0) { Write-Output "PROBE COMPILE FAILED $LASTEXITCODE"; exit 1 }
Write-Output "PROBE BUILD OK -> $target"
