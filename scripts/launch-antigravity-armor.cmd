@echo off
chcp 65001 >nul
title Antigravity ZERO-X armor
setlocal

set "MITM_DIR=D:\work\tmp_mitm"
set "HANS=%LOCALAPPDATA%\Programs\antigravity-hans\antigravity-hans.exe"
set "APPPATH=%LOCALAPPDATA%\Programs\antigravity\Antigravity.exe"

echo [1/4] start MITM rewrite proxy on 127.0.0.1:8890 ...
set "REWRITE=1"
set "BYPASS_CASCADE=af99ff35"
for /f "tokens=5" %%a in ('netstat -ano ^| findstr ":8890 " ^| findstr LISTENING') do taskkill /F /PID %%a >nul 2>&1
start "" "%LOCALAPPDATA%\Programs\Python\Python312\pythonw.exe" "%MITM_DIR%\mitm.py"
%SystemRoot%\System32\timeout.exe /t 3 /nobreak >nul 2>&1

echo [2/4] stop running Antigravity ...
taskkill /F /IM Antigravity.exe >nul 2>&1
taskkill /F /IM language_server.exe >nul 2>&1
%SystemRoot%\System32\timeout.exe /t 2 /nobreak >nul 2>&1

echo [3/4] point proxy to MITM (8890)
set "HTTP_PROXY=http://127.0.0.1:8890"
set "HTTPS_PROXY=http://127.0.0.1:8890"
set "ALL_PROXY=http://127.0.0.1:8890"
set "NO_PROXY=127.0.0.1,localhost,::1"

echo [4/4] launch with Chinese patch (hans), inheriting the proxy env ...
if exist "%HANS%" (
    start "" "%SystemRoot%\System32\conhost.exe" --headless "%HANS%" --app --nogui
) else (
    start "" "%APPPATH%"
)
echo.
echo done. rewrite=ON  chinese=ON  proxy=8890
%SystemRoot%\System32\timeout.exe /t 4 /nobreak >nul 2>&1
exit /b 0
