@echo off
rem ASCII-only on purpose: cmd.exe reparses this file per byte offset and
rem non-ASCII bytes break the parser (infinite "'rt' is not recognized" loop).
setlocal EnableExtensions
cd /d "%~dp0" || exit /b 1

set "PS1=%~dp0local-stack.ps1"

if not exist "%PS1%" (
    echo [error] local-stack.ps1 not found next to this script.
    pause
    exit /b 1
)

rem Direct mode: local-stack.bat start^|stop^|restart^|status [extra ps1 args]
if not "%~1"=="" goto :direct

:menu
echo.
echo ==================================================
echo   gramsrv local stack - no Docker
echo   PostgreSQL + Redis + telesrv
echo ==================================================
echo.
echo   1 - start
echo   2 - stop
echo   3 - restart
echo   4 - status
echo   5 - setup     install portable postgres + redis (~330 MB, once)
echo   Q - quit
echo.
choice /c 12345Q /n /m "Select action: "
echo.

if errorlevel 6 goto :quit
if errorlevel 5 goto :setup
if errorlevel 4 goto :status
if errorlevel 3 goto :restart
if errorlevel 2 goto :stop
if errorlevel 1 goto :start

goto :menu

:setup
echo.
call :run setup
goto :done

:start
echo.
call :run start
goto :done

:stop
echo.
call :run stop
goto :done

:restart
echo.
call :run restart
goto :done

:status
echo.
call :run status
goto :done

:done
echo.
choice /c YN /n /m "Back to menu? [Y/N] "
echo.
if errorlevel 2 goto :quit
if errorlevel 1 goto :menu

:quit
echo.
echo Bye.
exit /b 0

:direct
set "ACTION=%~1"
shift
echo.
call :run %ACTION% %1 %2 %3 %4 %5 %6 %7 %8
echo.
pause
exit /b %ERRORLEVEL%

:run
echo [panel] %PS1% %*
powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
exit /b %ERRORLEVEL%