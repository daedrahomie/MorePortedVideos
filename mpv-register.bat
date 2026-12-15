@echo off
chcp 65001 >nul
setlocal enableextensions

set "SILENT=0"
set "NO_STARTMENU=0"
set "NO_CERT=0"
set "NO_ASSOC=0"
set "NO_MPVREG=0"
for %%A in (%*) do (
    if /i "%%~A"=="/silent" set "SILENT=1"
    if /i "%%~A"=="--silent" set "SILENT=1"
    if /i "%%~A"=="/s" set "SILENT=1"
    if /i "%%~A"=="/u" set "SILENT=1"
    if /i "%%~A"=="/no-startmenu" set "NO_STARTMENU=1"
    if /i "%%~A"=="--no-startmenu" set "NO_STARTMENU=1"
    if /i "%%~A"=="/no-cert" set "NO_CERT=1"
    if /i "%%~A"=="--no-cert" set "NO_CERT=1"
    if /i "%%~A"=="/no-assoc" set "NO_ASSOC=1"
    if /i "%%~A"=="--no-assoc" set "NO_ASSOC=1"
    if /i "%%~A"=="/no-mpvreg" set "NO_MPVREG=1"
    if /i "%%~A"=="--no-mpvreg" set "NO_MPVREG=1"
)

net session >nul 2>&1
if %errorlevel% neq 0 (
    if "%SILENT%"=="1" (
        echo [错误] 静默注册模式需要管理员权限。
        endlocal & exit /b 1
    )
    echo [提示] 正在请求管理员权限以修复文件完整性、解除下载锁定与可选系统注册...
    set "SELF=%~f0"
    set "ARGS=%*"
    powershell -NoProfile -ExecutionPolicy Bypass -Command "if ($env:ARGS) { Start-Process -FilePath $env:SELF -ArgumentList $env:ARGS -Verb RunAs } else { Start-Process -FilePath $env:SELF -Verb RunAs }"
    endlocal & exit /b 0
)

set "ROOT=%~dp0"
set "INSTALLER=%ROOT%installer\mpv-install.bat"
set "EXIT_CODE=0"

echo ======================================================================
echo   LiquidGlass-MPV 系统初始化与组件注册
echo   当前目录: %ROOT%
echo ======================================================================
echo.

echo [1/4] 正在修复目录完整性级别为标准 Medium...
icacls "%ROOT%." /setintegritylevel "(OI)(CI)Medium" /T /C /Q >nul 2>&1
if exist "%ROOT%mpv.exe" icacls "%ROOT%mpv.exe" /setintegritylevel Medium /Q >nul 2>&1
if exist "%ROOT%mpv.com" icacls "%ROOT%mpv.com" /setintegritylevel Medium /Q >nul 2>&1
if exist "%ROOT%portable_config\tools\lg-dialog.exe" icacls "%ROOT%portable_config\tools\lg-dialog.exe" /setintegritylevel Medium /Q >nul 2>&1
if exist "%ROOT%portable_config\tools\lg-settings.exe" icacls "%ROOT%portable_config\tools\lg-settings.exe" /setintegritylevel Medium /Q >nul 2>&1
if exist "%ROOT%portable_config\tools\lg-bili-login.exe" icacls "%ROOT%portable_config\tools\lg-bili-login.exe" /setintegritylevel Medium /Q >nul 2>&1
if exist "%ROOT%portable_config\tools\lg-http-relay.exe" icacls "%ROOT%portable_config\tools\lg-http-relay.exe" /setintegritylevel Medium /Q >nul 2>&1
echo       完成。
echo.

echo [2/4] 解除下载文件锁定（清除 Mark-of-the-Web / Zone.Identifier）...
if "%NO_CERT%"=="1" (
    echo       已按参数跳过（/no-cert）。
) else (
    powershell -NoProfile -ExecutionPolicy Bypass -Command "$r=$env:ROOT; $n=0; Get-ChildItem -LiteralPath $r -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object { try { Unblock-File -LiteralPath $_.FullName -ErrorAction Stop; $n++ } catch {} }; Write-Output ('      已解除锁定检查文件数: ' + $n)"
    if %errorlevel% neq 0 (
        echo [警告] 解除下载锁定过程出现异常，请检查文件权限。
    )
)
echo.

echo [3/4] 音视频文件关联与光盘自动播放...
if "%NO_ASSOC%"=="1" (
    echo       已按参数跳过（/no-assoc）。
) else if exist "%INSTALLER%" (
    cmd /c ""%INSTALLER%" /u"
    if %errorlevel% neq 0 (
        echo [警告] installer\mpv-install.bat 返回码 %errorlevel%，继续执行后续步骤。
    ) else (
        echo       系统文件类型与图标注册完成。
    )
    if "%NO_STARTMENU%"=="1" (
        if exist "%ProgramData%\Microsoft\Windows\Start Menu\Programs\mpv.lnk" (
            del /f /q "%ProgramData%\Microsoft\Windows\Start Menu\Programs\mpv.lnk" >nul 2>&1
        )
    )
) else (
    echo [跳过] 未找到 %INSTALLER%
)
echo.

echo [4/4] mpv 原生组件注册...
if "%NO_MPVREG%"=="1" (
    echo       已按参数跳过（/no-mpvreg）。
) else if exist "%ROOT%mpv.exe" (
    "%ROOT%mpv.exe" --register
    if %errorlevel% neq 0 (
        echo [警告] mpv --register 返回码 %errorlevel%。
    ) else (
        echo       mpv 原生注册完成。
    )
) else (
    echo [错误] 未找到 mpv.exe，请确保本脚本位于 mpv 根目录！
    set "EXIT_CODE=1"
    if "%SILENT%"=="0" pause
    endlocal & exit /b 1
)

echo.
echo ======================================================================
echo   选定步骤已全部完成！
echo   如需将 mpv 设为默认播放器，可在 Windows 设置 -^> 默认应用中选择 mpv。
echo ======================================================================
echo.
if "%SILENT%"=="0" pause
endlocal & exit /b %EXIT_CODE%
