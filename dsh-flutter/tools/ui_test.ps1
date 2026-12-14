// 点击测试工具：按 uiautomator dump 的 bounds 精确点击。
//
// 之前手工估算坐标连点错三次（More 按钮中心在 x≈248 而非 103/238/252），
// 说明「点了没反应」经常是点偏了。这个脚本先 dump 再算中心点，
// 所以「找不到元素」与「点到了但功能坏」能区分开。
using namespace System.Text.RegularExpressions

$adb = '%USERPROFILE%\AppData\Local\Android\Sdk\platform-tools\adb.exe'
$shotDir = '%REPO_ROOT%\dsh-flutter\proofs'

function Get-UiNodes {
  & $adb shell uiautomator dump /sdcard/ui.xml 2>&1 | Out-Null
  $xml = & $adb shell cat /sdcard/ui.xml | Out-String
  $out = @()
  foreach ($m in [regex]::Matches($xml, '<node[^>]*>')) {
    $n = $m.Value
    $desc = if ($n -match 'content-desc="([^"]*)"') { $matches[1] } else { '' }
    $text = if ($n -match ' text="([^"]*)"') { $matches[1] } else { '' }
    $b = if ($n -match 'bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"') { @([int]$matches[1], [int]$matches[2], [int]$matches[3], [int]$matches[4]) } else { $null }
    $clickable = $n -match 'clickable="true"'
    if ($b -ne $null -and ($desc -ne '' -or $text -ne '')) {
      $out += [pscustomobject]@{
        Desc = $desc; Text = $text; Clickable = $clickable;
        X1 = $b[0]; Y1 = $b[1]; X2 = $b[2]; Y2 = $b[3];
        Cx = [int](($b[0] + $b[2]) / 2); Cy = [int](($b[1] + $b[3]) / 2);
      }
    }
  }
  return $out
}

function Tap-ByLabel([string]$pattern, [switch]$Exact) {
  $nodes = Get-UiNodes
  $hit = if ($Exact) { $nodes | Where-Object { ($_.Desc -eq $pattern) -or ($_.Text -eq $pattern) } | Select-Object -First 1 }
         else { $nodes | Where-Object { ($_.Desc -like "*$pattern*") -or ($_.Text -like "*$pattern*") } | Select-Object -First 1 }
  if ($null -eq $hit) { Write-Output "MISS: $pattern"; return $false }
  & $adb shell input tap $hit.Cx $hit.Cy | Out-Null
  Write-Output "TAP: $pattern -> ($($hit.Cx),$($hit.Cy)) bounds=[$($hit.X1),$($hit.Y1)]-[$($hit.X2),$($hit.Y2)]"
  return $true
}

function Shot([string]$name) {
  & $adb exec-out screencap -p > "$shotDir\$name.png"
  Write-Output "SHOT: $name"
}

$results = @()
function Check([string]$name, [bool]$ok, [string]$note = '') {
  $script:results += [pscustomobject]@{ Check = $name; Pass = $ok; Note = $note }
  Write-Output ("[{0}] {1} {2}" -f ($(if ($ok) {'PASS'} else {'FAIL'})), $name, $note)
}
