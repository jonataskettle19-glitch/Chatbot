<#
.SYNOPSIS
  Enterprise Local CI/CD Factory v3 — Bare-Metal 8C/12T (Superior ao GitHub Actions, R$ 0,00).
  Executa 6 GATES DE QA 100% EM PARALELO:
    1. Secret Scan Gate (zero chaves/tokens/keystores vazados)
    2. Apple HIG Enterprise Gate (OLED, >=44pt, WWDC18/23, Reduce Motion, Haptics, Grabber, Zero Legado)
    3. Ruff Rust Linter (Python)
    4. Flutter Static Analyzer
    5. Flutter Widget + Touch Robot + Responsive Overflow Tests (320x640@2.0x + 412x915)
    6. Pytest Backend Tests
  Compila APK (Universal ou ARM64 Galaxy A36) ou AAB Play Store com ofuscacao opcional (--obfuscate),
  calcula checksum SHA-256 verificavel, encerra Gradle para liberar RAM e publica direto no GitHub Releases.
#>
param(
  [switch]$FastBuild,
  [switch]$Arm64,
  [switch]$Aab,
  [switch]$Obfuscate,
  [switch]$Publish
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $RepoRoot

# Garante gh, just, uv e ruff no PATH mesmo em shells antigos
$extraPaths = @(
  "$env:LOCALAPPDATA\Microsoft\WinGet\Links",
  "$env:APPDATA\Python\Python311\Scripts"
)
foreach ($ep in $extraPaths) {
  if ((Test-Path $ep) -and ($env:Path -notlike "*$ep*")) {
    $env:Path = "$ep;$env:Path"
  }
}

$totalSw = [System.Diagnostics.Stopwatch]::StartNew()
$stages = @()
$artifactPath = ""

try {
  if ($Publish) {
    $dirty = git status --porcelain
    if ($dirty) {
      throw "Repositorio com alteracoes nao commitadas. Faca commit antes de publicar release (-Publish)."
    }
  }

  if (-not $FastBuild) {
    Write-Host "`n>>> [1. QA PARALELO MULTI-CORE (6 GATES): Secrets + Apple HIG + Ruff + Flutter Analyze + Flutter Tests + Pytest]" -ForegroundColor Cyan
    $qaSw = [System.Diagnostics.Stopwatch]::StartNew()

    $jSecret = Start-Job -ScriptBlock {
      param($r)
      Set-Location $r
      $out = python tests/secret_scan_gate.py 2>&1
      [PSCustomObject]@{ Name = "Secret Scan Gate"; Code = $LASTEXITCODE; Out = ($out -join "`n") }
    } -ArgumentList $RepoRoot

    $jHig = Start-Job -ScriptBlock {
      param($r)
      Set-Location $r
      $out = python tests/apple_hig_gate.py 2>&1
      [PSCustomObject]@{ Name = "Apple HIG Gate"; Code = $LASTEXITCODE; Out = ($out -join "`n") }
    } -ArgumentList $RepoRoot

    $jRuff = Start-Job -ScriptBlock {
      param($r, $p)
      $env:Path = $p
      Set-Location $r
      $out = ruff check backend tests --select E9,F63,F7,F82 2>&1
      [PSCustomObject]@{ Name = "Ruff Rust Linter"; Code = $LASTEXITCODE; Out = ($out -join "`n") }
    } -ArgumentList $RepoRoot, $env:Path

    $jAnalyze = Start-Job -ScriptBlock {
      param($r, $p)
      $env:Path = $p
      Set-Location $r
      $out = flutter analyze --no-fatal-infos 2>&1
      [PSCustomObject]@{ Name = "Flutter Analyze"; Code = $LASTEXITCODE; Out = ($out -join "`n") }
    } -ArgumentList $RepoRoot, $env:Path

    $jFTest = Start-Job -ScriptBlock {
      param($r, $p)
      $env:Path = $p
      Set-Location $r
      $out = flutter test --reporter compact 2>&1
      [PSCustomObject]@{ Name = "Flutter Tests"; Code = $LASTEXITCODE; Out = ($out -join "`n") }
    } -ArgumentList $RepoRoot, $env:Path

    $jPy = Start-Job -ScriptBlock {
      param($r, $p)
      $env:Path = $p
      Set-Location $r
      $out = pytest -q tests/test_instant_pool.py 2>&1
      [PSCustomObject]@{ Name = "Python Backend Tests"; Code = $LASTEXITCODE; Out = ($out -join "`n") }
    } -ArgumentList $RepoRoot, $env:Path

    $jobs = @($jSecret, $jHig, $jRuff, $jAnalyze, $jFTest, $jPy)
    Wait-Job $jobs | Out-Null
    $results = $jobs | Receive-Job
    Remove-Job $jobs -Force
    $qaSw.Stop()

    $failed = @()
    foreach ($res in $results) {
      if ($res.Code -eq 0) {
        $lastLine = ($res.Out -split "`n" | Where-Object { $_.Trim() -ne "" } | Select-Object -Last 1)
        Write-Host ("    [OK] {0,-22} -> {1}" -f $res.Name, $lastLine) -ForegroundColor Green
      } else {
        Write-Host ("    [FAIL] {0}" -f $res.Name) -ForegroundColor Red
        Write-Host $res.Out
        $failed += $res.Name
      }
    }
    $qaSec = [math]::Round($qaSw.Elapsed.TotalSeconds, 1)
    $stages += [PSCustomObject]@{ Stage = "1. Parallel QA (6 Gates)"; Seconds = $qaSec }
    if ($failed.Count -gt 0) {
      throw "QA paralelo falhou em: $($failed -join ', ')"
    }
    Write-Host "    Todos os 6 gates aprovados em paralelo ($qaSec s)!" -ForegroundColor Green
  }

  $obfArgs = @()
  if ($Obfuscate) {
    $obfArgs = @("--obfuscate", "--split-debug-info=build/symbols")
  }

  if ($Aab) {
    $buildLabel = "2. Release Play Store AAB" + $(if ($Obfuscate) { " (Ofuscado)" } else { "" })
    Write-Host "`n>>> [$buildLabel]" -ForegroundColor Cyan
    $bSw = [System.Diagnostics.Stopwatch]::StartNew()
    flutter build appbundle --release --no-pub @obfArgs
    if ($LASTEXITCODE -ne 0) { throw "flutter build appbundle failed ($LASTEXITCODE)" }
    $artifactPath = "$RepoRoot\build\app\outputs\bundle\release\app-release.aab"
  } elseif ($Arm64) {
    $buildLabel = "2. Release APK ARM64 (Galaxy A36 Turbo)" + $(if ($Obfuscate) { " (Ofuscado)" } else { "" })
    Write-Host "`n>>> [$buildLabel]" -ForegroundColor Cyan
    $bSw = [System.Diagnostics.Stopwatch]::StartNew()
    flutter build apk --release --no-pub --target-platform android-arm64 @obfArgs
    if ($LASTEXITCODE -ne 0) { throw "flutter build apk failed ($LASTEXITCODE)" }
    $artifactPath = "$RepoRoot\build\app\outputs\flutter-apk\app-release.apk"
  } else {
    $buildLabel = "2. Release APK Universal (Todas ABIs)" + $(if ($Obfuscate) { " (Ofuscado)" } else { "" })
    Write-Host "`n>>> [$buildLabel]" -ForegroundColor Cyan
    $bSw = [System.Diagnostics.Stopwatch]::StartNew()
    flutter build apk --release --no-pub @obfArgs
    if ($LASTEXITCODE -ne 0) { throw "flutter build apk failed ($LASTEXITCODE)" }
    $artifactPath = "$RepoRoot\build\app\outputs\flutter-apk\app-release.apk"
  }

  $bSw.Stop()
  $bSec = [math]::Round($bSw.Elapsed.TotalSeconds, 1)
  $stages += [PSCustomObject]@{ Stage = $buildLabel; Seconds = $bSec }
  Write-Host "    OK ($bSec s)" -ForegroundColor Green

  $sha256 = ""
  if (Test-Path $artifactPath) {
    $sha256 = (Get-FileHash -Path $artifactPath -Algorithm SHA256).Hash.ToLowerInvariant()
  }

  if ($Publish) {
    Write-Host "`n>>> [3. Publish GitHub Releases ($0,00 — Zero Actions Minutes)]" -ForegroundColor Cyan
    $pSw = [System.Diagnostics.Stopwatch]::StartNew()
    $verLine = Select-String -Path "$RepoRoot\pubspec.yaml" -Pattern '^version:\s*([0-9]+\.[0-9]+\.[0-9]+)' | Select-Object -First 1
    if (-not $verLine) { throw "Versao nao encontrada no pubspec.yaml" }
    $ver = $verLine.Matches[0].Groups[1].Value
    $tag = "v$ver"
    $ext = if ($Aab) { "aab" } else { "apk" }
    $suffix = if ($Arm64 -and -not $Aab) { "-arm64" } else { "" }
    $assetName = "Chatbot-$tag$suffix.$ext"
    $ctype = if ($Aab) { "application/octet-stream" } else { "application/vnd.android.package-archive" }
    python -c "
import subprocess
from pathlib import Path
import httpx

repo = 'jonataskettle19-glitch/Chatbot'
tag = '$tag'
asset_name = '$assetName'
sha = '$sha256'
art = Path(r'$artifactPath')
assert art.exists(), f'Artefato ausente: {art}'
cred = subprocess.run(['git', 'credential', 'fill'], input='protocol=https\nhost=github.com\n\n', capture_output=True, text=True, check=True)
token = next(l.split('=',1)[1].strip() for l in cred.stdout.splitlines() if l.startswith('password='))
hdr = {'Authorization': f'Bearer {token}', 'Accept': 'application/vnd.github+json', 'X-GitHub-Api-Version': '2022-11-28'}
subprocess.run(['git', 'tag', '-f', tag], check=True)
subprocess.run(['git', 'push', '-f', 'origin', tag], check=True)
with httpx.Client(timeout=180.0, follow_redirects=False) as c:
    r = c.get(f'https://api.github.com/repos/{repo}/releases/tags/{tag}', headers=hdr)
    if r.status_code == 200:
        rel = r.json()
        for a in rel.get('assets', []):
            if a.get('name') == asset_name:
                c.delete(a['url'], headers=hdr)
    else:
        cr = c.post(f'https://api.github.com/repos/{repo}/releases', headers=hdr, json={'tag_name': tag, 'name': f'Chatbot {tag}', 'body': f'Enterprise Local CI/CD Factory v3 {tag}\nSHA-256: {sha}', 'draft': False, 'prerelease': False})
        cr.raise_for_status()
        rel = cr.json()
    up_url = rel['upload_url'].split('{',1)[0] + f'?name={asset_name}'
    data = art.read_bytes()
    ur = c.post(up_url, headers={**hdr, 'Content-Type': '$ctype'}, content=data)
    ur.raise_for_status()
    dl = ur.json()['browser_download_url']
    hr = c.head(dl)
    assert hr.status_code in (200, 302), f'HEAD falhou: {hr.status_code}'
    print(f'PUBLICADO ({len(data)/1048576:.2f} MB, HTTP {hr.status_code}): {dl}')
"
    if ($LASTEXITCODE -ne 0) { throw "Publish failed ($LASTEXITCODE)" }
    $pSw.Stop()
    $stages += [PSCustomObject]@{ Stage = "3. Publish GitHub Release"; Seconds = [math]::Round($pSw.Elapsed.TotalSeconds, 1) }
  }
} finally {
  if (Test-Path "$RepoRoot\android\gradlew.bat") {
    Write-Host "`n>>> Liberando RAM (encerrando Gradle Daemon)..." -ForegroundColor DarkGray
    & "$RepoRoot\android\gradlew.bat" --stop | Out-Null
  }
}

$totalSw.Stop()
$artInfo = if ($artifactPath) { Get-Item $artifactPath -ErrorAction SilentlyContinue } else { $null }
Write-Host "`n================ ENTERPRISE LOCAL CI/CD FACTORY v3 ================" -ForegroundColor Yellow
$stages | Format-Table -AutoSize
if ($artInfo) {
  Write-Host ("ARTEFATO : {0} ({1:N2} MB)" -f $artInfo.FullName, ($artInfo.Length/1MB)) -ForegroundColor Cyan
  Write-Host ("SHA-256  : {0}" -f $sha256) -ForegroundColor DarkCyan
}
Write-Host ("TEMPO TOTAL: {0:N1}s  |  CUSTO: R$ 0,00 (Zero GitHub Actions)" -f $totalSw.Elapsed.TotalSeconds) -ForegroundColor Green
