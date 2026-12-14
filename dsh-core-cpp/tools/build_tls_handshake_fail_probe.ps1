$ErrorActionPreference = 'Stop'
$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-android-x64'
$inc = @("-I$proj\include", "-I$proj\src\core\include", "-I$proj\src\wire\include", "-I$proj\src\session\include", "-I$proj\src\settings\include", "-I$proj\src\llm\include")
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc -c "$proj\tools\tls_handshake_fail_probe.cc" -o "$b\tls_handshake_fail_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$b\tls_handshake_fail_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" "$b\src\foundation\libdsh_foundation.a" "-Wl,--end-group" -lz -ldl -lm -o "$b\tls_handshake_fail_probe"
Write-Output "LINK EXIT $LASTEXITCODE"
Test-Path "$b\tls_handshake_fail_probe"
