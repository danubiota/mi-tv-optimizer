@echo off
title Mi TV Optimizer - Painel Local Android TV
cd /d "%~dp0"
echo Iniciando o Mi TV Optimizer...
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0server.ps1"
if errorlevel 1 (
  echo.
  echo Ocorreu um erro ao executar o servidor. Pressione qualquer tecla para fechar.
  pause >nul
)
