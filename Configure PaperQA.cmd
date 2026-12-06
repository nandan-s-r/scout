@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\worker-windows.ps1" -Action ConfigureLiterature
pause
