@echo off
chcp 65001 >nul
title Internet Monitor
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0monitor.ps1"
pause
