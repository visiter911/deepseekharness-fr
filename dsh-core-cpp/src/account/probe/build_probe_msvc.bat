@echo off
rem SPDX-License-Identifier: Apache-2.0
rem src\account\probe\build_probe_msvc.bat -- build account_endpoint_probe.exe (Windows/MSVC).
rem
rem Compiles only the translation units the probe needs (account\endpoints.cc plus
rem foundation json.cc / status.cc). It never touches any build-* directory and never
rem runs a full build -- same discipline as src\questions\probe\build_probe.bat.
rem
rem Keep this file ASCII-only: cmd.exe parses .bat in the OEM codepage, so UTF-8 CJK
rem comments corrupt the lines. The Chinese rationale lives in the .cc.
rem
rem Usage: src\account\probe\build_probe_msvc.bat
call "C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat" >nul 2>&1
if errorlevel 1 (echo VCVARS_FAILED & exit /b 2)
set "PROBE_DIR=%~dp0"
set "PROBE_DIR=%PROBE_DIR:~0,-1%"
rem %~dp0.. trailing junk: normalize with FOR so no backslash escapes a closing quote.
for %%I in ("%PROBE_DIR%\..\..\..") do set "PROJ=%%~fI"
cd /d "%PROBE_DIR%"
if not exist "%PROBE_DIR%\_obj" mkdir "%PROBE_DIR%\_obj"
cl /nologo /std:c++20 /EHsc /W4 /utf-8 ^
  /I "%PROJ%\include" ^
  /I "%PROJ%\src\account\include" ^
  /Fo"%PROBE_DIR%\_obj\\" ^
  /Fe"%PROBE_DIR%\account_endpoint_probe.exe" ^
  "%PROBE_DIR%\account_endpoint_probe.cc" ^
  "%PROJ%\src\account\endpoints.cc" ^
  "%PROJ%\src\foundation\json.cc" ^
  "%PROJ%\src\foundation\status.cc"
exit /b %errorlevel%
