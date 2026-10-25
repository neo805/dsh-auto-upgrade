@echo off
pwsh -NoProfile -File "%~dp0fake-pnpm-success.ps1" %*
exit /b %ERRORLEVEL%
