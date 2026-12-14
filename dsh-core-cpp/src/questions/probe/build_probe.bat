@echo off
rem SPDX-License-Identifier: Apache-2.0
rem src\questions\probe\build_probe.bat -- build approval_outcome_probe.exe (Windows/MSVC).
rem
rem Compiles only the translation units the probe needs (waterfall.cc plus the
rem foundation JSON/hash/net sources). It never touches any build-* directory and
rem never runs a full build.
rem
rem Keep this file ASCII-only: cmd.exe parses .bat in the OEM codepage, so
rem UTF-8 CJK comments corrupt the lines. The Chinese rationale lives in
rem approval_outcome_probe.cc.
rem
rem Usage: src\questions\probe\build_probe.bat
call "C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat" >nul 2>&1
if errorlevel 1 (echo VCVARS_FAILED & exit /b 2)
rem %~dp0 ends with a backslash; concatenating it inside quotes escapes the quote.
set "PROBE_DIR=%~dp0"
set "PROBE_DIR=%PROBE_DIR:~0,-1%"
cd /d "%PROBE_DIR%"
cl /nologo /std:c++20 /EHsc /W4 /utf-8 ^
  /I "%REPO_ROOT%\dsh-core-cpp\include" ^
  /I "%REPO_ROOT%\dsh-core-cpp\src\questions\include" ^
  /Fo"%PROBE_DIR%\\" ^
  /Fe"%PROBE_DIR%\approval_outcome_probe.exe" ^
  "%PROBE_DIR%\approval_outcome_probe.cc" ^
  "%REPO_ROOT%\dsh-core-cpp\src\questions\waterfall.cc" ^
  "%REPO_ROOT%\dsh-core-cpp\src\foundation\json.cc" ^
  "%REPO_ROOT%\dsh-core-cpp\src\foundation\status.cc" ^
  "%REPO_ROOT%\dsh-core-cpp\src\foundation\bytes.cc" ^
  "%REPO_ROOT%\dsh-core-cpp\src\foundation\net_win.cc" ^
  ws2_32.lib bcrypt.lib
exit /b %errorlevel%
