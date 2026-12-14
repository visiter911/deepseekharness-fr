
. '%REPO_ROOT%\dsh-flutter\tools\ui_test.ps1'
$adb = '%USERPROFILE%\AppData\Local\Android\Sdk\platform-tools\adb.exe'
& $adb install -r -t '%REPO_ROOT%\dsh-flutter\build\app\outputs\flutter-apk\app-release.apk' 2>&1 | Select-Object -Last 1
& $adb shell am force-stop com.deepseek.dsh_flutter
& $adb logcat -c
& $adb reverse tcp:18080 tcp:18080 | Out-Null
Start-Sleep -Seconds 2
& $adb shell am start -n com.deepseek.dsh_flutter/.MainActivity | Out-Null
Start-Sleep -Seconds 18

# --- 1. hero 态 ---
Shot 'c01-hero'
$n = Get-UiNodes
Check 'hero: 工作区胶囊存在' (($n | Where-Object { $_.Desc -like '*workspace*' -or $_.Text -like '*workspace*' }).Count -gt 0)

# --- 2. 打开抽屉 ---
Tap-ByLabel '会话' -Exact | Out-Null
Start-Sleep -Seconds 2
Shot 'c02-drawer'
$n = Get-UiNodes
Check 'drawer: 搜索按钮' (($n | Where-Object { $_.Desc -eq '搜索会话' }).Count -eq 1)
Check 'drawer: 新建按钮' (($n | Where-Object { $_.Desc -eq '新建会话' }).Count -eq 1)
Check 'drawer: 插件导航' (($n | Where-Object { $_.Text -like '*插件*' }).Count -ge 1)
Check 'drawer: 自动化任务导航' (($n | Where-Object { $_.Text -like '*自动化任务*' }).Count -ge 1)

# --- 3. 搜索 ---
Tap-ByLabel '搜索会话' | Out-Null
Start-Sleep -Seconds 2
Shot 'c03-search'
$n = Get-UiNodes
Check 'search: 搜索框出现' (($n | Where-Object { $_.Clickable -and $_.Desc -like '*搜索*' }).Count -ge 1)

Write-Output '--- results ---'
$results | Format-Table -AutoSize | Out-String
