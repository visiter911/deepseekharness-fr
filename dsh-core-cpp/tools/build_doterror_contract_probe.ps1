$ErrorActionPreference = 'Stop'
# tools/build_doterror_contract_probe.ps1 —— 编 tools/doterror_contract_probe.cc（桌面 MSVC）。
#
# 这个探针只覆盖 loop 层（AgentLoop + Status.details），dsh_loop 只链 dsh_foundation，
# 所以不需要 engine / questions / tools 那些静态库。契约正是在 loop 层断开的：
# tool/result.data.error 的身份从 Status.details 读，不再匹配中文文案。
#
# 用法：pwsh -File tools\build_doterror_contract_probe.ps1
#       dsh-core-cpp\build-msvc\doterror_contract_probe.exe
# 退出码 0 = 全绿；1 = 有断言失败。
$proj = '%REPO_ROOT%\dsh-core-cpp'
$b = Join-Path $proj 'build-msvc'
# 注意：必须先用 vcvars64 初始化环境（cl 与标准库头文件都靠它）。
cmd /c """C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat"" >nul 2>&1 && cd /d `"$b`" && cl /nologo /std:c++20 /EHsc /O2 /W4 /utf-8 /permissive- /MD /I..\include /I..\src\loop\include ..\tools\doterror_contract_probe.cc /Fe:doterror_contract_probe.exe /link /LIBPATH:src\loop dsh_loop.lib /LIBPATH:src\foundation dsh_foundation.lib"
if ($LASTEXITCODE -ne 0) { Write-Output "COMPILE FAILED $LASTEXITCODE"; exit 1 }
Write-Output "BUILD OK: $b\doterror_contract_probe.exe"