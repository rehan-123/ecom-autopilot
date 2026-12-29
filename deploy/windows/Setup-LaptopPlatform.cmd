@echo off
rem One click: sets up and starts the laptop platform for this Windows user. No admin needed.
rem Keep this file next to LaptopPlatform.ps1. Put the code zip and CSVs in your Downloads folder.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0LaptopPlatform.ps1" -Mode Setup
echo.
pause
