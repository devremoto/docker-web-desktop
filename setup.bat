@echo off
rem Kept for compatibility - the installer now lives in install.cmd.
call "%~dp0install.cmd" %*
exit /b %errorlevel%
