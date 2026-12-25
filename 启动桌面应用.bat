@echo off
chcp 65001 >nul
cd /d "%~dp0server"
rem Prefer the py launcher (usually includes tkinter); fall back to python
where py >nul 2>nul
if %errorlevel%==0 (
    py desktop_app.py
) else (
    python desktop_app.py
)
if errorlevel 1 (
    echo.
    echo [ERROR] desktop window failed. If "No module named tkinter" appears:
    echo   use a Python from python.org (it includes tkinter), or run start-server.bat.
    pause
)
