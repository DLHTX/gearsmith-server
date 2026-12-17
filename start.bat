@echo off
rem GEARSMITH co-op server for Windows. Put this file next to the exported
rem server (gearsmith-server.exe) and double-click it. The settings are in
rem server.cfg beside it (written with defaults on the first start); bans.cfg,
rem server.key, server.crt and the mods folder live here too.
rem Close the window or press Ctrl+C to stop the server.
setlocal
cd /d "%~dp0"
title GEARSMITH Server

set "EXE="
if exist "gearsmith-server.console.exe" set "EXE=gearsmith-server.console.exe"
if not defined EXE if exist "gearsmith-server.exe" set "EXE=gearsmith-server.exe"
if not defined EXE for %%F in (*.exe) do if not defined EXE set "EXE=%%F"
if not defined EXE (
	echo Cannot find gearsmith-server.exe next to start.bat.
	goto :end
)

echo Starting %EXE% ^(settings: %CD%\server.cfg^)
echo.
rem gearsmith-server.exe is a window program and cannot write to this window
rem by itself. gearsmith-server.console.exe (Godot's console wrapper, made by
rem the export when the windows_release_x86_64_console.exe template is
rem installed, or a copy of Godot_v4.6.1-stable_win64_console.exe renamed) runs
rem it with this window as its console: the log shows line by line. Without
rem the wrapper the log comes through a pipe (findstr prints every line), in
rem bursts rather than line by line.
if /i "%EXE:~-12%"==".console.exe" (
	"%~dp0%EXE%" --headless -- --config=server.cfg %*
) else (
	"%~dp0%EXE%" --headless -- --config=server.cfg %* 2>&1 | findstr "^"
)
echo.
echo The server stopped. If it did not start, the reason is in the lines above
echo (a port in use: another server is running, or change port in server.cfg).

:end
echo.
pause
