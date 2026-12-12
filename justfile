set shell := ["powershell.exe", "-NoLogo", "-Command"]

# Lista todos os comandos da esteira CI/CD local enterprise
default:
    @just --list

# Roda apenas o Gate Apple HIG + Ruff Rust (<0.2s)
hig:
    python tests/apple_hig_gate.py
    ruff check backend tests --select E9,F63,F7,F82

# Roda todos os 5 gates de QA em paralelo + APK ARM64 Galaxy A36 (Apple HIG + Ruff + Flutter + Pytest)
qa:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -Arm64

# Compila APK ultra-rapido ARM64 para Galaxy A36 (2x mais rapido, ~22 MB)
apk-a36:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -FastBuild -Arm64

# Compila APK Universal completo (todas ABIs + emulador x86_64)
apk:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -FastBuild

# Pipeline Enterprise completo: 5 Gates QA paralelos + APK ARM64 Galaxy A36 + GitHub Release ($0,00)
ship-a36:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -Arm64 -Publish

# Pipeline Enterprise completo: 5 Gates QA paralelos + APK Universal + GitHub Release ($0,00)
ship:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -Publish

# Encerra Gradle Daemon e ADB para liberar RAM imediatamente
clean-ram:
    .\android\gradlew.bat --stop
    adb kill-server
