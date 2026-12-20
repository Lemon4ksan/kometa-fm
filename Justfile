# Task runner recipes for kometa-fm

set windows-shell := ["powershell.exe", "-NoLogo", "-ExecutionPolicy", "Bypass", "-Command"]

default:
    @just --list

setup-loon:
    python tools/gen_loon_platform.py

check target=".":
    python tools/gen_loon_platform.py
    goose-lit check "{{ target }}"

[unix]
test pattern="tests" *args:
    #!/usr/bin/env sh
    set -eu
    if [ -z "${CLUTCH_DISABLE:-}" ] || [ "${CLUTCH_DISABLE:-}" = "0" ]; then
        if command -v clutch >/dev/null 2>&1; then
            export GOOSE_CC=clutch
        fi
    fi
    goose-lit "{{ pattern }}" {{ args }}

[windows]
test pattern="tests" *args:
    $env:GOOSE_CC = (Resolve-Path tools/gcc_noavx.cmd).Path; goose-lit "{{ pattern }}" {{ args }}

[unix]
lit pattern="tests" *args:
    #!/usr/bin/env sh
    set -eu
    if [ -z "${CLUTCH_DISABLE:-}" ] || [ "${CLUTCH_DISABLE:-}" = "0" ]; then
        if command -v clutch >/dev/null 2>&1; then
            export GOOSE_CC=clutch
        fi
    fi
    goose-lit "{{ pattern }}" {{ args }}

[windows]
lit pattern="tests" *args:
    $env:GOOSE_CC = (Resolve-Path tools/gcc_noavx.cmd).Path; goose-lit "{{ pattern }}" {{ args }}

crap target="." threshold="25.0":
    goose-lit crap "{{ target }}" --threshold {{ threshold }}

fmt:
    goose format .

fmt-check:
    goose format --check .

[unix]
build-cli:
    #!/usr/bin/env sh
    set -eu
    mkdir -p bin
    if [ -z "${CLUTCH_DISABLE:-}" ] || [ "${CLUTCH_DISABLE:-}" = "0" ]; then
        if command -v clutch >/dev/null 2>&1; then
            export GOOSE_CC=clutch
        fi
    fi
    goose build -O2 -o bin/kometa-fm cli/main.goose

[windows]
build-cli:
    New-Item -ItemType Directory -Force -Path bin | Out-Null
    $env:GOOSE_CC = (Resolve-Path tools/gcc_noavx.cmd).Path; goose build -O2 -o bin/kometa-fm.exe cli/main.goose

[unix]
build-daemon:
    #!/usr/bin/env sh
    set -eu
    mkdir -p bin
    if [ -z "${CLUTCH_DISABLE:-}" ] || [ "${CLUTCH_DISABLE:-}" = "0" ]; then
        if command -v clutch >/dev/null 2>&1; then
            export GOOSE_CC=clutch
        fi
    fi
    goose build -O2 -o bin/kometa-d daemon/main.goose

[windows]
build-daemon:
    New-Item -ItemType Directory -Force -Path bin | Out-Null
    $env:GOOSE_CC = (Resolve-Path tools/gcc_noavx.cmd).Path; goose build -O2 -o bin/kometa-d.exe daemon/main.goose

[unix]
build-tui:
    #!/usr/bin/env sh
    set -eu
    mkdir -p bin
    python tools/gen_loon_platform.py
    if [ -z "${CLUTCH_DISABLE:-}" ] || [ "${CLUTCH_DISABLE:-}" = "0" ]; then
        if command -v clutch >/dev/null 2>&1; then
            export GOOSE_CC=clutch
        fi
    fi
    goose build -O2 -o bin/kometa-tui tui/main.goose

[windows]
build-tui:
    New-Item -ItemType Directory -Force -Path bin | Out-Null
    python tools/gen_loon_platform.py
    $env:GOOSE_CC = (Resolve-Path tools/gcc_noavx.cmd).Path; goose build -O2 -o bin/kometa-tui.exe tui/main.goose

[unix]
build-ctl:
    #!/usr/bin/env sh
    set -eu
    mkdir -p bin
    if [ -z "${CLUTCH_DISABLE:-}" ] || [ "${CLUTCH_DISABLE:-}" = "0" ]; then
        if command -v clutch >/dev/null 2>&1; then
            export GOOSE_CC=clutch
        fi
    fi
    goose build -O2 -o bin/kometa-ctl ctl/main.goose

