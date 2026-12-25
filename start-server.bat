@echo off
chcp 65001 >nul
cd /d "%~dp0server"
where py >nul 2>nul
if %errorlevel%==0 (
    py -3 bridge_server.py --port 8765
) else (
    python bridge_server.py --port 8765
)
echo.
echo 服务已停止。按任意键关闭窗口...
pause >nul
