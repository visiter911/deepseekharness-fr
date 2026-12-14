<#
.SYNOPSIS
  构建 Android 版 PowerShell 7（宿主程序 + 运行时），产出 pwsh-bionic-<arch>.zip。

.DESCRIPTION
  SPDX-License-Identifier: Apache-2.0
  这一步只做「托管宿主 + 运行时目录」的可复现构建；4 个额外原生库由
  fetch-native-libs.ps1 单独取（两者的产物合并成同一个目录）。

  为什么要 linux-bionic-* RID：见 README.md 第 1 节。
  为什么产物要裁剪：见 README.md 第 4 节（实测 105.95 MB -> 58.24 MB）。

.PARAMETER Rid
  要构建的架构，取值 x64 / arm64（对应 .NET RID linux-bionic-x64 / linux-bionic-arm64）。

.PARAMETER Stage
  构建完把两个 zip 复制到 dsh-flutter/assets/pwsh/（打包 APK 时要的那一步）。
  不加这个开关时产物只留在 tools/pwsh-android/build/ 里，不会污染仓库。

.PARAMETER KeepIntermediate
  保留 obj/ 中间产物（默认保留；publish 需要它做增量）。

.EXAMPLE
  pwsh -File tools/pwsh-android/build.ps1
  pwsh -File tools/pwsh-android/build.ps1 -Stage
