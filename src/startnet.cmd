@echo off
rem MiniWinFix - WinPE baslangic betigi
title MiniWinFix
wpeinit
rem Yuksek performans guc plani
powercfg /s 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c >nul 2>&1

rem Varsayilan: imajin icindeki betik. USB uzerinde daha yeni bir kopya varsa onu kullan
rem (imaji yeniden derlemeden betigi guncelleyebilmek icin).
set "MWF=X:\MiniWinFix"
for %%d in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do (
    if exist "%%d:\MiniWinFix.tag" if exist "%%d:\MiniWinFix\MiniWinFix.ps1" set "MWF=%%d:\MiniWinFix"
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%MWF%\MiniWinFix.ps1" -Mode Menu

echo.
echo MiniWinFix kapandi. Yeniden baslatmak icin: wpeutil reboot
echo Menuyu tekrar acmak icin: X:\MiniWinFix\Start.cmd
