"""Gate automatizado de conformidade Apple HIG Enterprise (roda em <80 ms antes de cada build)."""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LIB = ROOT / "lib"


def _read(rel: str) -> str:
    p = ROOT / rel
    assert p.exists(), f"Arquivo obrigatório ausente: {rel}"
    return p.read_text(encoding="utf-8")


def main() -> None:
    failures: list[str] = []

    # 1. Tokens Apple HIG: OLED #000000, System Blue #0A84FF e alvo tátil mínimo >= 44 pt
    tokens = _read("lib/theme/chatbot_tokens.dart")
    if "0xFF000000" not in tokens:
        failures.append("Tokens: fundo OLED puro #000000 ausente.")
    if "0xFF0A84FF" not in tokens:
        failures.append("Tokens: Apple System Blue #0A84FF ausente.")
    m_touch = re.search(r"kMinTouchTarget\s*=\s*([0-9.]+)", tokens)
    if not m_touch or float(m_touch.group(1)) < 44.0:
        failures.append("Tokens: kMinTouchTarget abaixo do mínimo Apple HIG (44.0 pt).")

    # 2. Física real de molas Apple (CupertinoMotion via motor)
    motion = _read("lib/theme/chatbot_motion.dart")
    if "CupertinoMotion" not in motion:
        failures.append("Motion: CupertinoMotion ausente em chatbot_motion.dart.")

    # 3. Zero SelectableText em bolhas (evita linhas cortadas e briga de scroll) + disclosures fechados por padrão
    bubble = _read("lib/widgets/chat_message_bubble.dart")
    if "SelectableText" in bubble:
        failures.append("Bubble: SelectableText detectado (proibido — usar Text.rich + SelectionArea apenas finalizado).")
    if "bool _thoughtExpanded = false;" not in bubble or "bool _webExpanded = false;" not in bubble:
        failures.append("Bubble: pensamento e fontes web devem iniciar fechados (false) por padrão.")

    # 4. Compositor Apple HIG: Bottom Sheet em vez de PopupMenuButton torto
    composer = _read("lib/widgets/grok_composer.dart")
    if "PopupMenuButton" in composer:
        failures.append("Composer: PopupMenuButton detectado (proibido pela Apple HIG — usar Modal Sheet).")
    if "sheet-web-search-tile" not in composer:
        failures.append("Composer: opção Pesquisar na web deve estar dentro da folha +.")

    # 5. Zero legado (Modal / Kaggle / FSRS) em toda a árvore lib/
    for dart_file in LIB.rglob("*.dart"):
        txt = dart_file.read_text(encoding="utf-8")
        for forbidden in ("fsrs", "kaggle", "modal.run"):
            # Ignora comentários explicativos de documentação "zero legado..."
            code_lines = [ln for ln in txt.splitlines() if not ln.lstrip().startswith("//")]
            if any(forbidden in ln.lower() for ln in code_lines):
                failures.append(f"Legado '{forbidden}' encontrado em código ativo: {dart_file.relative_to(ROOT)}")

    # 6. Paridade de versão entre pubspec.yaml e backend/render_proxy.py
    pub = _read("pubspec.yaml")
    proxy = _read("backend/render_proxy.py")
    m_pub = re.search(r"^version:\s*([0-9]+\.[0-9]+\.[0-9]+)", pub, re.M)
    m_prx = re.search(r'version="([0-9]+\.[0-9]+\.[0-9]+)"', proxy)
    if m_pub and m_prx and m_pub.group(1) != m_prx.group(1):
        failures.append(f"Versão dessincronizada: pubspec={m_pub.group(1)} vs backend={m_prx.group(1)}")

    if failures:
        print("[APPLE HIG GATE] FALHOU:")
        for f in failures:
            print(f"  - {f}")
        sys.exit(1)

    print(f"[APPLE HIG GATE] 100% APROVADO (v{m_pub.group(1) if m_pub else '?'} · OLED #000000 · >=44pt · CupertinoMotion · Zero Legado)")


if __name__ == "__main__":
    main()
