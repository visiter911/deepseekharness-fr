# tools\build_answer_e2e_probe.ps1 -- build src\questions\probe\answer_endpoint_e2e_probe.cc (real device, x86_64).
#
# Why it links from build-android-x64\k-userq-answer\ instead of the live archive
# tree: several agents rebuild libdsh_*.a concurrently, so a link that reads
# build-android-x64\src\**\libdsh_*.a can capture a half-written or stale archive
# and fail with bogus undefined symbols (k-probe-rest hit AssistantStream::BlockEnd).
# The private directory holds a snapshot of all 14 archives taken at one instant,
# plus freshly compiled engine.cc.o / endpoints.cc.o (which carry this task's
# userQuestions/answer wiring). Re-run the snapshot step below if the tree is stable.
#
# Usage:
#   pwsh -File tools\build_answer_e2e_probe.ps1
#   adb -s emulator-5554 push build-android-x64\answer_endpoint_e2e_probe /data/local/tmp/
#   adb -s emulator-5554 shell chmod 755 /data/local/tmp/answer_endpoint_e2e_probe
#   adb -s emulator-5554 shell /data/local/tmp/answer_endpoint_e2e_probe
$ErrorActionPreference = 'Stop'
$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-android-x64'
$priv = Join-Path $b 'k-userq-answer'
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
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -w @inc -c "$proj\src\questions\probe\answer_endpoint_e2e_probe.cc" -o "$priv\answer_endpoint_e2e_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie "$priv\answer_endpoint_e2e_probe.o" "-Wl,-s" "-Wl,--gc-sections" "-Wl,--start-group" "$priv\libdsh_core_engine.a" "$priv\libdsh_pluginhost.a" "$priv\libdsh_net.a" "$priv\libdsh_wire.a" "$priv\libdsh_session.a" "$priv\libdsh_llm.a" "$priv\libdsh_loop.a" "$priv\libdsh_tools.a" "$priv\libdsh_workspace.a" "$priv\libdsh_questions.a" "$priv\libdsh_settings.a" "$priv\libdsh_schedule.a" "$priv\libdsh_plugins.a" "$priv\libdsh_foundation.a" "$b\third_party\quickjs\libquickjs.a" "-Wl,--end-group" -lz -ldl -lm -o "$priv\answer_endpoint_e2e_probe"
Write-Output "LINK EXIT $LASTEXITCODE"
if (Test-Path "$priv\answer_endpoint_e2e_probe") {
  Copy-Item "$priv\answer_endpoint_e2e_probe" "$b\answer_endpoint_e2e_probe" -Force
  Get-Item "$b\answer_endpoint_e2e_probe" | Select-Object Name,Length,LastWriteTime | Format-Table -AutoSize
}
