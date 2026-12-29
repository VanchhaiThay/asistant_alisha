@echo off
title Build Alisha.exe
cd /d "%~dp0"

set CSC=C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe
if not exist "%CSC%" (
    echo ERROR: .NET csc.exe not found at %CSC%
    pause
    exit /b 1
)

echo Compiling Alisha.exe with alisha.ico ...
if exist "alisha.ico" (
    "%CSC%" /nologo /target:winexe /out:"Alisha.exe" /win32icon:"alisha.ico" /reference:System.Windows.Forms.dll "AlishaLauncher.cs"
) else (
    "%CSC%" /nologo /target:winexe /out:"Alisha.exe" /reference:System.Windows.Forms.dll "AlishaLauncher.cs"
)

if errorlevel 1 (
    echo BUILD FAILED!
    pause
    exit /b 1
)

echo Build succeeded: %cd%\Alisha.exe

echo Packaging clean distributable folder (dist\) and Alisha-Desktop.zip ...
if exist "dist" rmdir /s /q "dist"
mkdir "dist\Alisha"
copy /y "Alisha.exe" "dist\Alisha\" >nul
copy /y "assistant.ps1" "dist\Alisha\" >nul
if exist "pdf_form_learner.py" copy /y "pdf_form_learner.py" "dist\Alisha\" >nul
if exist "remove_bg.py" copy /y "remove_bg.py" "dist\Alisha\" >nul
if exist "setup-bg-ai.bat" copy /y "setup-bg-ai.bat" "dist\Alisha\" >nul
if exist "alisha.ico" copy /y "alisha.ico" "dist\Alisha\" >nul
if exist "alisha-logo.png" copy /y "alisha-logo.png" "dist\Alisha\" >nul
if exist "alisha-hologram.png" copy /y "alisha-hologram.png" "dist\Alisha\" >nul
if exist "parts" xcopy /e /i /q /y "parts" "dist\Alisha\parts" >nul
if exist "poses" xcopy /e /i /q /y "poses" "dist\Alisha\poses" >nul

if exist "Alisha-Desktop.zip" del /f /q "Alisha-Desktop.zip"
powershell -NoProfile -Command "Compress-Archive -Path 'dist\Alisha\*' -DestinationPath 'Alisha-Desktop.zip' -Force"

echo.
echo DONE!
echo   EXE: %cd%\Alisha.exe
echo   ZIP: %cd%\Alisha-Desktop.zip
pause
