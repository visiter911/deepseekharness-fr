$ErrorActionPreference = 'Stop'
$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-android-x64'
$inc = @("-I$proj\include","-I$proj\src\pluginhost\include","-I$proj\src\pluginhost","-I$proj\third_party\quickjs","-I$b\src\pluginhost\shims_generated")
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w @inc "$proj\tools\shim_boot_probe.cc" "-Wl,--start-group" "$b\src\pluginhost\libdsh_pluginhost.a" "$b\third_party\quickjs\libquickjs.a" "$b\src\foundation\libdsh_foundation.a" "-Wl,--end-group" -lz -lm -o "$b\shim_boot_probe"
Write-Output "EXIT $LASTEXITCODE"
