@echo off
title Alisha - Enable AI Background Removal
cd /d "%~dp0"

echo ========================================================
echo   Alisha Optional Setup: AI Background Removal (rembg)
echo ========================================================
echo.
echo This installs rembg (U2Net/ONNX) inside a private local
echo folder (.rembg-venv) so Alisha can cleanly cut out any
echo complex photo or anime background with zero blur.
echo.

where py >nul 2>nul
if %errorlevel%==0 (
    set PYCMD=py -3.13
    py -3.13 -c "print('ok')" >nul 2>nul
    if errorlevel 1 set PYCMD=py -3.12
    %PYCMD% -c "print('ok')" >nul 2>nul
    if errorlevel 1 set PYCMD=py -3
) else (
    where python >nul 2>nul
    if errorlevel 1 (
        echo ERROR: Python 3.11-3.13 is not installed.
        echo Download Python 3.13 from https://www.python.org/downloads/
        echo Make sure to check "Add Python to PATH" during install.
        pause
        exit /b 1
    )
    set PYCMD=python
)

echo Using: %PYCMD%
echo Creating virtual environment (.rembg-venv) ...
%PYCMD% -m venv ".rembg-venv"
if errorlevel 1 (
    echo Failed to create .rembg-venv.
    pause
    exit /b 1
)

echo Installing rembg[cpu] and pillow (this takes ~1 minute) ...
".rembg-venv\Scripts\python.exe" -m pip install --upgrade pip
".rembg-venv\Scripts\python.exe" -m pip install "rembg[cpu]" pillow
if errorlevel 1 (
    echo Installation failed. Check your internet connection.
    pause
    exit /b 1
)

echo.
echo DONE! AI Background Removal is now enabled in Alisha.
echo Open Alisha Settings -> Hologram Picture -> Auto-remove background!
pause
