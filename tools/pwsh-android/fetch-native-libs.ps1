<#
.SYNOPSIS
  从 Termux 官方仓库取 PowerShell 在 bionic 上必需的 4 个额外原生库。

.DESCRIPTION
  SPDX-License-Identifier: Apache-2.0

  为什么需要这 4 个库（实测，缺一个就崩）：
    1) libssl.so / libcrypto.so  —— .NET 的 System.Security.Cryptography.Native.OpenSsl
       在静态构造里就要解析 OpenSSL 符号；Android 自带的是 BoringSSL，
       没有 a2d_ASN1_OBJECT（llvm-nm -D 计数 0），于是 SIGABRT。
       必须用 OpenSSL 3.x；且 **libssl.so / libcrypto.so 无版本名副本与
       .so.3 必须同时存在**（实测只留其中一种就 SIGABRT）。
    2) libpsl-native.so  —— PSSysLogProvider 的静态构造里 DllNotFoundException。
       .NET 官方 linux-bionic 产物里那个 libpsl-native.so 是给 glibc 编的
       （NEEDED 是 libstdc++.so.6 / libc.so.6，Android 上根本没有），必须换
       Termux 那份（NEEDED 只有 libc++_shared.so / libdl.so / libc.so）。
    3) libc++_shared.so   —— 上面那份 Termux libpsl-native 的依赖。

  来源（Termux main 仓库，路径已实测存在）：
    https://packages.termux.dev/apt/termux-main/pool/main/o/openssl/openssl_1:3.6.5_<arch>.deb
    https://packages.termux.dev/apt/termux-main/pool/main/libp/libpsl-native/libpsl-native_700.0.1_<arch>.deb
    https://packages.termux.dev/apt/termux-main/pool/main/libc/libc++/libc++_30_<arch>.deb

  解包只用本机 Windows 自带的 tar.exe（它认 ar 归档，也能读 xz），
  不引入 7-Zip / ar 依赖。只取需要的成员，不整包解 —— 整包解会撞上
  Windows 路径里 libssl.so 这类无扩展名的文件（实测 "Invalid argument"）。

.PARAMETER Rid
  目标架构，x64 / arm64。

.PARAMETER OutDir
  输出目录，默认 tools/pwsh-android/build/pwsh-bionic-<arch>。

.EXAMPLE
  pwsh -File tools/pwsh-android/fetch-native-libs.ps1
  pwsh -File tools/pwsh-android/fetch-native-libs.ps1 -Rid arm64
#>
#Requires -Version 7.0
param(
    [ValidateSet('x64', 'arm64')]
    [string[]]$Rid = @('x64', 'arm64'),
    [string]$OutDir = '',
    [string]$CacheDir = ''
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($CacheDir)) { $CacheDir = Join-Path $here 'build/debs' }
if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = Join-Path $here 'build' }

# Termux 的架构名：x86_64 / aarch64（不是 .NET 的 x64 / arm64）。
$termuxArch = @{ x64 = 'x86_64'; arm64 = 'aarch64' }

# 每个架构取哪三个包。版本号钉死：换掉必须重跑第 3 步的模拟器验证。
$packages = @(
    @{ Id = 'openssl';       Ver = '1:3.6.5';   Dir = 'o/openssl' },           # 冒号是 Termux 版本号的一部分
    @{ Id = 'libpsl-native'; Ver = '700.0.1';   Dir = 'libp/libpsl-native' },
    @{ Id = 'libc++';        Ver = '30';        Dir = 'libc/libc++' }
)

$baseUrl = 'https://packages.termux.dev/apt/termux-main/pool/main'
New-Item -ItemType Directory -Force -Path $CacheDir | Out-Null

function Get-Deb([string]$id, [string]$ver, [string]$dir, [string]$arch) {
    $fileName = "$($id)_$($ver)_$($arch).deb"
    $path = Join-Path $CacheDir $fileName
    if (Test-Path $path) {
        # 只校验大小非零：Termux 的索引里没有 sha256 清单可用（那是 Packages 文件里的字段，
        # 而 dists/ 的 Packages 在本环境取不到），所以不假装做完整性校验。
        if ((Get-Item $path).Length -gt 0) {
            Write-Host "### 缓存命中 $fileName"
            return $path
        }
    }
    $url = "$baseUrl/$dir/$fileName"
    Write-Host "### 下载 $url"
    Invoke-WebRequest -Uri $url -OutFile $path -UseBasicParsing
    if ((Get-Item $path).Length -le 0) { throw "下载得到空文件：$url" }
    return $path
}

