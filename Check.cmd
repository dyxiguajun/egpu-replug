@echo off
setlocal
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Replug.ps1"
set "result=%errorlevel%"
echo.
pause
exit /b %result%
