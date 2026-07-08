@echo off
chcp 65001 >nul
title Internet Report
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0report.ps1" -Days 7
pause
