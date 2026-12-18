@echo off
chcp 65001 >nul
title DinoCam
cd /d "%~dp0"

if not exist ".venv\Scripts\python.exe" (
    echo Первый запуск: создаю окружение и ставлю библиотеки...
    py -3.12 -m venv .venv 2>nul || py -3.11 -m venv .venv 2>nul || py -3.13 -m venv .venv 2>nul || python -m venv .venv
    if not exist ".venv\Scripts\python.exe" (
        echo Python не найден. Установи Python 3.12 с python.org
        pause
        exit /b 1
    )
    ".venv\Scripts\python.exe" -m pip install --upgrade pip -q
    ".venv\Scripts\python.exe" -m pip install -r requirements.txt
)

".venv\Scripts\python.exe" app.py %*
