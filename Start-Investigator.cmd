@echo off
setlocal
title Investigator
cd /d "%~dp0"
rem --- ask for administrator rights if we do not have them
net session >nul 2>&1
if %errorlevel% neq 0 (
  echo Asking for administrator rights...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0app\Investigator.ps1" %*
if %errorlevel% neq 0 pause
