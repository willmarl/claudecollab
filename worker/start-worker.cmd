@echo off
rem Double-click to start the collab worker in Git Bash. Close the window or press Ctrl+C to stop.
setlocal
set "GITBASH=%ProgramFiles%\Git\bin\bash.exe"
if not exist "%GITBASH%" set "GITBASH=%LocalAppData%\Programs\Git\bin\bash.exe"
if not exist "%GITBASH%" (
  echo Git for Windows was not found. Install it from https://git-scm.com/download/win
  pause
  exit /b 1
)
if not exist "%~dp0worker.env" (
  echo Copy worker.env.example to worker.env and fill it in first.
  pause
  exit /b 1
)
title collab worker
"%GITBASH%" "%~dp0collab-worker.sh"
pause
