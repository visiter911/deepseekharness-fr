param([switch]$Run)
$ErrorActionPreference = 'Stop'
# tools/build_fs_shape_probe.ps1 -- 构建 task-53 验收探针 fs_shape_probe（真机/模拟器）。
#
# 为什么不进 CMakeLists：那是多 agent 共享文件（本轮被 idle_timeout_probe 占用），
# 本探针只要能复现即可，故独立成脚本。
# 用法：pwsh -File tools/build_fs_shape_probe.ps1 [-Run]
# 产物：build-android-x64/fs_shape_probe
$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$adb = '%USERPROFILE%\AppData\Local\Android\Sdk\platform-tools\adb.exe'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-android-x64'
$repo = '%REPO_ROOT%'

# 随机 hunk 用例的期望值由原版 diff@9.0.0 + computeHunkDiffs 现场生成，
# 不把生成结果提交进源码树（.inc 落在 build 目录）。
& node (Join-Path $repo '_diff_random_cases.cjs') | Out-File -Encoding utf8 (Join-Path $b 'fs_diff_random_cases.inc')
if ($LASTEXITCODE -ne 0) { Write-Output "GEN CASES FAILED $LASTEXITCODE"; exit 1 }

& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O1 -std=c++20 -fPIE -pie -static-libstdc++ -w "-I$proj\include" "-I$proj\src\tools\include" "-I$b" "$proj\tools\fs_shape_probe.cc" "$proj\src\tools\fs_tools.cc" "$proj\src\foundation\json.cc" "$proj\src\foundation\status.cc" "$proj\src\foundation\bytes.cc" "$proj\src\foundation\net_posix.cc" -o "$b\fs_shape_probe"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }
Write-Output "BUILD OK -> $b\fs_shape_probe"

if ($Run) {
  & $adb push "$b\fs_shape_probe" /data/local/tmp/ 2>&1 | Select-Object -Last 1
  & $adb shell chmod 755 /data/local/tmp/fs_shape_probe
  & $adb shell rm -rf /data/local/tmp/fs_probe_ws
  & $adb shell /data/local/tmp/fs_shape_probe /data/local/tmp/fs_probe_ws 2>&1
  Write-Output "RUN EXIT $LASTEXITCODE"
}
