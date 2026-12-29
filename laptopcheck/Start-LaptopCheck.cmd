@echo off
rem Starts LaptopCheck as administrator from a USB stick. Uses PowerShell 7 if present,
rem otherwise the Windows PowerShell 5.1 built into every Windows 10/11 laptop.
rem For options (checklist file, PDF, sanitization modes) run LaptopCheck.ps1 directly.
setlocal
set "HERE=%~dp0"
where pwsh >nul 2>nul && (set "PS=pwsh") || (set "PS=powershell")
%PS% -NoProfile -ExecutionPolicy Bypass -Command "Start-Process %PS% -Verb RunAs -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-NoExit','-File','\"%HERE%LaptopCheck.ps1\"'"
endlocal
