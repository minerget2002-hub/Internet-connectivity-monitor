@echo off
chcp 65001 >nul
echo @start "Internet Monitor" /min powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0monitor.ps1" > "%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\internet_monitor.cmd"
echo OK: monitoring will start automatically at logon (minimized window).
echo To start it right now without reboot - run start_monitor.bat
pause
