@echo off
setlocal
py -3 -c "import sys; sys.exit(sys.version_info < (3, 10))" >nul 2>&1
if errorlevel 1 goto try_python
py -3 "%~dp0monitor.py" %*
goto done

:try_python
python -c "import sys; sys.exit(sys.version_info < (3, 10))" >nul 2>&1
if errorlevel 1 goto missing
python "%~dp0monitor.py" %*
goto done

:missing
echo Install Python 3.10 or newer from https://www.python.org/downloads/windows/
echo Add Python to PATH during installation, then run this file again.

:done
pause
