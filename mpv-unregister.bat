@echo off
chcp 65001 >nul
setlocal enableextensions

set "SILENT=0"
for %%A in (%*) do (
    if /i "%%~A"=="/silent" set "SILENT=1"
    if /i "%%~A"=="--silent" set "SILENT=1"
    if /i "%%~A"=="/s" set "SILENT=1"
    if /i "%%~A"=="/u" set "SILENT=1"
)

net session >nul 2>&1
if %errorlevel% neq 0 (
    if "%SILENT%"=="1" (
        echo [错误] 静默注销模式需要管理员权限。
        endlocal & exit /b 1
    )
    echo [提示] 正在请求管理员权限以移除文件关联与数字证书...
    set "SELF=%~f0"
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath $env:SELF -Verb RunAs"
    endlocal & exit /b 0
)

set "ROOT=%~dp0"
set "UNINSTALLER=%ROOT%installer\mpv-uninstall.bat"

echo ======================================================================
echo   LiquidGlass-MPV 一键注销与证书清理
echo ======================================================================
echo.

echo [1/3] 正在注销 mpv 原生组件...
if exist "%ROOT%mpv.exe" (
    "%ROOT%mpv.exe" --unregister
)
echo       完成。
echo.

echo [2/3] 正在清理系统文件关联与右键菜单...
if exist "%UNINSTALLER%" (
    cmd /c ""%UNINSTALLER%" /u"
)
echo       完成。
echo.

echo [3/3] 正在移除本机 LiquidGlass-MPV 自签名代码证书...
powershell -NoProfile -ExecutionPolicy Bypass -Command "$subj='CN=LiquidGlass-MPV Local Code Signing'; foreach ($store in @('Cert:\LocalMachine\Root','Cert:\LocalMachine\TrustedPublisher')) { Get-ChildItem $store -ErrorAction SilentlyContinue | Where-Object { $_.Subject -eq $subj } | Remove-Item -Force -ErrorAction SilentlyContinue }"
echo       完成。
echo.
echo ======================================================================
echo   已完整清理系统注册项与信任证书（本地文件保留，可随时删除文件夹）。
echo ======================================================================
echo.
if "%SILENT%"=="0" pause
endlocal & exit /b 0
