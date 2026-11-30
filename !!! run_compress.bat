@echo off
rem Double click to compress everything from src to out (GPU, CQ 28).
rem Output names get the suffix " --" (space and two hyphens) before the extension.
rem Files already ending with it, or tagged in metadata by this script, are skipped.
rem To re-compress such files too, edit the line below and add -Recompress at the end.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0compress.ps1" -Src "%~dp0src" -Out "%~dp0out" %*
echo.
pause
