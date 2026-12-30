@echo off
title MRCY External Dashboard
cd /d "%~dp0"
set NODE_EXE=node
if exist "runtime\node.exe" set NODE_EXE=runtime\node.exe
echo Starting MRCY External Dashboard + public tunnel ...
"%NODE_EXE%" launch.js
pause
