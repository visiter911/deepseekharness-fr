$ErrorActionPreference = 'Stop'
# src/account/probe/build_probe.ps1 -- NDK cross-compile of the account endpoint probe.
#
# Compiles only the translation units the probe needs (account/endpoints.cc plus
# foundation json.cc / status.cc), the same discipline as the sibling probes: it never
# touches any build-* directory and never runs a full CMake build.
#
# Usage: pwsh -NoProfile -File src/account/probe/build_probe.ps1
$ndk = 'C:\Users\cheny\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = 'C:\Users\cheny\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$proj = 'G:\deepseekharness_promote\dsh-core-cpp'
$out = Join-Path $proj 'build-android-x64\k-account-stub'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$target = Join-Path $out 'account_endpoint_probe'
$args = @(
  '--target=x86_64-linux-android24',
  ('--sysroot=' + $sysroot),
  '-O2', '-std=c++20', '-Wall', '-Wextra', '-fPIE', '-pie', '-static-libstdc++',
  ('-I' + $proj + '\include'),
  ('-I' + $proj + '\src\account\include'),
  ($proj + '\src\account\probe\account_endpoint_probe.cc'),
  ($proj + '\src\account\endpoints.cc'),
  ($proj + '\src\foundation\json.cc'),
  ($proj + '\src\foundation\status.cc'),
  '-o', $target
)
& $ndk @args
if ($LASTEXITCODE -ne 0) { Write-Output "PROBE COMPILE FAILED $LASTEXITCODE"; exit 1 }
Write-Output "PROBE BUILD OK -> $target"
