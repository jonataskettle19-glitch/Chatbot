set shell := ["powershell.exe", "-NoLogo", "-Command"]

# Lista todos os comandos da fabrica CI/CD local enterprise v4 (Android + Windows 11 + Store)
default:
    @just --list

# Roda Gates instantaneos (<0.2s): Secret Scan + Apple HIG + Ruff Rust
hig:
    python tests/secret_scan_gate.py
    python tests/apple_hig_gate.py
    ruff check backend tests --select E9,F63,F7,F82

# Roda apenas o Secret Scanner Enterprise (<50ms)
security:
    python tests/secret_scan_gate.py

# Roda todos os 6 gates de QA em paralelo + APK ARM64 Galaxy A36
qa:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -Arm64

# Compila APK ultra-rapido ARM64 para Galaxy A36 (sem QA, cache quente)
apk-a36:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -FastBuild -Arm64

# Compila APK Universal completo (todas ABIs + emulador x86_64)
apk:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -FastBuild

# Compila App Bundle (.aab) oficial da Google Play Store com ofuscacao + 6 gates QA
playstore:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -Aab -Obfuscate

# Compila binario nativo Windows 11 (Impeller x64 .exe + ZIP portatil + SHA-256 + 6 gates QA)
windows:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -Windows -Obfuscate

# Compila pacote oficial Microsoft Store (.msix + SHA-256 + 6 gates QA)
msix:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -Msix -Obfuscate

# Pipeline Enterprise completo Android ARM64 + GitHub Release ($0,00)
ship-a36:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -Arm64 -Obfuscate -Publish

# Pipeline Enterprise completo Android Universal + GitHub Release ($0,00)
ship:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -Publish

# Pipeline Enterprise completo Windows 11 + GitHub Release ($0,00)
ship-windows:
    powershell -ExecutionPolicy Bypass -File ci.ps1 -Windows -Obfuscate -Publish

# Encerra Gradle Daemon e ADB para liberar RAM imediatamente
clean-ram:
    .\android\gradlew.bat --stop
    adb kill-server
