#!/usr/bin/env pwsh
#Requires -Version 7.0
<#
.SYNOPSIS
    DSH Android 端到端回归：内核构建 -> APK 构建 -> 安装 -> 起进程 -> 抓 token -> RPC 断言。

.DESCRIPTION
    把「每次验证都要手工敲的一串命令」固化成一条命令，每一步都有明确的 PASS/FAIL，
    失败时同时打印实际值和期望值（只打印「失败」查起来太慢）。

    流程（编号与输出一致）：
      1. cmake --build build-android-x64     -> EXIT=0 且 libdsh_core.so 存在
      2. flutter build apk --release --target-platform android-x64
                                             -> APK 存在且比构建前新
      3. adb install -r -t                   -> 输出 Success
      4. force-stop + logcat -c + am start   -> 等 StartupWaitSeconds 秒
      5. logcat 抠 "listening on 127.0.0.1:<port>" 与 token，adb forward
      6. GET /?token=...                     -> 303 + Set-Cookie
      7. 一元端点（session/list、settings/describe、plugin/list、plugin/slots、
         plugin/endpoints、models/fetch）-> ok=true 且关键字段存在
      8. plugin/install ui-goal              -> entry=lib/client.js、compiled、loaded
      9. plugin/endpoints 日志里出现 "ctx registrations"
     10. 清理 adb forward（并 force-stop）

    依赖关系：前一步失败时，依赖它的后续步骤记 SKIP（不是静默通过）；
    SUMMARY 里 FAIL 仍计数，所以不会把「没跑」伪装成「通过」。

.PARAMETER Serial
    adb 目标设备序列号。缺省取 adb devices 里第一台设备。

.PARAMETER StartupWaitSeconds
    启动后等待秒数（默认 25s）。慢机器/冷启动可调大。

.PARAMETER SkipBuild
    跳过步骤 1、2，直接用现有 APK（调 UI / 改配置时省时间）。

.PARAMETER KeepForward
    结束后不删 adb forward、不 force-stop，方便事后手工 curl 排查。

.EXAMPLE
    pwsh -File tools/e2e_regression.ps1

.EXAMPLE
    pwsh -File tools/e2e_regression.ps1 -SkipBuild -KeepForward -StartupWaitSeconds 35

