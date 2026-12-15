@echo OFF
:: Switch to the project root so updater.ps1 operates on the portable layout.
pushd "%~dp0.."

set "UPDATER_SCRIPT=%~dp0updater.ps1"
where pwsh >nul 2>nul
if %errorlevel% equ 0 (
    pwsh -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%UPDATER_SCRIPT%"
) else (
    powershell -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%UPDATER_SCRIPT%"
)

popd
timeout 5
