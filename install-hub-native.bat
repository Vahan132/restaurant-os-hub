@echo off
REM HUB-NATIVE - double-click launcher for the no-Docker Edge Hub installer.
REM For Windows PCs where Docker Desktop cannot run (old Windows 10 builds, no
REM virtualization). It asks for administrator rights by itself.
setlocal

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-hub-native.ps1" %*