#>
#Requires -Version 7.0
param(
    [ValidateSet('x64', 'arm64')]
    [string[]]$Rid = @('x64', 'arm64'),
    [string]$Configuration = 'Release',
    [switch]$Stage,
    # 版本号进 zip 里的 VERSION 文件，安装器据此判断要不要重新解压。
    # 不加这个的话，换了 _pwsh_host.dll 之后 App 仍按旧的 pwsh.installed 标记
    # 认定「已安装」，迟迟用不上新宿主（实测踩过：设备上还是 9 728 字节的旧 dll）。
    [string]$Version = '',
    [string]$Dotnet = 'C:\Program Files\dotnet\dotnet.exe'
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent (Split-Path -Parent $here)
$hostProj = Join-Path $here 'host'
$outRoot = Join-Path $here 'build'
$assetsDir = Join-Path $root 'dsh-flutter/assets/pwsh'

# RID 映射：-Rid 是给人用的短名，.NET 侧一律 linux-bionic-<arch>。
$ridMap = @{ x64 = 'linux-bionic-x64'; arm64 = 'linux-bionic-arm64' }

if (-not (Test-Path $Dotnet)) {
    throw "找不到 dotnet: $Dotnet（用 -Dotnet 指定 .NET SDK 10 的 dotnet.exe）"
}
$sdkVersion = & $Dotnet --version
Write-Host "### .NET SDK $sdkVersion  ($Dotnet)"
Write-Host "### 输出根目录 $outRoot"

New-Item -ItemType Directory -Force -Path $outRoot | Out-Null

function Get-TreeStats([string]$dir) {
    $files = Get-ChildItem -Path $dir -Recurse -File
    $bytes = ($files | Measure-Object Length -Sum).Sum
    if ($null -eq $bytes) { $bytes = 0 }
    return [pscustomobject]@{ Files = $files.Count; Bytes = [int64]$bytes }
}

$summary = @()
foreach ($arch in $Rid) {
    # 变量不能叫 $rid：PowerShell 变量名大小写不敏感，会撞上 param($Rid)
    # 的 ValidateSet 校验（实测报「不是变量 Rid 的有效值」）。
    $runtimeId = $ridMap[$arch]
    $pubDir = Join-Path $outRoot "publish-$runtimeId"
    $finalDir = Join-Path $outRoot "pwsh-bionic-$arch"

    # ---- 1) publish ----
    # 每次都清干净：publish 目录会保留上一次的残留文件，增量判断只看时间戳，
    # 裁剪掉的旧文件不会被自动删除，体积统计就失真。
    Remove-Item -Recurse -Force $pubDir -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $finalDir -ErrorAction SilentlyContinue

    $props = @(
        '-p:RuntimeIdentifier=' + $runtimeId
        '-p:SelfContained=true'
        '-p:InvariantGlobalization=true'
        '-p:PublishReadyToRun=false'
        '-c', $Configuration
    )
    Write-Host ""
    Write-Host "### [$arch] dotnet publish -r $runtimeId"
    & $Dotnet publish (Join-Path $hostProj '_pwsh_host.csproj') @props -o $pubDir
    if ($LASTEXITCODE -ne 0) { throw "publish 失败（$arch，exit $LASTEXITCODE）" }

    $raw = Get-TreeStats $pubDir
    Write-Host ("### [{0}] publish 原始产物：{1} 文件 / {2} MB" -f $arch, $raw.Files, [math]::Round($raw.Bytes / 1MB, 2))

    # ---- 2) 裁剪 ----
    # 删的都是**运行不需要**的：
    #   *.a        mono 组件的静态归档（libmonosgen-2.0.a 一个就 41 MB），
    #              运行时只 dlopen .so，静态库永远用不到；
    #   *.pdb      托管调试符号；
    #   *.xml      IntelliSense 文档；
    #   *.json.map  源映射。
    # 保留清单见 README 第 4 节：libhostfxr.so / libhostpolicy.so / libcoreclr.so /
    # 全部 .dll / runtimeconfig.json / deps.json / 其余 libSystem.*.so。
    Copy-Item -Path $pubDir -Destination $finalDir -Recurse
    Get-ChildItem -Path $finalDir -Recurse -File |
        Where-Object {
            $_.Extension -in @('.a', '.pdb', '.xml') -or $_.Name -like '*.json.map'
        } |
        ForEach-Object { Remove-Item -Force $_.FullName }

    # 卫星资源目录（cs/de/es/...）在 InvariantGlobalization=true 下用不到，
    # SatelliteResourceLanguages=en 已让 publish 不生成；这里再兜一次底，
    # 防止 SDK 版本变了又冒出来。
    Get-ChildItem -Path $finalDir -Directory |
        Where-Object { $_.Name -match '^[a-z]{2}(-[A-Za-z]+)?$' -and $_.Name -ne 'en' } |
        ForEach-Object { Remove-Item -Recurse -Force $_.FullName }

    # ---- 2c) runtimes/unix 里的模块清单必须先搬到 Modules/ ----
    #
    # 这一步踩过坑，必须留着：publish 把 PowerShell 自带模块的**清单**
    # （.psd1）放在 runtimes/unix/lib/net8.0/Modules/ 下，而模块的程序集
    # （Microsoft.PowerShell.Commands.*.dll）在根目录。清单必须落在
    # <dir>/Modules/<模块名>/<模块名>.psd1 才会被自动加载（$PSHOME/Modules
    # 是 PowerShell 默认的搜索根）。之前把 runtimes/ 整个删掉，结果 runspace
    # 能开、变量能算，但 Get-ChildItem / Set-Location / Write-Error 全部
    # "not recognized as a name of a cmdlet" —— 一条内置命令都没有。
    $unixModules = Join-Path $pubDir 'runtimes/unix/lib/net8.0/Modules'
    if (Test-Path $unixModules) {
        $destModules = Join-Path $finalDir 'Modules'
        New-Item -ItemType Directory -Force -Path $destModules | Out-Null
        Copy-Item -Path (Join-Path $unixModules '*') -Destination $destModules -Recurse -Force
        $moduleCount = (Get-ChildItem $destModules -Filter *.psd1 -Recurse | Measure-Object).Count
        Write-Host "### [$arch] 模块清单：$moduleCount 个 .psd1 -> Modules/"
        if ($moduleCount -lt 4) {
            throw "[$arch] 模块清单数量异常（期望 >=4，实际 $moduleCount）"
        }
    } else {
        throw "[$arch] publish 目录里没有 runtimes/unix/lib/net8.0/Modules，无从恢复内置命令"
    }

    # ref/ 是编译期引用程序集（元数据占位，运行时绝不能加载），删。
    # runtimes/ 在 2c 之后就没用了（win/ 那半边本来与 Android 无关），删。
    foreach ($junk in @('ref', 'runtimes', 'cs', 'de', 'es', 'fr', 'it', 'ja', 'ko', 'pl', 'pt-BR', 'ru', 'tr', 'zh-Hans', 'zh-Hant')) {
        $p = Join-Path $finalDir $junk
        if (Test-Path $p) { Remove-Item -Recurse -Force $p }
    }

    $trimmed = Get-TreeStats $finalDir
    Write-Host ("### [{0}] 裁剪后：{1} 文件 / {2} MB" -f $arch, $trimmed.Files, [math]::Round($trimmed.Bytes / 1MB, 2))

    # ---- 2b) 合并 4 个额外原生库 ----
    # 由 fetch-native-libs.ps1 产出到同一个目录（它也可以在 publish 之前先跑，
    # 那样会被上面的 Remove-Item 清掉；所以耦合顺序写死在 build.ps1 末尾调用它）。
    # 4 个库替换/新增的内容见 README 第 3 节。
    $fetch = Join-Path $here 'fetch-native-libs.ps1'
    if (Test-Path $fetch) {
        & $fetch -Rid $arch -OutDir $outRoot | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "fetch-native-libs.ps1 失败（$arch，exit $LASTEXITCODE）" }
    } else {
        Write-Host "### 警告：找不到 fetch-native-libs.ps1，zip 里将缺少 OpenSSL 3 / libpsl-native / libc++_shared"
    }

    $merged = Get-TreeStats $finalDir
    Write-Host ("### [{0}] 合并原生库后：{1} 文件 / {2} MB" -f $arch, $merged.Files, [math]::Round($merged.Bytes / 1MB, 2))

    # 必备件自检：缺任何一个，内核里 hostfxr 或托管侧就跑不起来。
    $required = @('libhostfxr.so', 'libhostpolicy.so', 'libcoreclr.so',
                  '_pwsh_host.dll', '_pwsh_host.deps.json', '_pwsh_host.runtimeconfig.json',
                  'libssl.so', 'libssl.so.3', 'libcrypto.so', 'libcrypto.so.3',
                  'libpsl-native.so', 'libc++_shared.so',
                  'Modules/Microsoft.PowerShell.Management/Microsoft.PowerShell.Management.psd1',
                  'Modules/Microsoft.PowerShell.Utility/Microsoft.PowerShell.Utility.psd1',
                  'Modules/Microsoft.PowerShell.Host/Microsoft.PowerShell.Host.psd1',
                  'Modules/Microsoft.PowerShell.Security/Microsoft.PowerShell.Security.psd1')
    $missing = @()
    foreach ($name in $required) {
        if (-not (Test-Path (Join-Path $finalDir $name))) { $missing += $name }
    }
    if ($missing.Count -gt 0) {
        throw "裁剪后缺少必备文件：$($missing -join ', ')（$arch）"
    }

    # ---- 3) 打 zip ----
    # 用 Compress-Archive 而不是外部 zip：Windows 上一定有，且保留 UTF-8 名。
    # 注意它会把**目录**本身也写进条目（pwsh-bionic-x64/... 前缀），
    # 这正是解压侧想要的：Flutter 里按前缀剥离即可。
    #
    # 解压前先写一个 VERSION 文件到产物目录：安装器把它读出来和
    # pwsh.installed 里的旧值比较，不一致就重新解压。没有它的话，换了宿主
    # 之后 App 仍按旧标记认定「已安装」，新宿主永远上不了设备（实测踩过：
    # 设备上仍是 9 728 字节的旧 _pwsh_host.dll）。
    $versionFile = Join-Path $finalDir 'VERSION'
    $ver = if ($Version) { $Version } else {
        # 默认版本 = 宿主 dll 的 sha256 前 12 位 + 构建时间，保证每次重建都不同。
        $dll = Join-Path $finalDir '_pwsh_host.dll'
        $sha = if (Test-Path $dll) { (Get-FileHash $dll -Algorithm SHA256).Hash.Substring(0, 12) } else { 'nohost' }
        "$sha-$(Get-Date -Format 'yyyyMMddHHmm')"
    }
    Set-Content -Path $versionFile -Value $ver -Encoding utf8NoBOM
    Write-Host ("### [{0}] VERSION={1}" -f $arch, $ver)

    $zipPath = Join-Path $outRoot "pwsh-bionic-$arch.zip"
    Remove-Item -Force $zipPath -ErrorAction SilentlyContinue
    Compress-Archive -Path $finalDir -DestinationPath $zipPath -CompressionLevel Optimal
    $zipMb = [math]::Round((Get-Item $zipPath).Length / 1MB, 2)
    Write-Host ("### [{0}] zip：{1} MB -> {2}" -f $arch, $zipMb, $zipPath)

    $summary += [pscustomobject]@{
        Arch = $arch
        Rid = $runtimeId
        RawFiles = $raw.Files
        RawMb = [math]::Round($raw.Bytes / 1MB, 2)
        TrimFiles = $merged.Files
        TrimMb = [math]::Round($merged.Bytes / 1MB, 2)
        ZipMb = $zipMb
        Zip = $zipPath
    }

    # ---- 4) 可选：放进 App 资源目录 ----
    if ($Stage) {
        New-Item -ItemType Directory -Force -Path $assetsDir | Out-Null
        Copy-Item -Force $zipPath (Join-Path $assetsDir "pwsh-bionic-$arch.zip")
        Write-Host "### [$arch] 已复制到 $assetsDir"
    }
}

Write-Host ""
Write-Host "=== 构建结果 ==="
$summary | Format-Table Arch, Rid, RawFiles, RawMb, TrimFiles, TrimMb, ZipMb -AutoSize | Out-String | Write-Host
if ($Stage) {
    Write-Host "已放进 dsh-flutter/assets/pwsh/：$((Get-ChildItem $assetsDir -Filter *.zip).Count) 个 zip"
} else {
    Write-Host "产物在 $outRoot；要进 APK 请加 -Stage（或手工复制到 dsh-flutter/assets/pwsh/）"
}
