# Task runner recipes for kometa-fm

set windows-shell := ["powershell.exe", "-NoLogo", "-ExecutionPolicy", "Bypass", "-Command"]

default:
    @just --list

check target=".":
    goose-lit check "{{ target }}"

test pattern="tests":
    goose-lit "{{ pattern }}"

lit pattern="tests":
    goose-lit "{{ pattern }}"

crap target="." threshold="25.0":
    goose-lit crap "{{ target }}" --threshold {{ threshold }}

fmt:
    goose format .

fmt-check:
    goose format --check .

[unix]
build-cli:
    mkdir -p bin
    goose build -O2 -o bin/kometa-fm cli/main.goose

[windows]
build-cli:
    New-Item -ItemType Directory -Force -Path bin | Out-Null
    $env:GOOSE_CC = (Resolve-Path tools/gcc_noavx.cmd).Path; goose build -O2 -o bin/kometa-fm.exe cli/main.goose

license-check:
    python tools/licensing.py --check

license-fix:
    python tools/licensing.py --fix

lint:
    ruff check tools/
