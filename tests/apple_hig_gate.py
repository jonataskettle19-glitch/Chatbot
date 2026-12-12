"""Gate automatizado de conformidade Apple HIG Enterprise (roda em <80 ms antes de cada build).

Espelho executável da regra global permanente:
  C:\\Users\\jonat\\.gemini\\config\\rules\\apple-hig-enterprise.md
"""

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

    # 1. Tokens Apple HIG: OLED #000000, elevação #1C1C1E/#2C2C2E, System Blue #0A84FF, >=44pt e Grabber 36x5
    tokens = _read("lib/theme/chatbot_tokens.dart")
    for hex_code, label in (
        ("0xFF000000", "fundo OLED puro #000000"),
        ("0xFF1C1C1E", "secondarySystemBackground #1C1C1E"),
        ("0xFF2C2C2E", "tertiarySystemBackground #2C2C2E"),
        ("0xFF0A84FF", "Apple System Blue #0A84FF"),
        ("0xFF30D158", "Apple System Green #30D158"),
        ("0xFFFF453A", "Apple System Red #FF453A"),
    ):
        if hex_code not in tokens:
            failures.append(f"Tokens: {label} ausente em chatbot_tokens.dart.")
    m_touch = re.search(r"kMinTouchTarget\s*=\s*([0-9.]+)", tokens)
    if not m_touch or float(m_touch.group(1)) < 44.0:
        failures.append("Tokens: kMinTouchTarget abaixo do mínimo Apple HIG (44.0 pt).")
    if "class HigSheetGrabber" not in tokens or "width: 36" not in tokens or "height: 5" not in tokens:
        failures.append("Tokens: HigSheetGrabber padrão Apple (36×5 pt) ausente.")

    # 2. Física real de molas Apple (WWDC23 CupertinoMotion + WWDC18 Projection & RubberBand + Reduce Motion)
    motion = _read("lib/theme/chatbot_motion.dart")
    for symbol, desc in (
        ("CupertinoMotion", "mola física real CupertinoMotion (motor)"),
        ("projectVelocity", "projeção de momento WWDC18 (0.998)"),
        ("rubberBand", "rubber-banding logarítmico WWDC18 (0.55)"),
        ("BouncingScrollPhysics", "rolagem elástica 120Hz estilo iOS/Apple TV"),
        ("disableAnimations", "guarda de acessibilidade Reduce Motion"),
    ):
        if symbol not in motion:
            failures.append(f"Motion: {desc} ({symbol}) ausente em chatbot_motion.dart.")
    if motion.count("disableAnimations") < 3:
        failures.append("Motion: Reduce Motion (disableAnimations) deve proteger entrada, toggle e transições (>=3).")

    # 3. Haptics Apple HIG (Taptic Engine mapping)
    pressable = _read("lib/widgets/spring_pressable.dart")
    if "HapticFeedback" not in pressable:
        failures.append("Haptics: HapticFeedback ausente em spring_pressable.dart.")

    # 4. Zero SelectableText em bolhas + disclosures recolhidos por padrão + AnimatedSize seguro + Tabular Figures
    bubble = _read("lib/widgets/chat_message_bubble.dart")
    if "SelectableText" in bubble:
        failures.append("Bubble: SelectableText detectado (proibido — usar Text.rich + SelectionArea apenas finalizado).")
    if "bool _thoughtExpanded = false;" not in bubble or "bool _webExpanded = false;" not in bubble:
        failures.append("Bubble: pensamento e fontes web devem iniciar fechados (false) por padrão.")
    if "SizedBox(width: double.infinity, height: 0)" not in bubble:
        failures.append("Bubble: AnimatedSize recolhido deve travar width: double.infinity para 0 overflow no frame 1.")
    if "tabularFigures" not in bubble:
        failures.append("Bubble: FontFeature.tabularFigures obrigatório nos contadores de pensamento/fontes.")

    # 5. Compositor Apple HIG: Modal Sheet com grabber em vez de PopupMenuButton torto
    composer = _read("lib/widgets/grok_composer.dart")
    if "PopupMenuButton" in composer:
        failures.append("Composer: PopupMenuButton detectado (proibido pela Apple HIG — usar Modal Sheet).")
    if "HigSheetGrabber" not in composer:
        failures.append("Composer: Modal Sheet precisa incluir HigSheetGrabber (36×5 pt).")
    if "sheet-web-search-tile" not in composer:
        failures.append("Composer: opção Pesquisar na web deve estar dentro da folha +.")

    # 6. Zero legado (Modal / Kaggle / FSRS) em toda a árvore lib/
    for dart_file in LIB.rglob("*.dart"):
        txt = dart_file.read_text(encoding="utf-8")
        code_lines = [ln for ln in txt.splitlines() if not ln.lstrip().startswith("//")]
        for forbidden in ("fsrs", "kaggle", "modal.run"):
            if any(forbidden in ln.lower() for ln in code_lines):
                failures.append(f"Legado '{forbidden}' encontrado em código ativo: {dart_file.relative_to(ROOT)}")

    # 7. Paridade de versão entre pubspec.yaml e backend/render_proxy.py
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

    ver = m_pub.group(1) if m_pub else "?"
    print(
        f"[APPLE HIG GATE] 100% APROVADO "
        f"(v{ver} · OLED #000000 · >=44pt · CupertinoMotion/WWDC18 · Reduce Motion · Haptics · Grabber 36x5 · Zero Legado)"
    )


if __name__ == "__main__":
    main()
