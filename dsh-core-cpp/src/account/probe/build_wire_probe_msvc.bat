@echo off
rem SPDX-License-Identifier: Apache-2.0
rem src\account\probe\build_wire_probe_msvc.bat -- build account_wire_probe.exe (Windows/MSVC).
rem
rem Same discipline as build_probe_msvc.bat: only the TUs this probe needs, never a full build.
rem
rem Usage: src\account\probe\build_wire_probe_msvc.bat
call "C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat" >nul 2>&1
if errorlevel 1 (echo VCVARS_FAILED & exit /b 2)
set "PROBE_DIR=%~dp0"
set "PROBE_DIR=%PROBE_DIR:~0,-1%"
for %%I in ("%PROBE_DIR%\..\..\..") do set "PROJ=%%~fI"
cd /d "%PROBE_DIR%"
if not exist "%PROBE_DIR%\_obj" mkdir "%PROBE_DIR%\_obj"
cl /nologo /std:c++20 /EHsc /W4 /utf-8 ^
  /I "%PROJ%\include" ^
  /I "%PROJ%\src\account\include" ^
  /I "%PROJ%\src\wire\include" ^
  /Fo"%PROBE_DIR%\_obj_wire\\" ^
  /Fe"%PROBE_DIR%\account_wire_probe.exe" ^
  "%PROBE_DIR%\account_wire_probe.cc" ^
  "%PROJ%\src\account\endpoints.cc" ^
  "%PROJ%\src\wire\router.cc" ^
  "%PROJ%\src\foundation\json.cc" ^
  "%PROJ%\src\foundation\status.cc"
exit /b %errorlevel%
