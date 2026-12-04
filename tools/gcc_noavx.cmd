:: SPDX-License-Identifier: Apache-2.0
:: Copyright (c) 2026 Lemon4ksan

@echo off
setlocal enabledelayedexpansion
set "CLANG_EXE="
for %%I in (clang.exe) do if not "%%~$PATH:I"=="" set "CLANG_EXE=%%~$PATH:I"
if not defined CLANG_EXE if exist "C:\Program Files\LLVM\bin\clang.exe" set "CLANG_EXE=C:\Program Files\LLVM\bin\clang.exe"
set "GCC_EXE="
for %%I in (gcc.exe) do if not "%%~$PATH:I"=="" set "GCC_EXE=%%~$PATH:I"
set "MINGW_ROOT="
if defined CLANG_EXE if defined GCC_EXE (
    for %%I in ("!GCC_EXE!") do set "GCC_BIN=%%~dpI"
    for %%I in ("!GCC_BIN!..") do set "MINGW_ROOT=%%~fI"
    if not exist "!MINGW_ROOT!\x86_64-w64-mingw32" set "MINGW_ROOT="
)
if defined CLANG_EXE if defined MINGW_ROOT (
    if "%~1"=="--version" (
        "!CLANG_EXE!" --version
        exit /b !ERRORLEVEL!
    )
    "!CLANG_EXE!" --target=x86_64-w64-mingw32 --sysroot="!MINGW_ROOT!" -Wno-attributes %* -Wl,--stack,33554432
    exit /b !ERRORLEVEL!
)
gcc %* -mno-avx -Wl,--stack,33554432
