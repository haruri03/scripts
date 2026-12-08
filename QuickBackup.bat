
@echo off
setlocal EnableExtensions

set "SRC=%~1"
set "DST=%~2"
set "THREADS=4"

if not defined SRC set /p "SRC=Source path: "
if not defined DST set /p "DST=Destination path: "

set "SRC=%SRC:"=%"
set "DST=%DST:"=%"

if not defined SRC exit /b 1
if not defined DST exit /b 1

if not exist "%SRC%\." (
    echo Source directory not found!
    pause
    exit /b 1
)

for %%I in ("%SRC%\.") do set "SRC=%%~fI"
for %%I in ("%DST%\.") do set "DST=%%~fI"

if /I "%SRC%"=="%DST%" (
    echo Source and destination cannot be identical!
    pause
    exit /b 1
)

echo.
echo Source:      %SRC%
echo Destination: %DST%
echo Threads:     %THREADS%
echo.

choice /C YN /M "Start backup"
if errorlevel 2 exit /b 0

robocopy "%SRC%\." "%DST%\." /E /Z /MT:%THREADS% /R:1 /W:1 /COPY:DAT /DCOPY:DAT /FFT /XJ /XD "System Volume Information" "$RECYCLE.BIN"

set "RC=%ERRORLEVEL%"

attrib -H -S "%DST%" >nul 2>&1

echo.
if %RC% GEQ 8 (
    echo Backup failed. Robocopy code: %RC%
    pause
    exit /b %RC%
)

echo Backup completed. Robocopy code: %RC%
pause
exit /b 0