# 从 deb 里取某个成员：先 tar 解出 data.tar.*，再按成员路径取单文件。
# 为什么要挑成员而不是整包解：Windows 上 libssl.so（无扩展名）会触发
# "Invalid argument"，整包解直接失败（实测见 README 第 3 节）。
function Extract-Member([string]$debPath, [string]$memberInData, [string]$workDir) {
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $workDir | Out-Null
    Push-Location $workDir
    try {
        & tar -xf $debPath 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "解 deb 失败：$debPath" }
        $dataTar = Get-ChildItem -Filter 'data.tar.*' | Select-Object -First 1
        if ($null -eq $dataTar) { throw "deb 里没有 data.tar.*：$debPath" }
        & tar -xf $dataTar.FullName $memberInData 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "取成员失败：$memberInData（$debPath）" }
        $local = Join-Path $workDir ($memberInData -replace '^\./', '')
        if (-not (Test-Path $local)) { throw "成员落地后不存在：$local" }
        return $local
    } finally {
        Pop-Location
    }
}

$results = @()
foreach ($arch in $Rid) {
    $ta = $termuxArch[$arch]
    $target = Join-Path $OutDir "pwsh-bionic-$arch"
    New-Item -ItemType Directory -Force -Path $target | Out-Null
    Write-Host ""
    Write-Host "=== [$arch] 原生库 -> $target ==="

    $workRoot = Join-Path $CacheDir "work-$arch"

    # ---- openssl：两个 .so.3 + 两个无版本名副本 ----
    $opensslDeb = Get-Deb 'openssl' '1:3.6.5' 'o/openssl' $ta
    $sslMember = './data/data/com.termux/files/usr/lib/libssl.so.3'
    $cryptoMember = './data/data/com.termux/files/usr/lib/libcrypto.so.3'
    $ssl = Extract-Member $opensslDeb $sslMember (Join-Path $workRoot 'openssl-ssl')
    $crypto = Extract-Member $opensslDeb $cryptoMember (Join-Path $workRoot 'openssl-crypto')
    foreach ($pair in @(@($ssl, 'libssl.so.3', 'libssl.so'), @($crypto, 'libcrypto.so.3', 'libcrypto.so'))) {
        $src, $versioned, $plain = $pair
        Copy-Item -Force $src (Join-Path $target $versioned)
        # 无版本名副本是 .NET 的 CryptoNative 按 "libssl.so" 裸名 dlopen 时用的；
        # 与 .so.3 同时存在时动态器按 SONAME 命中同一个映射，不会重复加载。
        Copy-Item -Force $src (Join-Path $target $plain)
    }
    Write-Host ("### [{0}] libssl.so.3 {1} KB + libcrypto.so.3 {2} KB（各带无版本名副本）" -f $arch,
                [math]::Round((Get-Item $ssl).Length / 1KB), [math]::Round((Get-Item $crypto).Length / 1KB))

    # ---- libpsl-native（覆盖 .NET 自带那份给 glibc 编的）----
    $pslDeb = Get-Deb 'libpsl-native' '700.0.1' 'libp/libpsl-native' $ta
    $psl = Extract-Member $pslDeb './data/data/com.termux/files/usr/lib/libpsl-native.so' (Join-Path $workRoot 'psl')
    Copy-Item -Force $psl (Join-Path $target 'libpsl-native.so')
    Write-Host ("### [{0}] libpsl-native.so {1} KB（替换 .NET 自带的 glibc 版）" -f $arch, [math]::Round((Get-Item $psl).Length / 1KB))

    # ---- libc++_shared（上一条的依赖）----
    $cxxDeb = Get-Deb 'libc++' '30' 'libc/libc++' $ta
    $cxx = Extract-Member $cxxDeb './data/data/com.termux/files/usr/lib/libc++_shared.so' (Join-Path $workRoot 'libcxx')
    Copy-Item -Force $cxx (Join-Path $target 'libc++_shared.so')
    Write-Host ("### [{0}] libc++_shared.so {1} KB" -f $arch, [math]::Round((Get-Item $cxx).Length / 1KB))

    # ---- 结果自检 ----
    $names = @('libssl.so', 'libssl.so.3', 'libcrypto.so', 'libcrypto.so.3', 'libpsl-native.so', 'libc++_shared.so')
    $rows = foreach ($n in $names) {
        $p = Join-Path $target $n
        [pscustomobject]@{
            Name = $n
            Exists = (Test-Path $p)
            KB = if (Test-Path $p) { [math]::Round((Get-Item $p).Length / 1KB) } else { 0 }
        }
    }
    $missing = $rows | Where-Object { -not $_.Exists }
    if ($missing.Count -gt 0) { throw "[$arch] 缺少：$($missing.Name -join ', ')" }
    $rows | Format-Table -AutoSize | Out-String | Write-Host

    $extraBytes = ($rows | Measure-Object KB -Sum).Sum * 1KB
    Write-Host ("### [{0}] 4 类原生库合计未压缩 {1} MB" -f $arch, [math]::Round($extraBytes / 1MB, 2))
    $results += [pscustomobject]@{ Arch = $arch; TermuxArch = $ta; MergedMb = [math]::Round($extraBytes / 1MB, 2) }
}

Write-Host ""
Write-Host "=== 原生库结果 ==="
$results | Format-Table -AutoSize | Out-String | Write-Host
Write-Host "下一步：pwsh -File tools/pwsh-android/build.ps1（重新打包含原生库的 zip）"
