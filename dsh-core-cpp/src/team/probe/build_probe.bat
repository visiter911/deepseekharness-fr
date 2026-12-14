@echo off
rem SPDX-License-Identifier: Apache-2.0
rem src\team\probe\build_probe.bat -- build team_probe.exe (Windows/MSVC).
rem
rem Compiles only the translation units the probe needs (team_board.cc + team_tools.cc
rem plus the foundation JSON/status/bytes sources). It never touches any build-*
rem directory and never runs a full build.
rem
rem Keep this file ASCII-only: cmd.exe parses .bat in the OEM codepage, so UTF-8 CJK
rem comments corrupt the lines. The Chinese rationale lives in team_probe.cc.
rem
rem Usage: src\team\probe\build_probe.bat
call "C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat" >nul 2>&1
if errorlevel 1 (echo VCVARS_FAILED & exit /b 2)
set "PROBE_DIR=%~dp0"
set "PROBE_DIR=%PROBE_DIR:~0,-1%"
cd /d "%PROBE_DIR%"
cl /nologo /std:c++20 /EHsc /W4 /utf-8 ^
  /I "%REPO_ROOT%\dsh-core-cpp\include" ^
  /I "%REPO_ROOT%\dsh-core-cpp\src\team\include" ^
  /I "%REPO_ROOT%\dsh-core-cpp\src\tools\include" ^
  /Fo"%PROBE_DIR%\\" ^
  /Fe"%PROBE_DIR%\team_probe.exe" ^
  "%PROBE_DIR%\team_probe.cc" ^
  "%REPO_ROOT%\dsh-core-cpp\src\team\team_board.cc" ^
  "%REPO_ROOT%\dsh-core-cpp\src\team\team_tools.cc" ^
  "%REPO_ROOT%\dsh-core-cpp\src\foundation\json.cc" ^
  "%REPO_ROOT%\dsh-core-cpp\src\foundation\status.cc" ^
  "%REPO_ROOT%\dsh-core-cpp\src\foundation\bytes.cc" ^
  bcrypt.lib
exit /b %errorlevel%