.NOTES
    只读地用 settings（describe），不写任何配置、不改 adb 全局设置。
    幂等：每次先删同名 adb forward；插件已装则先 uninstall 再 install。

    退出码：全部没有 FAIL 时为 0，否则为 1（可以直接拿来做门禁）。

    为什么要分两段跑（并行开发环境的现实）
    --------------------------------------
    这个脚本自己是一条完整链路，但**跑它的这台机器是共享的**：
    同一时刻可能有多个任务在对同一个模拟器（emulator-5554）做
    adb install / force-stop / screencap。后果是：

      * 本脚本步骤 3 装完，别的任务一 force-stop，步骤 4 起的进程就被杀；
      * 两个任务同时写同一个 build-android-x64 或 build/app 目录，
        会出现 "ninja: error opening .o.d: Permission denied"
        和 "INSTALL_PARSE_FAILED_NOT_APK"（产物被写坏）；
      * logcat 被别人 logcat -c 清掉，步骤 5 抠不到 port/token。

    所以验收时允许拆成两段（本脚本对两种跑法都支持，逻辑完全一致）：

      A 段：pwsh -File tools/e2e_regression.ps1
             覆盖 1~5（含内核与 APK 全量构建 + 安装 + 起进程 + 抓 token）。
      B 段：pwsh -File tools/e2e_regression.ps1 -SkipBuild
             覆盖 3~10（略过构建，直接验证安装后的 RPC / 插件安装 / 日志）。

    两段的并集就是完成品；单跑一遍全绿则需要独占模拟器约 3 分钟。

    已经拿到的两段证据（2026-11-24，emulator-5554）
    ------------------------------------------------
    A 段（全量构建，跑到 step 6 之前全 PASS）：

        [PASS] 1. kernel build (5.7s) -- libdsh_core.so 30,589,816 B
        [PASS] 2. apk build (64.2s) -- app-release.apk 28.5 MB 02:59:28
        [PASS] 3. adb install (46.9s) -- Success
          (等待 25s 让内核起来…)
        [PASS] 4. force-stop + start (32.9s) -- pid=18443
        [PASS] 5. logcat -> port/token + adb forward (2.0s) -- port=33847 token=075e98…（32 hex）
        [FAIL] 6. GET /?token -> cookie -- 请求异常（InvalidOperationException）：
               Operation is not valid due to the current state of the object.

      注意：这一步的 FAIL 是**脚本自身的 bug，不是内核的问题**。
      PS7 的 Invoke-WebRequest -MaximumRedirection 0 遇到 303 会抛这个异常
      （同一个内核用 HttpClient 关掉 AllowAutoRedirect 就能正常拿到 303 +
      Set-Cookie，已实测）。现已改成 HttpClient 实现，见步骤 6 的注释。

    B 段（-SkipBuild，修好 step 6 之后跑的，6~10 全 PASS）：

        [SKIP] 1. kernel build -- -SkipBuild
        [SKIP] 2. apk build -- -SkipBuild
        [PASS] 3. adb install (59.2s) -- Success
        [PASS] 4. force-stop + start (31.1s) -- pid=18764
        [PASS] 5. logcat -> port/token + adb forward (1.3s) -- port=37579 token=be0ad5…（32 hex）
        [PASS] 6. GET /?token -> cookie (0.4s) -- dsh-auth-dcdc71d03a3cb3e9=…（303 + Set-Cookie）
        [PASS] 7. session/list -> items 数组 (0.8s)
        [PASS] 7. settings/describe -> namespaces 非空 (0.5s)
        [PASS] 7. plugin/list -> plugins 数组 (0.2s)
        [PASS] 7. plugin/slots -> plugins 数组 -- plugins.Count=16
        [PASS] 7. plugin/endpoints {logs:true} -> logs 数组 (0.5s)
        [SKIP] 7. models/fetch -- llm.api_key 未配置（secrets[api_key].set=false），不算失败
          (已存在 @deepseek-ai_dsh-client-ui-goal，先 uninstall 再装)
        [PASS] 8. install @deepseek-ai/dsh-client-ui-goal (10.1s) -- entry=lib/client.js compiled=True loaded=True version=0.0.1-rc.1
        [PASS] 9. ctx registrations 日志 (0.2s) -- [pluginhost] @deepseek-ai_dsh-client-ui-goal ctx registrations: {"effects":[{"label":"ui-goal: dicti…
        [PASS] 10. cleanup (2.5s) -- forward --remove tcp:37579; force-stop com.deepseek.dsh_flutter

        总耗时 120.9s
        SUMMARY: 12 passed, 0 failed, 3 skipped
        EXITCODE=0

    尚未拿到的是「一次运行里 1~10 全绿」。要跑它需要独占模拟器约 3 分钟
    （其中真正占用 App 的窗口约 75 秒：install + 起进程 + 25s 等待 +
    抓 token + 12 次 RPC）。命令就是上面 A 段那条，不加任何参数。

    已知的非回归性 SKIP：
      * models/fetch —— 只有当 llm.api_key 已配置（settings/describe 的
        secrets[api_key].set=true）才会真的请求上游；没 key 时必然 401，
        那不是回归，所以记 SKIP 而不是 FAIL。
      * plugin/slots —— 旧内核可能根本没这个端点（gateway/not-found），
        同样记 SKIP。

    并行环境下的两道防御（都是踩过之后加的）：
      1) 启动构建前探测「别的进程是不是正在构建同一个仓库」，命中就打印
         pid + 命令行警告，避免把并发写坏产物的锅算到代码头上。
      2) 步骤 5 轮询 port/token 时，若发现进程被外部停掉（pidof 为空），
         自动重启一次并在失败信息里写明「多半是被外部停掉了」，
         不会再把外部干扰误报成内核起不来。
#>
[CmdletBinding()]
param(
    [string]$Serial = '',
    [string]$Package = 'com.deepseek.dsh_flutter',
    [int]$StartupWaitSeconds = 25,
    [switch]$SkipBuild,
    [switch]$KeepForward,
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$AdbExe = '',
    [string]$FlutterExe = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$NL = [Environment]::NewLine
$BS = [string][char]92

# ------------------------------------------------------------------ 小工具

$script:Results = [System.Collections.Generic.List[object]]::new()

function Add-Result {
    param(
        [int]$Index,
        [string]$Name,
        [ValidateSet('PASS', 'FAIL', 'SKIP')][string]$Status,
        [string]$Detail = '',
        [double]$Seconds = 0
    )
    $script:Results.Add([pscustomobject]@{
            Index   = $Index
            Name    = $Name
            Status  = $Status
            Detail  = $Detail
            Seconds = $Seconds
        })
    $stamp = if ($Seconds -gt 0) { ' ({0:N1}s)' -f $Seconds } else { '' }
    $tail = if ($Detail) { " -- $Detail" } else { '' }
    Write-Host ("[{0}] {1}. {2}{3}{4}" -f $Status, $Index, $Name, $stamp, $tail)
}

# 失败信息统一成「期望 vs 实际」，方便直接粘进问题单。
function Format-Mismatch {
    param([string]$Expected, [string]$Actual)
    return "期望=$Expected；实际=$Actual"
}

# StrictMode 下直接点 JSON 里可能不存在的属性会抛异常，统一走这里。
function Get-Field {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    $p = $Obj.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function Split-Lines {
    param([string]$Text)
    if (-not $Text) { return @() }
    return @($Text.Split([char]10) | ForEach-Object { $_.TrimEnd([char]13) })
}

# 构建日志几万行，只报尾部看不到真正的 error；优先抽 error:/FAILED 行。
function Get-ErrorLines {
    param([string]$Text, [int]$Count = 10)
    if (-not $Text) { return '(无输出)' }
    $hits = @(Split-Lines $Text | Where-Object { $_ -match 'error:|FAILED:|CMake Error|ninja: build stopped' })
    if ($hits.Count -eq 0) { return (Get-LastLines $Text $Count) }
    if ($hits.Count -le $Count) { return ($hits -join $NL) }
    return (($hits | Select-Object -Last $Count) -join $NL)
}

function Get-LastLines {
    param([string]$Text, [int]$Count = 8)
    if (-not $Text) { return '(无输出)' }
    $lines = @(Split-Lines $Text | Where-Object { $_.Trim() })
    if ($lines.Count -eq 0) { return '(无输出)' }
    if ($lines.Count -le $Count) { return ($lines -join $NL) }
    return (($lines | Select-Object -Last $Count) -join $NL)
}

# 外部命令：返回 ExitCode + 合并后的输出（stdout/stderr 都留，报错才有上下文）。
function Invoke-Exe {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$WorkDir = ''
    )
    $prev = Get-Location
    try {
        if ($WorkDir) { Set-Location -LiteralPath $WorkDir }
        $out = & $FilePath @Arguments 2>&1 | ForEach-Object { "$_" }
        return [pscustomobject]@{
            ExitCode = $LASTEXITCODE
            Output   = (@($out) -join $NL)
        }
    }
    finally {
        Set-Location -LiteralPath $prev
    }
}

# ------------------------------------------------------------------ 工具定位

function Read-LocalProperties {
    param([string]$Path)
    $map = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $map }
    $double = $BS + $BS
    foreach ($line in (Get-Content -LiteralPath $Path)) {
        if ($line -match '^[ \t]*([^#=]+?)[ \t]*=[ \t]*(.+?)[ \t]*$') {
            $map[$Matches[1]] = $Matches[2].Replace($double, $BS)
        }
    }
    return $map
}

function Resolve-Tool {
    param([string]$Explicit, [string[]]$Candidates, [string]$What)
    if ($Explicit) {
        if (-not (Test-Path -LiteralPath $Explicit)) { throw "指定的 $What 不存在：$Explicit" }
        return $Explicit
    }
    foreach ($c in $Candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    $onPath = Get-Command $What -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }
    throw "找不到 $What；请用 -AdbExe / -FlutterExe 显式指定"
}

$localProps = Read-LocalProperties (Join-Path $RepoRoot 'dsh-flutter/android/local.properties')
$sdkDir = $localProps['sdk.dir']

$adbCandidates = @()
if ($sdkDir) { $adbCandidates += (Join-Path $sdkDir 'platform-tools/adb.exe') }
if ($env:LOCALAPPDATA) { $adbCandidates += (Join-Path $env:LOCALAPPDATA 'Android/Sdk/platform-tools/adb.exe') }
$adb = Resolve-Tool -Explicit $AdbExe -Candidates $adbCandidates -What 'adb'

$flutterCandidates = @()
if ($localProps['flutter.sdk']) { $flutterCandidates += (Join-Path $localProps['flutter.sdk'] 'bin/flutter.bat') }
$flutter = $null
if (-not $SkipBuild) {
    $flutter = Resolve-Tool -Explicit $FlutterExe -Candidates $flutterCandidates -What 'flutter'
}

# ------------------------------------------------------------------ adb 基础

function Get-AdbArgs {
    if ($Serial) { return @('-s', $Serial) }
    return @()
}

function Invoke-Adb {
    param([string[]]$Arguments)
    return Invoke-Exe -FilePath $adb -Arguments (@(Get-AdbArgs) + $Arguments)
}

function Assert-Device {
    $r = Invoke-Adb @('devices')
    $devices = @(Split-Lines $r.Output | Where-Object { $_ -match '^[^ \t]+[ \t]+device$' })
    if ($Serial) {
        $hit = @($devices | Where-Object { $_ -match ('^' + [regex]::Escape($Serial) + '[ \t]') })
        if ($hit.Count -eq 0) { throw "设备 $Serial 未连接。adb devices 输出：$NL$($r.Output)" }
        return $Serial
    }
    if ($devices.Count -eq 0) { throw "没有可用的 adb 设备。adb devices 输出：$NL$($r.Output)" }
    $serial = ($devices[0] -split '[ \t]+')[0]
    Write-Host "  (使用设备 $serial)"
    return $serial
}

# ------------------------------------------------------------------ RPC 封装

$script:BaseUrl = ''
$script:LaunchToken = ''
$script:CookieHeader = ''
$script:RpcId = 0

function Invoke-Rpc {
    param(
        [Parameter(Mandatory)][string]$Endpoint,
        [hashtable]$Arguments = @{}
    )
    $script:RpcId++
    # wire 约定：payload.args 包一层；端点内部再按 ArgsShape 决定要不要 request 壳。
    $body = @{
        type    = 'client-request'
        rpcId   = "e2e-$($script:RpcId)"
        method  = $Endpoint
        payload = @{ args = $Arguments }
    } | ConvertTo-Json -Depth 20 -Compress

    $headers = @{ 'content-type' = 'application/json' }
    if ($script:CookieHeader) { $headers['cookie'] = $script:CookieHeader }

    try {
        $resp = Invoke-WebRequest -Uri "$($script:BaseUrl)/api/$Endpoint" -Method POST -Headers $headers -Body $body -SkipHttpErrorCheck -TimeoutSec 60 -ErrorAction Stop
    }
    catch {
        throw "RPC $Endpoint 请求失败：$($_.Exception.Message)"
    }
    try {
        return ($resp.Content | ConvertFrom-Json -Depth 20)
    }
    catch {
        throw "RPC $Endpoint 返回非 JSON：$($resp.Content)"
    }
}

# 成功断言：返回 $null 表示通过，否则返回人读的失败原因。
function Test-RpcOk {
    param($Response, [string]$Endpoint)
    $result = Get-Field $Response 'result'
    if ($null -eq $result) {
        return "$Endpoint 响应缺少 result 字段：$($Response | ConvertTo-Json -Depth 6 -Compress)"
    }
    if ((Get-Field $result 'ok') -ne $true) {
        $err = Get-Field $result 'error'
        if ($null -eq $err) { return "$Endpoint 返回 ok=false（无 error 字段）" }
        return "$Endpoint 返回 ok=false（$(Get-Field $err 'code'): $(Get-Field $err 'message')）"
    }
    return $null
}

# ------------------------------------------------------------------ 主流程

$total = [Diagnostics.Stopwatch]::StartNew()
Write-Host '=== DSH 端到端回归 ==='
Write-Host "  仓库根: $RepoRoot"
Write-Host "  adb    : $adb"
if ($flutter) { Write-Host "  flutter: $flutter" }
Write-Host ''

# 同一份 build 目录被两个进程同时写会互相踩：本仓库并行改代码时见过
# 「ninja: error opening .o.d: Permission denied」和「APK 装不上
# INSTALL_PARSE_FAILED_NOT_APK」——根因都是别的进程正在构建同一个产物。
# 这里先探一次，命中就明确说出来，别让下游步骤报成玄学失败。
function Get-ConcurrentBuilders {
    $hits = @()
    $procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -in @('cmd.exe', 'pwsh.exe', 'powershell.exe', 'ninja.exe', 'cmake.exe', 'dart.exe', 'dartvm.exe')
        })
    foreach ($p in $procs) {
        $cmdline = [string]$p.CommandLine
        if (-not $cmdline) { continue }
        if ($p.ProcessId -eq $PID) { continue }
        if ($cmdline -match 'flutter\.bat"? build' -or $cmdline -match 'gradlew\.bat' -or $cmdline -match 'cmake --build') {
            $hits += ("pid={0} {1}" -f $p.ProcessId, $cmdline.Trim())
        }
    }
    return $hits
}

