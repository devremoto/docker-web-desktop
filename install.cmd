@echo off
rem Docker Web Desktop - Windows installer (double-click to run).
rem Sets up WSL2 + Docker Engine + Docker Compose without Docker Desktop, then starts the app.
rem Options: -Unattended  -Distro ^<name^>  -SkipApp  -NoLaunch  -NoTcp  -Uninstall  -Purge
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0installer\windows\Install-DockerWebDesktop.ps1" %*
exit /b %errorlevel%
