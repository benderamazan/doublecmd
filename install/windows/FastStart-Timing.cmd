@echo off
setlocal DisableDelayedExpansion
title Double Commander - FastStart
set "LOGDIR=%TEMP%\DC-start-%RANDOM%-%RANDOM%"
mkdir "%LOGDIR%" || exit /b 1
echo Zatvori Double Commander kada se otvori. Ovde ce se prikazati vremena pokretanja.
echo.
start "" /wait "%~dp0doublecmd.exe" "--debug-log=%LOGDIR%\dc.log" --no-splash
if exist "%LOGDIR%\dc.log" (
    "%SystemRoot%\System32\findstr.exe" /b /c:"FastStart: " "%LOGDIR%\dc.log"
    del "%LOGDIR%\dc.log"
)
rmdir "%LOGDIR%"
echo.
echo Vremena su u milisekundama od inicijalizacije programa.
echo Ako nema rezultata, zatvori sve kopije programa pa pokusaj ponovo.
pause