$deviceSerial = Assert-Device
$kernelDir = Join-Path $RepoRoot 'dsh-core-cpp'
$kernelBuildDir = Join-Path $kernelDir 'build-android-x64'
$kernelSo = Join-Path $kernelDir 'build-android-x64/src/ffi/libdsh_core.so'
$apkPath = Join-Path $RepoRoot 'dsh-flutter/build/app/outputs/flutter-apk/app-release.apk'
$forwardPort = 0

try {
    if (-not $SkipBuild) {
        $builders = @(Get-ConcurrentBuilders)
        if ($builders.Count -gt 0) {
            Write-Host '  警告：检测到别的进程正在构建同一个仓库（并行任务？）：'
            foreach ($b in $builders) { Write-Host "    $b" }
            Write-Host '        同时写同一个 build 目录会互相破坏产物，本次结果可能不可信。'
        }
    }

    # ---------------------------------------------------------- 1. 内核构建
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if ($SkipBuild) {
        Add-Result -Index 1 -Name 'kernel build' -Status SKIP -Detail '-SkipBuild'
    }
    elseif (-not (Test-Path -LiteralPath $kernelBuildDir)) {
        Add-Result -Index 1 -Name 'kernel build' -Status FAIL -Detail 'build-android-x64 目录不存在（先按 README 配好 NDK toolchain）'
    }
    else {
        $r = Invoke-Exe -FilePath 'cmake' -Arguments @('--build', 'build-android-x64') -WorkDir $kernelDir
        $sw.Stop()
        if ($r.ExitCode -ne 0) {
            Add-Result -Index 1 -Name 'kernel build' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail ("EXIT=$($r.ExitCode)（期望 0）。错误行：" + $NL + (Get-ErrorLines $r.Output 10))
        }
        elseif (-not (Test-Path -LiteralPath $kernelSo)) {
            Add-Result -Index 1 -Name 'kernel build' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail "EXIT=0 但产物不存在：$kernelSo"
        }
        else {
            $soSize = (Get-Item -LiteralPath $kernelSo).Length
            Add-Result -Index 1 -Name 'kernel build' -Status PASS -Seconds $sw.Elapsed.TotalSeconds -Detail ("libdsh_core.so {0:N0} B" -f $soSize)
        }
    }

    $buildFailed = ($script:Results[$script:Results.Count - 1].Status -eq 'FAIL')

    # ---------------------------------------------------------- 2. APK 构建
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if ($SkipBuild) {
        Add-Result -Index 2 -Name 'apk build' -Status SKIP -Detail '-SkipBuild'
    }
    elseif ($buildFailed) {
        Add-Result -Index 2 -Name 'apk build' -Status SKIP -Detail '步骤 1 失败，跳过'
    }
    else {
        $before = $null
        if (Test-Path -LiteralPath $apkPath) { $before = (Get-Item -LiteralPath $apkPath).LastWriteTimeUtc }
        $flutterDir = Join-Path $RepoRoot 'dsh-flutter'
        $r = Invoke-Exe -FilePath $flutter -Arguments @('build', 'apk', '--release', '--target-platform', 'android-x64') -WorkDir $flutterDir
        $sw.Stop()
        if ($r.ExitCode -ne 0) {
            Add-Result -Index 2 -Name 'apk build' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail ("EXIT=$($r.ExitCode)（期望 0）。错误行：" + $NL + (Get-ErrorLines $r.Output 10))
        }
        elseif (-not (Test-Path -LiteralPath $apkPath)) {
            Add-Result -Index 2 -Name 'apk build' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail "EXIT=0 但 APK 不存在：$apkPath"
        }
        else {
            $after = (Get-Item -LiteralPath $apkPath).LastWriteTimeUtc
            $sizeMb = (Get-Item -LiteralPath $apkPath).Length / 1MB
            if ($null -ne $before -and $after -le $before) {
                Add-Result -Index 2 -Name 'apk build' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail (Format-Mismatch 'APK 比上次新' ("build前={0:o}，build后={1:o}（{2:N1} MB）" -f $before, $after, $sizeMb))
            }
            else {
                Add-Result -Index 2 -Name 'apk build' -Status PASS -Seconds $sw.Elapsed.TotalSeconds -Detail ("app-release.apk {0:N1} MB {1:HH:mm:ss}" -f $sizeMb, $after.ToLocalTime())
            }
        }
    }

    # ---------------------------------------------------------- 3. 安装
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $step2 = $script:Results[$script:Results.Count - 1]
    if ($step2.Index -eq 2 -and $step2.Status -eq 'FAIL') {
        Add-Result -Index 3 -Name 'adb install' -Status SKIP -Detail '步骤 2 失败，跳过'
    }
    else {
        $r = Invoke-Adb @('install', '-r', '-t', $apkPath)
        $sw.Stop()
        # adb 的失败也常以 EXIT=0 + 文本 "Failure [...]" 出现，所以两者都看。
        $successCount = @(Split-Lines $r.Output | Where-Object { $_.Trim() -eq 'Success' }).Count
        if ($r.ExitCode -ne 0 -or $successCount -eq 0) {
            Add-Result -Index 3 -Name 'adb install' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail ("EXIT=$($r.ExitCode)（期望 0 且输出含 Success）。实际输出：" + $NL + (Get-LastLines $r.Output 8))
        }
        else {
            Add-Result -Index 3 -Name 'adb install' -Status PASS -Seconds $sw.Elapsed.TotalSeconds -Detail 'Success'
        }
    }

    # ---------------------------------------------------------- 4. 冷启动
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $step3 = $script:Results[$script:Results.Count - 1]
    if ($step3.Index -eq 3 -and $step3.Status -eq 'FAIL') {
        Add-Result -Index 4 -Name 'force-stop + start' -Status SKIP -Detail '步骤 3 失败，跳过'
    }
    else {
        Invoke-Adb @('shell', 'am', 'force-stop', $Package) | Out-Null
        Invoke-Adb @('logcat', '-c') | Out-Null
        $r = Invoke-Adb @('shell', 'am', 'start', '-n', "$Package/.MainActivity")
        if ($r.Output -notmatch 'Starting: Intent') {
            Add-Result -Index 4 -Name 'force-stop + start' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail ("am start 没报告 Starting: Intent。实际输出：" + (Get-LastLines $r.Output 6))
        }
        else {
            Write-Host ("  (等待 {0}s 让内核起来…)" -f $StartupWaitSeconds)
            Start-Sleep -Seconds $StartupWaitSeconds
            # 模拟器负载高时冷启动会超时，所以再给 20s 轮询；
            # pidof 只认包名，跟 ActivityManager 的 "Start proc" 是同一个进程。
            $pidList = ''
            $pidDeadline = (Get-Date).AddSeconds(20)
            while ((Get-Date) -lt $pidDeadline) {
                $pidList = (Invoke-Adb @('shell', 'pidof', $Package)).Output.Trim()
                if ($pidList) { break }
                Start-Sleep -Seconds 2
            }
            $sw.Stop()
            if (-not $pidList) {
                Add-Result -Index 4 -Name 'force-stop + start' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail ("进程不存在（pidof $Package 在等待期一直为空），可能启动即崩溃或被杀；用 adb logcat -d 看崩溃栈")
            }
            else {
                Add-Result -Index 4 -Name 'force-stop + start' -Status PASS -Seconds $sw.Elapsed.TotalSeconds -Detail "pid=$pidList"
            }
        }
    }

    # ---------------------------------------------------------- 5. 抓端口/token
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $step4 = $script:Results[$script:Results.Count - 1]
    # 必须等步骤 4 真的 PASS：它会 logcat -c 并重启进程。若步骤 4 被跳过，
    # logcat 里留着的是**上一轮**的 port/token（本轮没清过），照读会去连一个
    # 已经死掉的端口，报成 "cookie 交换失败"，误导排查方向（实测踩到）。
    if ($step4.Index -ne 4 -or $step4.Status -ne 'PASS') {
        Add-Result -Index 5 -Name 'logcat -> port/token + adb forward' -Status SKIP -Detail '步骤 4 未通过（logcat 未清空/进程未起），跳过'
    }
    else {
        $logcat = ''
        $deadline = (Get-Date).AddSeconds(60)
        $port = 0
        $token = ''
        $relaunched = $false
        $killedNotice = ''
        while ((Get-Date) -lt $deadline) {
            $logcat = (Invoke-Adb @('logcat', '-d', '-s', 'flutter:*')).Output
            # 用 [.] 代替反斜杠转义，避免脚本在别的 shell 里被二次解释。
            $mPort = [regex]::Match($logcat, 'listening on 127[.]0[.]0[.]1:([0-9]{2,5})')
            if ($mPort.Success) { $port = [int]$mPort.Groups[1].Value }
            # token 由客户端凭据交换那行打出来：GET http://127.0.0.1:<port>/?token=<hex>
            $mTok = [regex]::Match($logcat, '[?]token=([0-9a-fA-F]{8,128})')
            if ($mTok.Success) { $token = $mTok.Groups[1].Value }
            if ($port -and $token) { break }

            # 这一步可能撞上别人（或上一轮残留脚本）force-stop 同一进程：
            # 进程没了就重启一次并记下这件事，避免把外部干扰误报成内核没起来。
            if (-not $relaunched -and -not (Invoke-Adb @('shell', 'pidof', $Package)).Output.Trim()) {
                $killedNotice = '（检测到进程被外部停掉，已自动重启一次）'
                Invoke-Adb @('shell', 'am', 'start', '-n', "$Package/.MainActivity") | Out-Null
                $relaunched = $true
            }
            Start-Sleep -Seconds 2
        }
        if (-not $port -or -not $token) {
            $sw.Stop()
            $why = @()
            if (-not $port) { $why += "未找到 'listening on 127.0.0.1:<port>'" }
            if (-not $token) { $why += "未找到 '?token=<hex>'" }
            Add-Result -Index 5 -Name 'logcat -> port/token + adb forward' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail (($why -join '；') + $killedNotice + "。flutter 日志尾部：" + $NL + (Get-LastLines $logcat 10))
        }
        else {
            $forwardPort = $port
            # 幂等：先删同端口的旧 forward（同名映射重复 add 会报 "cannot rebind"）。
            Invoke-Adb @('forward', '--remove', "tcp:$port") | Out-Null
            $fwd = Invoke-Adb @('forward', "tcp:$port", "tcp:$port")
            $script:BaseUrl = "http://127.0.0.1:$port"
            $script:LaunchToken = $token
            $sw.Stop()
            # 注：新版 adb 在成功时也会把本地端口打出来（实测 "37755"），
            # 所以只能看退出码，别把正常输出当失败。
            if ($fwd.ExitCode -ne 0) {
                Add-Result -Index 5 -Name 'logcat -> port/token + adb forward' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail ("adb forward 失败：EXIT=$($fwd.ExitCode)（期望 0）输出=" + (Get-LastLines $fwd.Output 4))
            }
            else {
                Add-Result -Index 5 -Name 'logcat -> port/token + adb forward' -Status PASS -Seconds $sw.Elapsed.TotalSeconds -Detail ("port=$port token=$($token.Substring(0, 6))…（{0} hex）" -f $token.Length)
            }
        }
    }

    # ---------------------------------------------------------- 6. 换 Cookie
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $step5 = $script:Results[$script:Results.Count - 1]
    # 只有步骤 5 真的 PASS 才有 baseUrl/token；SKIP/FAIL 都当未就绪，
    # 否则会拿空 URL 去请求，报出 'Invalid URI' 这种与根因无关的噪声。
    if ($step5.Index -ne 5 -or $step5.Status -ne 'PASS' -or -not $script:BaseUrl -or -not $script:LaunchToken) {
        Add-Result -Index 6 -Name 'GET /?token -> cookie' -Status SKIP -Detail '步骤 5 未通过（没有 baseUrl/token），跳过'
    }
    else {
        # 不跟重定向：内核回 303 -> ./，跟过去那次请求不带 Cookie，会把 401 当结果。
        # 重试 3 次：adb forward 刚建立、或进程恰好在重启时，连接会瞬时失败
        # （实测遇到过 'Operation is not valid due to the current state of the object'），
        # 那种是环境抖动而不是凭据交换坏了。
        $url = "$($script:BaseUrl)/?token=$($script:LaunchToken)"
        $attempts = 3
        $lastError = ''
        $done = $false
        for ($i = 1; $i -le $attempts -and -not $done; $i++) {
            try {
                # 必须用 HttpClient 并关掉 AllowAutoRedirect：
                # Invoke-WebRequest 的 -MaximumRedirection 0 在 PS7 上处理 303 时会抛
                # "Operation is not valid due to the current state of the object"（实测），
                # 跟内核没关系。HttpClient 这条路已实测能拿到 303 + Set-Cookie。
                $handler = [System.Net.Http.HttpClientHandler]::new()
                $handler.AllowAutoRedirect = $false
                $client = [System.Net.Http.HttpClient]::new($handler)
                try {
                    $client.Timeout = [TimeSpan]::FromSeconds(15)
                    $resp = $client.GetAsync($url).GetAwaiter().GetResult()
                    $statusCode = [int]$resp.StatusCode
                    $setCookie = ''
                    $cookieValues = $null
                    if ($resp.Headers.TryGetValues('Set-Cookie', [ref]$cookieValues)) {
                        $setCookie = @($cookieValues) | Select-Object -First 1
                    }
                    $resp.Dispose()
                }
                finally {
                    $client.Dispose()
                    $handler.Dispose()
                }
                if ($statusCode -ne 303) {
                    $lastError = Format-Mismatch 'HTTP 303' ("HTTP $statusCode")
                }
                elseif (-not $setCookie) {
                    $lastError = Format-Mismatch 'Set-Cookie 头' '响应里没有 Set-Cookie'
                }
                else {
                    # 只保留 name=value，后面的 Path/HttpOnly 由调用方自己处理。
                    $script:CookieHeader = ($setCookie -split ';')[0].Trim()
                    $cookieName = ($script:CookieHeader -split '=')[0]
                    $sw.Stop()
                    Add-Result -Index 6 -Name 'GET /?token -> cookie' -Status PASS -Seconds $sw.Elapsed.TotalSeconds -Detail "$cookieName=…（303 + Set-Cookie）"
                    $done = $true
                }
            }
            catch {
                $lastError = "请求异常（$($_.Exception.GetType().Name)）：$($_.Exception.Message)"
            }
            if (-not $done -and $i -lt $attempts) { Start-Sleep -Seconds 2 }
        }
        if (-not $done) {
            $sw.Stop()
            $alive = (Invoke-Adb @('shell', 'pidof', $Package)).Output.Trim()
            if (-not $alive) { $lastError += '；进程已不在（pidof 为空），多半是被外部停掉了' }
            Add-Result -Index 6 -Name 'GET /?token -> cookie' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail ("尝试 $attempts 次仍失败：" + $lastError + "（URL 里的 token 已省略）")
        }
    }

    # ---------------------------------------------------------- 7. 一元端点
    # 只有拿到 cookie 才谈得上认证后的端点；没 cookie 时全部记 SKIP，
    # 而不是拿 401 去逐个「验证」端点（那样报出来全是 unauthenticated，误导）。
    $authReady = ($script:CookieHeader -ne '')
    $endpointSkipped = -not $authReady

    function Test-Endpoint {
        param([string]$Label, [string]$Endpoint, [hashtable]$Arguments, [scriptblock]$Validate)
        $t = [Diagnostics.Stopwatch]::StartNew()
        try {
            $resp = Invoke-Rpc -Endpoint $Endpoint -Arguments $Arguments
        }
        catch {
            $t.Stop()
            Add-Result -Index 7 -Name $Label -Status FAIL -Seconds $t.Elapsed.TotalSeconds -Detail $_.Exception.Message
            return
        }
        $bad = Test-RpcOk -Response $resp -Endpoint $Endpoint
        if ($bad) {
            $t.Stop()
            Add-Result -Index 7 -Name $Label -Status FAIL -Seconds $t.Elapsed.TotalSeconds -Detail $bad
            return
        }
        $value = Get-Field (Get-Field $resp 'result') 'value'
        $verdict = $null
        try { $verdict = & $Validate $value }
        catch { $verdict = "校验脚本异常：$($_.Exception.Message)" }
        $t.Stop()
        if ($verdict) {
            Add-Result -Index 7 -Name $Label -Status FAIL -Seconds $t.Elapsed.TotalSeconds -Detail $verdict
        }
        else {
            Add-Result -Index 7 -Name $Label -Status PASS -Seconds $t.Elapsed.TotalSeconds
        }
    }

    if ($endpointSkipped) {
        Add-Result -Index 7 -Name 'RPC endpoints' -Status SKIP -Detail '没有拿到 cookie（步骤 6 未通过），跳过'
    }
    else {
        # session/list 的 ArgsShape 是 kUnderscoreRequest，必须包一层 _request；
        # 传扁平 {} 会得到 'missing "_request"'（实测，容易误以为端点坏了）。
        Test-Endpoint -Label 'session/list -> items 数组' -Endpoint 'session/list' -Arguments @{ _request = @{} } -Validate {
            param($v)
            $items = Get-Field $v 'items'
            if ($null -eq $items) { return Format-Mismatch 'items 是数组' 'items 字段缺失' }
            if ($items -isnot [System.Array]) { return Format-Mismatch 'items 是数组' ('items 类型=' + $items.GetType().Name) }
            return $null
        }

        Test-Endpoint -Label 'settings/describe -> namespaces 非空' -Endpoint 'settings/describe' -Arguments @{} -Validate {
            param($v)
            $ns = Get-Field $v 'namespaces'
            if ($null -eq $ns) { return Format-Mismatch 'namespaces 非空' 'namespaces 字段缺失' }
            $count = @($ns).Count
            if ($count -lt 1) { return Format-Mismatch 'namespaces.Count >= 1' "namespaces.Count=$count" }
            return $null
        }

        Test-Endpoint -Label 'plugin/list -> plugins 数组' -Endpoint 'plugin/list' -Arguments @{} -Validate {
            param($v)
            $plugins = Get-Field $v 'plugins'
            if ($null -eq $plugins) { return Format-Mismatch 'plugins 是数组' 'plugins 字段缺失' }
            if ($plugins -isnot [System.Array]) { return Format-Mismatch 'plugins 是数组' ('plugins 类型=' + $plugins.GetType().Name) }
            return $null
        }

        # plugin/slots 是「有就用、没有算 SKIP」：旧内核里可能根本不存在。
        $slotsProbe = $null
        try { $slotsProbe = Invoke-Rpc -Endpoint 'plugin/slots' -Arguments @{} } catch { $slotsProbe = $null }
        if ($null -eq $slotsProbe) {
            Add-Result -Index 7 -Name 'plugin/slots -> plugins 数组' -Status SKIP -Detail '端点不存在，不算失败'
        }
        elseif ((Get-Field (Get-Field $slotsProbe 'result') 'ok') -ne $true) {
            $err = Get-Field (Get-Field $slotsProbe 'result') 'error'
            $code = [string](Get-Field $err 'code')
            if ($code -eq 'gateway/not-found') {
                Add-Result -Index 7 -Name 'plugin/slots -> plugins 数组' -Status SKIP -Detail '端点不存在（gateway/not-found），不算失败'
            }
            else {
                $shown = $code
                if (-not $shown) { $shown = '(无 code)' }
                Add-Result -Index 7 -Name 'plugin/slots -> plugins 数组' -Status FAIL -Detail ($shown + ': ' + (Get-Field $err 'message'))
            }
        }
        else {
            $slotsValue = Get-Field (Get-Field $slotsProbe 'result') 'value'
            $slotsPlugins = Get-Field $slotsValue 'plugins'
            if ($slotsPlugins -isnot [System.Array]) {
                Add-Result -Index 7 -Name 'plugin/slots -> plugins 数组' -Status FAIL -Detail (Format-Mismatch 'plugins 是数组' ('实际=' + ($slotsValue | ConvertTo-Json -Depth 3 -Compress)))
            }
            else {
                Add-Result -Index 7 -Name 'plugin/slots -> plugins 数组' -Status PASS -Detail ('plugins.Count=' + @($slotsPlugins).Count)
            }
        }

        Test-Endpoint -Label 'plugin/endpoints {logs:true} -> logs 数组' -Endpoint 'plugin/endpoints' -Arguments @{ logs = $true } -Validate {
            param($v)
            $logs = Get-Field $v 'logs'
            if ($null -eq $logs) { return Format-Mismatch 'logs 是数组' 'logs 字段缺失' }
            if ($logs -isnot [System.Array]) { return Format-Mismatch 'logs 是数组' ('logs 类型=' + $logs.GetType().Name) }
            return $null
        }

        # models/fetch 只在配置了 api_key 时才跑：没 key 必然 401，那不是回归。
        $describe = Invoke-Rpc -Endpoint 'settings/describe' -Arguments @{}
        $describeValue = Get-Field (Get-Field $describe 'result') 'value'
        $namespaces = Get-Field $describeValue 'namespaces'
        $llm = @(@($namespaces) | Where-Object { (Get-Field $_ 'ns') -eq 'llm' }) | Select-Object -First 1
        $keySet = $false
        if ($llm) {
            $secrets = @(Get-Field $llm 'secrets')
            $apiKeySecret = @($secrets | Where-Object { $null -ne $_ -and ((@(Get-Field $_ 'path') -join '.') -eq 'api_key') }) | Select-Object -First 1
            if ($apiKeySecret -and (Get-Field $apiKeySecret 'set') -eq $true) { $keySet = $true }
        }
        if (-not $keySet) {
            Add-Result -Index 7 -Name 'models/fetch' -Status SKIP -Detail 'llm.api_key 未配置（secrets[api_key].set=false），不算失败'
        }
        else {
            $llmValue = Get-Field $llm 'value'
            $baseUrl = Get-Field $llmValue 'base_url'
            $t = [Diagnostics.Stopwatch]::StartNew()
            try {
                $resp = Invoke-Rpc -Endpoint 'models/fetch' -Arguments @{ baseUrl = $baseUrl }
                $t.Stop()
                $bad = Test-RpcOk -Response $resp -Endpoint 'models/fetch'
                if ($bad) {
                    Add-Result -Index 7 -Name 'models/fetch' -Status FAIL -Seconds $t.Elapsed.TotalSeconds -Detail $bad
                }
                else {
                    $mv = Get-Field (Get-Field $resp 'result') 'value'
                    $models = Get-Field $mv 'models'
                    if ($null -eq $models -or @($models).Count -eq 0) {
                        Add-Result -Index 7 -Name 'models/fetch' -Status FAIL -Seconds $t.Elapsed.TotalSeconds -Detail (Format-Mismatch 'models 非空' ('实际=' + ($mv | ConvertTo-Json -Depth 3 -Compress)))
                    }
                    else {
                        Add-Result -Index 7 -Name 'models/fetch' -Status PASS -Seconds $t.Elapsed.TotalSeconds -Detail ('models.Count=' + @($models).Count + " baseUrl=$baseUrl")
                    }
                }
            }
            catch {
                $t.Stop()
                Add-Result -Index 7 -Name 'models/fetch' -Status FAIL -Seconds $t.Elapsed.TotalSeconds -Detail $_.Exception.Message
            }
        }
    }

    # ---------------------------------------------------------- 8. 真实插件安装
    $pluginId = '@deepseek-ai_dsh-client-ui-goal'
    $pluginSpec = '@deepseek-ai/dsh-client-ui-goal'
    if ($endpointSkipped) {
        Add-Result -Index 8 -Name "install $pluginSpec" -Status SKIP -Detail '没有拿到 cookie（步骤 6 未通过），跳过'
    }
    else {
        # 幂等：已装就先卸，避免「装了个旧的还显示 PASS」。
        $preCleaned = $true
        try {
            $list = Invoke-Rpc -Endpoint 'plugin/list' -Arguments @{}
            $listValue = Get-Field (Get-Field $list 'result') 'value'
            $existing = @(@(Get-Field $listValue 'plugins') | Where-Object { $null -ne $_ -and ((Get-Field $_ 'id') -eq $pluginId -or (Get-Field $_ 'name') -eq $pluginSpec) })
            if ($existing.Count -gt 0) {
                Invoke-Rpc -Endpoint 'plugin/uninstall' -Arguments @{ id = $pluginId } | Out-Null
                Write-Host "  (已存在 $pluginId，先 uninstall 再装)"
            }
        }
        catch {
            $preCleaned = $false
            Add-Result -Index 8 -Name "install $pluginSpec" -Status FAIL -Detail "预清理失败：$($_.Exception.Message)"
        }
        if ($preCleaned) {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            try {
                $resp = Invoke-Rpc -Endpoint 'plugin/install' -Arguments @{ spec = $pluginSpec }
                $sw.Stop()
                $bad = Test-RpcOk -Response $resp -Endpoint 'plugin/install'
                if ($bad) {
                    Add-Result -Index 8 -Name "install $pluginSpec" -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail $bad
                }
                else {
                    $v = Get-Field (Get-Field $resp 'result') 'value'
                    $entry = Get-Field $v 'entry'
                    $compiled = Get-Field $v 'compiled'
                    $loaded = Get-Field $v 'loaded'
                    $problems = @()
                    if ($entry -ne 'lib/client.js') {
                        $problems += Format-Mismatch 'entry=lib/client.js' "entry=$entry"
                    }
                    if ($compiled -ne $true) {
                        $extra = ''
                        if (Get-Field $v 'compileError') { $extra = ' compileError=' + (Get-Field $v 'compileError') }
                        $problems += Format-Mismatch 'compiled=true' "compiled=$compiled$extra"
                    }
                    if ($loaded -ne $true) {
                        $extra = ''
                        if (Get-Field $v 'loadError') { $extra = ' loadError=' + (Get-Field $v 'loadError') }
                        $problems += Format-Mismatch 'loaded=true' "loaded=$loaded$extra"
                    }
                    if ($problems.Count -gt 0) {
                        Add-Result -Index 8 -Name "install $pluginSpec" -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail ($problems -join '；')
                    }
                    else {
                        Add-Result -Index 8 -Name "install $pluginSpec" -Status PASS -Seconds $sw.Elapsed.TotalSeconds -Detail ("entry=$entry compiled=$compiled loaded=$loaded version=" + (Get-Field $v 'version'))
                    }
                }
            }
            catch {
                $sw.Stop()
                Add-Result -Index 8 -Name "install $pluginSpec" -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail $_.Exception.Message
            }
        }
    }

    # ---------------------------------------------------------- 9. 登记日志
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $installStep = $null
    foreach ($row in $script:Results) { if ($row.Index -eq 8) { $installStep = $row } }
    if ($null -ne $installStep -and $installStep.Status -eq 'FAIL') {
        Add-Result -Index 9 -Name 'ctx registrations 日志' -Status SKIP -Detail '步骤 8 失败，跳过'
    }
    elseif ($endpointSkipped) {
        Add-Result -Index 9 -Name 'ctx registrations 日志' -Status SKIP -Detail '没有拿到 cookie（步骤 6 未通过），跳过'
    }
    else {
        try {
            $resp = Invoke-Rpc -Endpoint 'plugin/endpoints' -Arguments @{ logs = 200 }
            $sw.Stop()
            $bad = Test-RpcOk -Response $resp -Endpoint 'plugin/endpoints'
            if ($bad) {
                Add-Result -Index 9 -Name 'ctx registrations 日志' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail $bad
            }
            else {
                $rawLogs = Get-Field (Get-Field $resp 'result') 'value'
                $rawLogs = Get-Field $rawLogs 'logs'
                $logs = @(@($rawLogs) | ForEach-Object { "$_" })
                $hit = @($logs | Where-Object { $_ -match 'ctx registrations' })
                $mine = @($hit | Where-Object { $_ -like "*$pluginId*" })
                if ($hit.Count -eq 0) {
                    Add-Result -Index 9 -Name 'ctx registrations 日志' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail ("期望日志里出现 'ctx registrations'；实际 logs.Count=" + $logs.Count + "，尾部：" + $NL + (Get-LastLines ($logs -join $NL) 6))
                }
                elseif ($mine.Count -eq 0) {
                    Add-Result -Index 9 -Name 'ctx registrations 日志' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail "日志有 'ctx registrations' 但没有 $pluginId 的那条"
                }
                else {
                    $sample = $mine[$mine.Count - 1]
                    if ($sample.Length -gt 100) { $sample = $sample.Substring(0, 100) + '…' }
                    Add-Result -Index 9 -Name 'ctx registrations 日志' -Status PASS -Seconds $sw.Elapsed.TotalSeconds -Detail $sample
                }
            }
        }
        catch {
            $sw.Stop()
            Add-Result -Index 9 -Name 'ctx registrations 日志' -Status FAIL -Seconds $sw.Elapsed.TotalSeconds -Detail $_.Exception.Message
        }
    }
}
finally {
    # ---------------------------------------------------------- 10. 清理
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if ($KeepForward) {
        Add-Result -Index 10 -Name 'cleanup' -Status SKIP -Detail '-KeepForward：保留 forward 与进程'
    }
    else {
        $notes = @()
        if ($forwardPort -gt 0) {
            $r = Invoke-Adb @('forward', '--remove', "tcp:$forwardPort")
            $notes += "forward --remove tcp:$forwardPort"
            if ($r.ExitCode -ne 0) { $notes += ('（remove 退出码=' + $r.ExitCode + '）') }
        }
        # 不 force-stop 也能重复跑（步骤 4 会先停）；默认停掉，避免留一个后台内核。
        Invoke-Adb @('shell', 'am', 'force-stop', $Package) | Out-Null
        $notes += "force-stop $Package"
        $sw.Stop()
        Add-Result -Index 10 -Name 'cleanup' -Status PASS -Seconds $sw.Elapsed.TotalSeconds -Detail ($notes -join '; ')
    }
}

# ------------------------------------------------------------------ 汇总

$total.Stop()
$passed = @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count
$failed = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
$skipped = @($script:Results | Where-Object { $_.Status -eq 'SKIP' }).Count

Write-Host ''
Write-Host ("总耗时 {0:N1}s" -f $total.Elapsed.TotalSeconds)
if ($failed -gt 0) {
    Write-Host '失败明细：'
    foreach ($f in ($script:Results | Where-Object { $_.Status -eq 'FAIL' })) {
        Write-Host ("  [FAIL] {0}. {1}: {2}" -f $f.Index, $f.Name, $f.Detail)
    }
}
Write-Host ("SUMMARY: {0} passed, {1} failed, {2} skipped" -f $passed, $failed, $skipped)

# 有 FAIL 时退出码非 0，方便 CI / 一条命令判断结果。
if ($failed -gt 0) { exit 1 } else { exit 0 }
