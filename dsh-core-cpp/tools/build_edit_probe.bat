@echo off
rem tools/build_edit_probe.bat -- 桌面（MSVC）编 edit_probe 并跑 edit 工具全部用例。
rem 用法：cmd /c tools\build_edit_probe.bat
rem 产物：build-edit\edit_probe.exe；退出码 = 失败项数。
setlocal
set "VCVARS=C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat"
set "PROJ=%REPO_ROOT%\dsh-core-cpp"
set "OUT=%PROJ%\build-edit"
if not exist "%OUT%" mkdir "%OUT%"
cd /d "%OUT%"
call "%VCVARS%"
where cl
cl /nologo /std:c++20 /EHsc /utf-8 /W3 /I"%PROJ%\include" /I"%PROJ%\src\tools\include" "%PROJ%\tools\edit_probe.cc" "%PROJ%\src\tools\fs_tools.cc" "%PROJ%\src\foundation\json.cc" "%PROJ%\src\foundation\status.cc" /Fe:edit_probe.exe
if errorlevel 1 ( echo COMPILE FAILED & exit /b 1 )
edit_probe.exe
echo PROBE_EXIT=%ERRORLEVEL%
