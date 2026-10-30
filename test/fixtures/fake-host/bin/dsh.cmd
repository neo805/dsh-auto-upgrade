@echo off
pwsh -NoProfile -File "%~dp0..\..\fake-dsh.ps1" %*
