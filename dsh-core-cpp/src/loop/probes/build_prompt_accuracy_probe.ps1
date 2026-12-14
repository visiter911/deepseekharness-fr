# src/loop/probes/build_prompt_accuracy_probe.ps1 -- build + run prompt_accuracy_probe (desktop MSVC).
#
# 为什么单独编：本探针只依赖 AgentLoop 的翻译单元（agent_loop.cc / runtime_context.cc /
# assistant_stream.cc + foundation 的 json.cc/status.cc），不碰 quickjs、不碰网络，
# 用 MSVC 直接编几秒出结果；CMake 桌面目标会把 quickjs 一起拖进来。
#
# Usage: powershell -ExecutionPolicy Bypass -File src\loop\probes\build_prompt_accuracy_probe.ps1
# ASCII only (PowerShell 5.1 reads BOM-less UTF-8 as ANSI; Chinese comments break parsing).
$ErrorActionPreference = 'Stop'
$src = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))   # dsh-core-cpp
$out = Join-Path $src 'build-msvc\probe_prompt_accuracy_alias'
New-Item -ItemType Directory -Force -Path $out | Out-Null

$vcvars = 'C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat'
if (-not (Test-Path $vcvars)) { throw "vcvars64.bat not found: $vcvars" }

$inc = '/I "%SRC%\include" /I "%SRC%\src\loop\include"'
$bat = Join-Path $env:TEMP 'dsh_build_prompt_accuracy_alias.bat'
$lines = @(
  '@echo off',
  ('call "' + $vcvars + '" >nul'),
  ('set SRC=' + $src),
  ('set OUT=' + $out),
  ('cl /nologo /std:c++20 /EHsc /W4 /utf-8 /permissive- ' + $inc + ' /c "%SRC%\src\loop\agent_loop.cc" /Fo"%OUT%\agent_loop.obj"'),
  'if errorlevel 1 exit /b 1',
  ('cl /nologo /std:c++20 /EHsc /W4 /utf-8 /permissive- ' + $inc + ' /c "%SRC%\src\loop\runtime_context.cc" /Fo"%OUT%\runtime_context.obj"'),
  'if errorlevel 1 exit /b 1',
  ('cl /nologo /std:c++20 /EHsc /W4 /utf-8 /permissive- ' + $inc + ' /c "%SRC%\src\loop\assistant_stream.cc" /Fo"%OUT%\assistant_stream.obj"'),
  'if errorlevel 1 exit /b 1',
  ('cl /nologo /std:c++20 /EHsc /W4 /utf-8 /permissive- ' + $inc + ' /c "%SRC%\src\foundation\json.cc" /Fo"%OUT%\json.obj"'),
  'if errorlevel 1 exit /b 1',
  ('cl /nologo /std:c++20 /EHsc /W4 /utf-8 /permissive- ' + $inc + ' /c "%SRC%\src\foundation\status.cc" /Fo"%OUT%\status.obj"'),
  'if errorlevel 1 exit /b 1',
  ('cl /nologo /std:c++20 /EHsc /W4 /utf-8 /permissive- ' + $inc + ' /c "%SRC%\tools\prompt_accuracy_probe.cc" /Fo"%OUT%\probe.obj"'),
  'if errorlevel 1 exit /b 1',
  ('cl /nologo /std:c++20 /EHsc "%OUT%\probe.obj" "%OUT%\agent_loop.obj" "%OUT%\runtime_context.obj" "%OUT%\assistant_stream.obj" "%OUT%\json.obj" "%OUT%\status.obj" /Fe:"%OUT%\prompt_accuracy_probe.exe"'),
  'if errorlevel 1 exit /b 1'
)
Set-Content -LiteralPath $bat -Value $lines -Encoding ascii
& cmd /c ('"' + $bat + '"')
if ($LASTEXITCODE -ne 0) { throw "build failed (exit $LASTEXITCODE)" }
& (Join-Path $out 'prompt_accuracy_probe.exe')
exit $LASTEXITCODE
