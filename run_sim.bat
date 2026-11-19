@echo off
setlocal
REM AI [105]: optional per-run overrides (DRAEM_TRACE / DRAEM_TRACE_FROM / DRAEM_CORES / DRAEM_CYCLES); setlocal keeps them out of the queue window
if exist "%~dp0trace_config.bat" call "%~dp0trace_config.bat"
cd /d "%~dp0rust_rt_arch_sim\src"
if exist run_ai.done del run_ai.done
if "%DRAEM_CYCLES%"=="" set DRAEM_CYCLES=5000000
if "%DRAEM_TRACE%"=="" set DRAEM_TRACE=0
if "%DRAEM_CORES%"=="" set DRAEM_CORES=0,6170
REM AI [169b]: a run that fails before its first simulated cycle (e.g. a startup memory failure) is retried once after 60 s.
set TRIES=0
:launch
set /a TRIES+=1
echo START %DATE% %TIME% cycles=%DRAEM_CYCLES% trace=%DRAEM_TRACE% try=%TRIES% > run_ai.log
(echo %DRAEM_CORES%& echo.) | cargo run --release >> run_ai.log 2>&1
set RC=%ERRORLEVEL%
echo EXIT CODE %RC% >> run_ai.log
echo END %DATE% %TIME% >> run_ai.log
if "%RC%"=="0" goto finished
if %TRIES% GEQ 2 goto finished
findstr /b /c:"Finished Cycle" run_ai.log >nul && goto finished
copy /y run_ai.log run_ai_failstart_%TRIES%.log >nul
timeout /t 60 /nobreak >nul
goto launch
:finished
echo done > run_ai.done
