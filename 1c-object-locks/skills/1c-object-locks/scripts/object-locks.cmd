@echo off
rem Object locks report (1C "Object DB" locks) for running directly on the 1C server, e.g. over RDP.
rem   object-locks.cmd -InfoBase <infobase> [-User <ib user> [-Password <pwd>]] [-ClusterUser <admin> -ClusterPassword <pwd>]
rem Omit -Password when it is empty: powershell -File drops empty arguments.
if "%~1"=="" (
    echo Usage: object-locks.cmd -InfoBase ^<infobase^> [-User ^<ib user^> [-Password ^<pwd^>]] [-ClusterUser ^<admin^> -ClusterPassword ^<pwd^>]
    pause
    exit /b 2
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0object-locks.ps1" %*
exit /b %ERRORLEVEL%
