$ErrorActionPreference = 'Stop'
# 构建并运行 provider headers 单测（纯头文件逻辑，无外部依赖）。
#
# 为什么用 NDK clang 而不是 MSVC：本机 VS 18 只有编译器本体，
# 没有 Windows SDK，cl.exe 找不到 <cstdio> 等标准头（实测 C1083）。
# 而 NDK 的 clang 自带完整 sysroot，可直接交叉编译并在模拟器上跑。
$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$root = '%REPO_ROOT%\dsh-core-cpp'
$exe = Join-Path $root 'build-android-x64\provider_headers_tests'
& $ndk --target=x86_64-linux-android24 -O1 -std=c++20 -fPIE -pie -static-libstdc++ -w "-I$root\include" "-I$root\src\llm\include" -o $exe "$root\tests\provider_headers_tests.cc"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }
$adb = '%USERPROFILE%\AppData\Local\Android\Sdk\platform-tools\adb.exe'
& $adb push $exe /data/local/tmp/ 2>&1 | Select-Object -Last 1
& $adb shell chmod 755 /data/local/tmp/provider_headers_tests
& $adb shell /data/local/tmp/provider_headers_tests 2>&1 | Select-Object -Last 6
Write-Output "RUN EXIT $LASTEXITCODE"
