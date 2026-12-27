@echo off
REM PRINT-2 - double-click launcher for the ArtRestOS print agent installer.
REM Run it as the Windows user the till is used with. No administrator rights
REM are needed (do NOT "Run as administrator": the agent is installed per user).
setlocal

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-print-agent.ps1" %*
echo.
pause
