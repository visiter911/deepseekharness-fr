# tools/build_jobs_tool_probe.ps1 —— 编 + 跑 jobs_tool_probe（桌面 MSVC）。
#
# 为什么单独编而不走 CMake：本探针只依赖 dsh_tools 的三个翻译单元
# （jobs_tool.cc / foundation 的 json.cc + status.cc），不碰 quickjs、不碰网络，
# 用 MSVC 直接编能在几秒内给出结果；CMake 桌面目标会把 quickjs 一起拖进来。
#
# 用法： powershell -ExecutionPolicy Bypass -File tools/build_jobs_tool_probe.ps1
$ErrorActionPreference = 'Stop'
$src = Split-Path -Parent $PSScriptRoot          # dsh-core-cpp
$out = Join-Path $src 'build-msvc\probe_jobs'
New-Item -ItemType Directory -Force -Path $out | Out-Null

$vcvars = 'C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat'
if (-not (Test-Path $vcvars)) { throw "vcvars64.bat not found: $vcvars" }

$bat = Join-Path $env:TEMP 'dsh_build_jobs_tool_probe.bat'
$lines = @(
  '@echo off',
  ('call "' + $vcvars + '" >nul'),
  ('set SRC=' + $src),
  ('set OUT=' + $out),
  'cl /nologo /std:c++20 /EHsc /W4 /utf-8 /permissive- /I "%SRC%\include" /I "%SRC%\src\tools\include" /c "%SRC%\src\tools\jobs_tool.cc" /Fo"%OUT%\jobs_tool.obj"',
  'if errorlevel 1 exit /b 1',
  'cl /nologo /std:c++20 /EHsc /W4 /utf-8 /permissive- /I "%SRC%\include" /I "%SRC%\src\tools\include" /c "%SRC%\src\foundation\json.cc" /Fo"%OUT%\json.obj"',
  'if errorlevel 1 exit /b 1',
  'cl /nologo /std:c++20 /EHsc /W4 /utf-8 /permissive- /I "%SRC%\include" /I "%SRC%\src\tools\include" /c "%SRC%\src\foundation\status.cc" /Fo"%OUT%\status.obj"',
  'if errorlevel 1 exit /b 1',
  'cl /nologo /std:c++20 /EHsc /W4 /utf-8 /permissive- /I "%SRC%\include" /I "%SRC%\src\tools\include" /c "%SRC%\tools\jobs_tool_probe.cc" /Fo"%OUT%\probe.obj"',
  'if errorlevel 1 exit /b 1',
  'cl /nologo /std:c++20 /EHsc "%OUT%\probe.obj" "%OUT%\jobs_tool.obj" "%OUT%\json.obj" "%OUT%\status.obj" /Fe:"%OUT%\jobs_tool_probe.exe"',
  'if errorlevel 1 exit /b 1'
)
Set-Content -LiteralPath $bat -Value $lines -Encoding ascii
& cmd /c ('"' + $bat + '"')
if ($LASTEXITCODE -ne 0) { throw "build failed (exit $LASTEXITCODE)" }
& (Join-Path $out 'jobs_tool_probe.exe')
exit $LASTEXITCODE
