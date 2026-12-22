@echo off
setlocal
title TinyDictation — Установка для Windows 10/11
cd /d "%~dp0"
echo === TinyDictation Windows Installer ===
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install_windows.ps1" -Launch
if errorlevel 1 (
    echo.
    echo Произошла ошибка при установке. Проверьте, установлены ли Rust и C++ Build Tools.
    pause
    exit /b 1
)
echo.
echo Установка завершена! TinyDictation запущен.
pause
