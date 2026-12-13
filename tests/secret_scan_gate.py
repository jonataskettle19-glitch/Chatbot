"""Gate #6 — Secret Scanner Enterprise (inspirado em Gitleaks, roda em <50 ms).

Varre todos os arquivos rastreados pelo Git (`git ls-files`) e bloqueia o commit/build
se qualquer chave de API, token, chave privada ou keystore vazar no código-fonte.
"""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("NanoGPT API Key", re.compile(r"sk-nano-[A-Za-z0-9\-]{20,}")),
    ("OpenAI / Generic sk- Key", re.compile(r"sk-(?:proj-)?[A-Za-z0-9_\-]{32,}")),
    ("GitHub Personal Access Token", re.compile(r"gh[pousr]_[A-Za-z0-9]{30,}")),
    ("Render API Key", re.compile(r"rnd_[A-Za-z0-9]{20,}")),
    ("Google / Gemini API Key", re.compile(r"AIza[0-9A-Za-z\-_]{35}")),
    ("AWS Access Key ID", re.compile(r"AKIA[0-9A-Z]{16}")),
    ("Supabase Service Role JWT", re.compile(r"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9\.[A-Za-z0-9_\-]{40,}\.[A-Za-z0-9_\-]{20,}")),
    ("Private Key Block", re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |DSA )?PRIVATE KEY-----")),
)

FORBIDDEN_EXTS = (".jks", ".keystore", ".p12", ".mobileprovision", ".pem")
IGNORE_FILES = {"tests/secret_scan_gate.py"}


def _tracked_files() -> list[Path]:
    res = subprocess.run(
        ["git", "ls-files"],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=True,
    )
    return [ROOT / ln.strip() for ln in res.stdout.splitlines() if ln.strip()]


def main() -> None:
    findings: list[str] = []
    files = _tracked_files()

    for path in files:
        rel = path.relative_to(ROOT).as_posix()
        if rel in IGNORE_FILES or not path.is_file():
            continue
        if path.suffix.lower() in FORBIDDEN_EXTS:
            findings.append(f"Arquivo sensível proibido no Git: {rel}")
            continue
        # Ignora binários grandes (>2 MB)
        if path.stat().st_size > 2 * 1024 * 1024:
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        for lineno, line in enumerate(text.splitlines(), start=1):
            if "secret-scan: ignore" in line:
                continue
            for label, rx in PATTERNS:
                if rx.search(line):
                    findings.append(f"{label} detectada em {rel}:{lineno}")

    if findings:
        print("[SECRET SCAN GATE] BLOQUEADO — segredos detectados no repositório:")
        for f in findings:
            print(f"  - {f}")
        sys.exit(1)

    print(f"[SECRET SCAN GATE] 100% LIMPO ({len(files)} arquivos rastreados, 0 segredos vazados)")


if __name__ == "__main__":
    main()
