$ErrorActionPreference = 'Stop'
# tools/build_signature_probe.ps1 -- task-92 (reasoning signature full chain) e2e probe.
# Probe source: tools/signature_probe.cc (protocol-level cases live in tools/anthropic_probe.cc).
# ASCII only (PowerShell 5.1 reads BOM-less UTF-8 as ANSI; Chinese comments break parsing).
# Compiles the four changed translation units here and links them BEFORE the shared
# static archives, so this build neither depends on nor mutates the multi-agent
# shared libdsh_*.a. scratch-k-signature/libdsh_core_engine_sig.a is a private copy
# with our engine.cc.o swapped in.
$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$ar  = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\llvm-ar.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-android-x64'
$s = Join-Path $b 'scratch-k-signature'
New-Item -ItemType Directory -Force -Path $s | Out-Null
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
$common = @('--target=x86_64-linux-android24', "--sysroot=$sysroot", '-O2', '-std=c++20', '-fPIE', '-pie', '-static-libstdc++', '-w')

& $ndk @common @inc -c "$proj\tools\signature_probe.cc" -o "$s\signature_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE PROBE FAILED $LASTEXITCODE"; exit 1 }
& $ndk @common @inc -c "$proj\src\llm\anthropic.cc" -o "$s\anthropic.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE ANTHROPIC FAILED $LASTEXITCODE"; exit 1 }
& $ndk @common @inc -c "$proj\src\loop\assistant_stream.cc" -o "$s\assistant_stream.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE ASSISTANT_STREAM FAILED $LASTEXITCODE"; exit 1 }
& $ndk @common @inc -c "$proj\src\loop\agent_loop.cc" -o "$s\agent_loop.cc.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE AGENT_LOOP FAILED $LASTEXITCODE"; exit 1 }
& $ndk @common @inc -c "$proj\src\core\engine.cc" -o "$s\engine.cc.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE ENGINE FAILED $LASTEXITCODE"; exit 1 }

$src = Join-Path $b 'src\core\libdsh_core_engine.a'
$dst = Join-Path $s 'libdsh_core_engine_sig.a'
Copy-Item -Path $src -Destination $dst -Force
& $ar d $dst engine.cc.o | Out-Null
& $ar r $dst "$s\engine.cc.o" | Out-Null
Write-Output "AR EXIT $LASTEXITCODE"

$objs = @("$s\signature_probe.o", "$s\anthropic.o", "$s\assistant_stream.o", "$s\agent_loop.cc.o", "$s\engine.cc.o")
$libs = @(
  $dst,
  (Join-Path $b 'src\pluginhost\libdsh_pluginhost.a'),
  (Join-Path $b 'src\net\libdsh_net.a'),
  (Join-Path $b 'src\wire\libdsh_wire.a'),
  (Join-Path $b 'src\session\libdsh_session.a'),
  (Join-Path $b 'src\llm\libdsh_llm.a'),
  (Join-Path $b 'src\loop\libdsh_loop.a'),
  (Join-Path $b 'src\tools\libdsh_tools.a'),
  (Join-Path $b 'src\workspace\libdsh_workspace.a'),
  (Join-Path $b 'src\questions\libdsh_questions.a'),
  (Join-Path $b 'src\settings\libdsh_settings.a'),
  (Join-Path $b 'src\schedule\libdsh_schedule.a'),
  (Join-Path $b 'src\plugins\libdsh_plugins.a'),
  (Join-Path $b 'src\foundation\libdsh_foundation.a'),
  (Join-Path $b 'third_party\quickjs\libquickjs.a')
)
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ @objs "-Wl,-s,--gc-sections" "-Wl,--start-group" @libs "-Wl,--end-group" -lz -ldl -lm -o "$s\signature_probe"
Write-Output "LINK EXIT $LASTEXITCODE"
Test-Path "$s\signature_probe"
