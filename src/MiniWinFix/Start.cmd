@echo off
rem MiniWinFix menusunu elle baslatir. Parametre gecilebilir: Start.cmd -Mode Diagnose
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0MiniWinFix.ps1" %*
