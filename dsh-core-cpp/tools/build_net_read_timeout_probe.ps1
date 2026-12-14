param(
  [switch]$Tls,
  [string]$Build = '%REPO_ROOT%\dsh-core-cpp\build-android-x64',
  [int]$Port = 17171
)

$ErrorActionPreference = 'Stop'
# 构建并运行 net 层读超时探针（task-83）。
#
#   build_net_read_timeout_probe.ps1              # 只跑明文部分（进程内服务端）
#   build_net_read_timeout_probe.ps1 -Tls         # 明文 + 真 TLS（本机 node 假对端 + adb reverse）
#
# TLS 部分为什么要 adb reverse：内核跑在模拟器里，TLS 对端是本机的 node 进程，
# 模拟器回环访问不到宿主，所以先用 adb reverse 把模拟器的 127.0.0.1:17171
# 映射到宿主的 17171。明文部分不需要，服务端就在探针进程里。
#
# 注：param() 必须是脚本第一条语句（放在 $ErrorActionPreference 之前），
# 否则 PowerShell 把它当命令调用，报「赋值表达式无效」。

$ndk = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\clang++.exe'
$sysroot = '%USERPROFILE%\AppData\Local\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\sysroot'
$adb = '%USERPROFILE%\AppData\Local\Android\Sdk\platform-tools\adb.exe'
$proj = '%REPO_ROOT%\dsh-core-cpp'
$out = Join-Path $Build 'net_read_timeout_probe'

# 链接前确认静态库 mtime 稳定（多 agent 并发构建同一 build 目录）。
$lib = Join-Path $Build 'src\foundation\libdsh_foundation.a'
if (-not (Test-Path $lib)) { Write-Output "缺静态库: $lib"; exit 1 }
$t0 = (Get-Item $lib).LastWriteTime
Start-Sleep -Milliseconds 1500
$t1 = (Get-Item $lib).LastWriteTime
if ($t0 -ne $t1) { Write-Output "libdsh_foundation.a 正在被其它构建改写（mtime $t0 -> $t1），稍后重试"; exit 2 }

& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w "-I$proj\include" -c "$proj\tools\net_read_timeout_probe.cc" -o "$Build\net_read_timeout_probe.o"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }
& $ndk --target=x86_64-linux-android24 --sysroot=$sysroot -fPIE -pie -static-libstdc++ "$Build\net_read_timeout_probe.o" "-Wl,-s,--gc-sections" "-Wl,--start-group" $lib "-Wl,--end-group" -ldl -lm -o $out
if ($LASTEXITCODE -ne 0) { Write-Output "LINK FAILED $LASTEXITCODE"; exit 1 }

& $adb push $out /data/local/tmp/ 2>&1 | Select-Object -Last 1
& $adb shell chmod 755 /data/local/tmp/net_read_timeout_probe
Write-Output '--- 明文部分 ---'
& $adb shell "/data/local/tmp/net_read_timeout_probe" 2>&1
Write-Output "PLAIN EXIT $LASTEXITCODE"

if (-not $Tls) {
  Write-Output '（只跑了明文部分；加 -Tls 跑真 TLS 路径）'
  exit 0
}

# ---- TLS 部分：本机 node 假对端 + adb reverse ----
$key = '%REPO_ROOT%\lan-bridge\.standdesk-tls\key.pem'
$cert = '%REPO_ROOT%\lan-bridge\.standdesk-tls\cert.pem'
& $adb reverse "tcp:$Port" "tcp:$Port" | Out-Null
$srv = '%REPO_ROOT%\dsh-core-cpp\tools\net_read_timeout_fake_tls_server.mjs'
$fails = 0
foreach ($mode in @('silent', 'close', 'late', 'late-after-timeout', 'residual')) {
  Write-Output "--- TLS 模式 $mode ---"
  $log = Join-Path $env:TEMP "knet_tls_$mode.log"
  Remove-Item $log -ErrorAction SilentlyContinue
  $node = Start-Process -FilePath 'node' -ArgumentList @($srv, $mode, "$Port", $key, $cert) -RedirectStandardOutput $log -RedirectStandardError "$log.err" -PassThru -WindowStyle Hidden
  $ready = $false
  for ($i = 0; $i -lt 100; $i++) {
    Start-Sleep -Milliseconds 100
    if ((Test-Path $log) -and ((Get-Content $log -Raw -ErrorAction SilentlyContinue) -match 'READY')) { $ready = $true; break }
  }
  if (-not $ready) { Write-Output "假对端未就绪，见 $log"; if (-not $node.HasExited) { $node.Kill() }; exit 3 }
  & $adb shell "/data/local/tmp/net_read_timeout_probe 127.0.0.1 $Port $mode" 2>&1
  if ($LASTEXITCODE -ne 0) { $fails++ }
  Write-Output "TLS($mode) EXIT $LASTEXITCODE"
  if (-not $node.HasExited) { $node.Kill() }
}
Write-Output "TLS FAILURES $fails"
exit $fails