[windows]
build-ctl:
    New-Item -ItemType Directory -Force -Path bin | Out-Null
    $env:GOOSE_CC = (Resolve-Path tools/gcc_noavx.cmd).Path; goose build -O2 -o bin/kometa-ctl.exe ctl/main.goose

[unix]
build-plugins:
    #!/usr/bin/env sh
    set -eu
    mkdir -p bin
    if [ -z "${CLUTCH_DISABLE:-}" ] || [ "${CLUTCH_DISABLE:-}" = "0" ]; then
        if command -v clutch >/dev/null 2>&1; then
            export GOOSE_CC=clutch
        fi
    fi
    goose build -O2 -o plugins/sources/soloist/kometa-soloist plugins/sources/soloist/soloist.goose
    cp plugins/sources/soloist/kometa-soloist bin/kometa-soloist

[windows]
build-plugins:
    New-Item -ItemType Directory -Force -Path bin | Out-Null
    $env:GOOSE_CC = (Resolve-Path tools/gcc_noavx.cmd).Path; goose build -O2 -o plugins/sources/soloist/kometa-soloist.exe plugins/sources/soloist/soloist.goose; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    Copy-Item -Force plugins/sources/soloist/kometa-soloist.exe bin/kometa-soloist.exe

[unix]
test-plugins:
    #!/usr/bin/env sh
    set -eu
    mkdir -p bin
    if [ -z "${CLUTCH_DISABLE:-}" ] || [ "${CLUTCH_DISABLE:-}" = "0" ]; then
        if command -v clutch >/dev/null 2>&1; then
            export GOOSE_CC=clutch
        fi
    fi
    goose check plugins/sources/soloist/soloist.goose
    goose build -O2 -o bin/soloist_protocol_test plugins/sources/soloist/tests/soloist_protocol_test.goose
    ./bin/soloist_protocol_test

[windows]
test-plugins:
    New-Item -ItemType Directory -Force -Path bin | Out-Null
    $env:GOOSE_CC = (Resolve-Path tools/gcc_noavx.cmd).Path; goose check plugins/sources/soloist/soloist.goose; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; goose build -O2 -o bin/soloist_protocol_test.exe plugins/sources/soloist/tests/soloist_protocol_test.goose; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; & .\bin\soloist_protocol_test.exe

[unix]
bloat target="--last" top="10" sort="text":
    clutch bloat "{{ target }}" --top "{{ top }}" --sort "{{ sort }}"

[windows]
bloat target="--last" top="10" sort="text":
    $clutch = (Get-Command clutch.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source); if (-not $clutch -and (Test-Path 'C:\dev\tools\bin\clutch.exe')) { $clutch = 'C:\dev\tools\bin\clutch.exe' }; if (-not $clutch) { throw 'clutch.exe not found on PATH or C:\dev\tools\bin\clutch.exe' }; & $clutch bloat "{{ target }}" --top "{{ top }}" --sort "{{ sort }}"

[unix]
clutch-doctor:
    clutch doctor

[windows]
clutch-doctor:
    $clutch = (Get-Command clutch.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source); if (-not $clutch -and (Test-Path 'C:\dev\tools\bin\clutch.exe')) { $clutch = 'C:\dev\tools\bin\clutch.exe' }; if (-not $clutch) { throw 'clutch.exe not found on PATH or C:\dev\tools\bin\clutch.exe' }; & $clutch doctor

logbook:
    python tools/logbook.py

logbook-check:
    python tools/logbook.py --check

license-check:
    python tools/licensing.py --check

license-fix:
    python tools/licensing.py --fix

lint:
    ruff check tools/

oracle *args:
    python tools/diff_oracle.py {{ args }}

oracle-debug *args:
    python tools/diff_oracle.py --debug {{ args }}

fuzz mode="debug" max_iters="2048" *args:
    python tools/fuzz_kometa.py --mode "{{ mode }}" --max-iters "{{ max_iters }}" {{ args }}

bench loops="100" *args:
    python tools/bench_codecs.py --build --loops "{{ loops }}" {{ args }}

wasm-check *args:
    python tools/verify_wasm32.py {{ args }}
