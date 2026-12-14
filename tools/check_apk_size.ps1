# SPDX-License-Identifier: Apache-2.0
# tools/check_apk_size.ps1 —— APK 体积门禁。
#
# 为什么要有这个：项目从 24.9 MB 长到 28.5 MB，后面还要加动画、grid、可能的
# 语法高亮。没有门禁的话，某次引入一个大依赖就会悄悄把包撑大，等发现时已经
# 很难回溯是哪次改动带来的。
#
# 阈值来源：用户明确要求「体积不要超过 100m」。这里按 **APK 文件本身** 算，
# 不按解压后算——用户下载的是 APK。
#
# 分级：
#   绿灯  <= 60 MB   正常，各架构 + 现有功能都在预算内
#   黄灯  60-100 MB  警告，允许但不鼓励；需要说明是什么带来的
#   红灯  > 100 MB   失败，退出码 1
#
# 用法：
#   pwsh -File tools/check_apk_size.ps1
#   pwsh -File tools/check_apk_size.ps1 -BudgetMb 100
#Requires -Version 7.0
param(
    [double]$BudgetMb = 100,
    [double]$WarnMb = 60,
    [string]$ApkPath = ''
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)

if ([string]::IsNullOrWhiteSpace($ApkPath)) {
    $ApkPath = Join-Path $root 'dsh-flutter/build/app/outputs/flutter-apk/app-release.apk'
}

if (-not (Test-Path $ApkPath)) {
    Write-Host "[SKIP] 找不到 APK: $ApkPath" -ForegroundColor Yellow
    Write-Host "       先跑 flutter build apk 再检查"
    exit 0
}

$apk = Get-Item $ApkPath
$mb = [math]::Round($apk.Length / 1MB, 2)

Write-Host "=== APK 体积检查 ==="
Write-Host ("  文件: " + $apk.Name)
Write-Host ("  时间: " + $apk.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))
Write-Host ("  体积: " + $mb + " MB  (预算 " + $BudgetMb + " MB, 警告线 " + $WarnMb + " MB)")
Write-Host ""

# 按顶层目录拆解，找出体积主要来源；出问题时不用自己猜。
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead($apk.FullName)
try {
    $groups = @{}
    foreach ($e in $zip.Entries) {
        $top = ($e.FullName -split '/')[0]
        if (-not $groups.ContainsKey($top)) { $groups[$top] = 0L }
        $groups[$top] += $e.CompressedLength
    }
    Write-Host "  分项（压缩后）:"
    $groups.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 6 | ForEach-Object {
        $pct = if ($apk.Length -gt 0) { [math]::Round(100.0 * $_.Value / $apk.Length, 1) } else { 0 }
        Write-Host ("    {0,-16} {1,7} MB  {2,5}%" -f $_.Key, [math]::Round($_.Value / 1MB, 2), $pct)
    }

    # .so 逐个列出来：多架构打包时这里最容易失控。
    $sos = $zip.Entries | Where-Object { $_.FullName -like 'lib/*/*.so' } |
           Sort-Object CompressedLength -Descending
    if ($sos) {
        Write-Host "  动态库:"
        foreach ($s in $sos) {
            Write-Host ("    {0,-34} {1,7} MB" -f $s.FullName, [math]::Round($s.CompressedLength / 1MB, 2))
        }
    }
} finally { $zip.Dispose() }

Write-Host ""
if ($mb -gt $BudgetMb) {
    Write-Host ("[FAIL] " + $mb + " MB 超过预算 " + $BudgetMb + " MB") -ForegroundColor Red
    Write-Host "       先看上面的分项，确认是哪一部分涨的；"
    Write-Host "       常见原因：多打了一个 ABI、引入了大依赖、资源没裁。"
    exit 1
}
if ($mb -gt $WarnMb) {
    Write-Host ("[WARN] " + $mb + " MB 已超过警告线 " + $WarnMb + " MB（预算 " + $BudgetMb + " MB）") -ForegroundColor Yellow
    Write-Host "       还能接受，但下次改动前请确认增长来自哪里。"
    exit 0
}
Write-Host ("[PASS] " + $mb + " MB，余量 " + [math]::Round($BudgetMb - $mb, 2) + " MB") -ForegroundColor Green
exit 0
