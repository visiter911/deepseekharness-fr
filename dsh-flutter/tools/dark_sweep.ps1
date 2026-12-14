// 深色模式页面巡检：每次操作前先确保 App 在前台。
//
// 之前踩的坑：按返回键后 App 可能被系统回收，
// 后续点击全部落到桌面，截图看起来像「点了没反应」。
using namespace System.Drawing

$adb = '%USERPROFILE%\AppData\Local\Android\Sdk\platform-tools\adb.exe'
$dir = '%REPO_ROOT%\dsh-flutter\proofs'

function Ensure-App {
  $pid = (& $adb shell pidof com.deepseek.dsh_flutter 2>&1) -join ''
  if ($pid -notmatch '\d+') {
    & $adb shell am start -n com.deepseek.dsh_flutter/.MainActivity | Out-Null
    Start-Sleep -Seconds 18
  }
}

function Ensure-Foreground {
  $top = (& $adb shell dumpsys window 2>&1 | Select-String 'mCurrentFocus' | Select-Object -First 1) -join ''
  if ($top -notmatch 'dsh_flutter') {
    & $adb shell am start -n com.deepseek.dsh_flutter/.MainActivity | Out-Null
    Start-Sleep -Seconds 6
  }
}

function Tap($x, $y) { Ensure-Foreground; & $adb shell input tap $x $y | Out-Null }
function Shot($n) { & $adb exec-out screencap -p > "$dir\$n.png"; Write-Output "SHOT $n" }
function Back { & $adb shell input keyevent 4 | Out-Null; Start-Sleep -Seconds 2 }

/// 采样几个点，判断当前是不是深色（背景 R<60 视为深色）。
function Theme-Of($name) {
  $p = "$dir\$name.png"
  $bmp = New-Object System.Drawing.Bitmap ([System.Drawing.Image]::FromFile($p))
  $c = $bmp.GetPixel(160, 300)
  $bmp.Dispose()
  $kind = if ($c.R -lt 60) { 'DARK' } else { 'LIGHT' }
  Write-Output ("$name : RGB(" + $c.R + "," + $c.G + "," + $c.B + ") -> $kind")
}

Ensure-App
Shot 'dk2-hero'
Theme-Of 'dk2-hero'

Tap 27 75
Start-Sleep -Seconds 2
Shot 'dk2-drawer'
Theme-Of 'dk2-drawer'
Back

Tap 27 169
Start-Sleep -Seconds 4
Shot 'dk2-plugins'
Theme-Of 'dk2-plugins'
Back

Tap 27 580
Start-Sleep -Seconds 4
Shot 'dk2-settings'
Theme-Of 'dk2-settings'
