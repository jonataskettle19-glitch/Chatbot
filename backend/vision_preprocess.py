"""Pré-processamento de visão computacional 100% CPU ($0 GPU) + parser de highlights `<boxes>`.

Objetivo:
1. Remover sombra dura (ex.: sombra do celular sobre o caderno) e elevar contraste de grafite/lápis
   usando divisão de iluminação + CLAHE (OpenCV quando disponível, fallback gracioso Pillow/passthrough).
2. Descartar frames repetidos (`frame_diff`) e borrados (variância do Laplaciano) antes de acordar
   qualquer GPU na Modal — economizando 95–99% de chamadas no modo câmera/tripé.
3. Extrair e sanitizar tags `<boxes>[...]</boxes>` (coordenadas normalizadas `0..1000`
   `[ymin, xmin, ymax, xmax]`) e removê-las do texto visível/falado pelo TTS.
"""

from __future__ import annotations

import base64
import io
import json
import re
from dataclasses import dataclass
from typing import Any, Dict, List, Optional, Tuple

_BOXES_TAG_RE = re.compile(r"<boxes>\s*(\[[\s\S]*?\])\s*</boxes>", re.IGNORECASE)
_BOXES_OPEN_RE = re.compile(r"<boxes>[\s\S]*$", re.IGNORECASE)
_VALID_STATUS = {"ok", "warn", "error"}


@dataclass
class VisualHighlight:
    ymin: int
    xmin: int
    ymax: int
    xmax: int
    status: str = "warn"  # 'ok' | 'warn' | 'error'
    label: str = ""

    def to_dict(self) -> Dict[str, Any]:
        return {
            "box": [self.ymin, self.xmin, self.ymax, self.xmax],
            "status": self.status,
            "label": self.label,
        }


def extract_visual_highlights(raw_text: str) -> Tuple[str, List[Dict[str, Any]]]:
    """Remove `<boxes>...</boxes>` do texto e devolve `(texto_limpo, lista_highlights_validos)`."""
    if not raw_text:
        return "", []
    highlights: List[Dict[str, Any]] = []
    for match in _BOXES_TAG_RE.finditer(raw_text):
        try:
            items = json.loads(match.group(1))
        except Exception:
            continue
        if not isinstance(items, list):
            continue
        for item in items[:6]:
            if not isinstance(item, dict):
                continue
            box = item.get("box")
            if not isinstance(box, (list, tuple)) or len(box) != 4:
                continue
            try:
                y0, x0, y1, x1 = (int(round(float(v))) for v in box)
            except (TypeError, ValueError):
                continue
            y0, y1 = sorted((max(0, min(1000, y0)), max(0, min(1000, y1))))
            x0, x1 = sorted((max(0, min(1000, x0)), max(0, min(1000, x1))))
            if (y1 - y0) < 8 or (x1 - x0) < 8:
                continue
            st = str(item.get("status", "warn")).strip().lower()
            if st not in _VALID_STATUS:
                st = "warn"
            label = str(item.get("label", "")).strip()[:40]
            highlights.append(VisualHighlight(y0, x0, y1, x1, st, label).to_dict())

    cleaned = _BOXES_TAG_RE.sub("", raw_text)
    cleaned = _BOXES_OPEN_RE.sub("", cleaned).strip()
    return cleaned, highlights


def strip_partial_boxes_tag(text: str) -> str:
    """Oculta tag `<boxes>` parcial durante streaming para nunca vazar no chat ou no TTS."""
    if not text:
        return ""
    cleaned = _BOXES_TAG_RE.sub("", text)
    if "<boxes" in cleaned.lower():
        idx = cleaned.lower().find("<boxes")
        cleaned = cleaned[:idx]
    return cleaned


def decode_image_b64(image_b64: str) -> bytes:
    clean = (image_b64 or "").strip()
    if clean.startswith("data:") and "," in clean:
        clean = clean.split(",", 1)[1]
    return base64.b64decode(clean)


def enhance_notebook_image(
    image_bytes: bytes,
    *,
    remove_shadow: bool = True,
    max_side: int = 1600,
    jpeg_quality: int = 88,
) -> Tuple[bytes, Dict[str, Any]]:
    """Melhora contraste e remove sombra do celular em fotos de caderno manuscrito (CPU ~25ms).

    Retorna `(jpeg_bytes, metricas)`. Se OpenCV/Pillow não estiverem instalados, devolve original intacto.
    """
    if not image_bytes:
        return image_bytes, {"enhanced": False, "engine": "empty"}

    try:
        import cv2  # type: ignore
        import numpy as np  # type: ignore

        arr = np.frombuffer(image_bytes, dtype=np.uint8)
        img = cv2.imdecode(arr, cv2.IMREAD_COLOR)
        if img is None:
            return image_bytes, {"enhanced": False, "engine": "cv2-decode-failed"}

        h, w = img.shape[:2]
        scale = min(1.0, float(max_side) / float(max(h, w, 1)))
        if scale < 0.99:
            img = cv2.resize(img, (max(1, int(w * scale)), max(1, int(h * scale))), interpolation=cv2.INTER_AREA)

        gray = cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
        sharpness = float(cv2.Laplacian(gray, cv2.CV_64F).var())

        out = img
        if remove_shadow:
            # Divisão por fundo suavizado em luminância LAB remove sombra sem matar cor da tinta
            lab = cv2.cvtColor(img, cv2.COLOR_BGR2LAB)
            l_ch, a_ch, b_ch = cv2.split(lab)
            dilated = cv2.dilate(l_ch, np.ones((7, 7), np.uint8))
            bg = cv2.medianBlur(dilated, 25)
            norm_l = np.clip((l_ch.astype(np.float32) / np.maximum(bg.astype(np.float32), 1.0)) * 238.0, 0, 255).astype(np.uint8)
            clahe = cv2.createCLAHE(clipLimit=1.8, tileGridSize=(8, 8))
            l_final = clahe.apply(norm_l)
            # Mistura 70% corrigido + 30% original para preservar naturalidade em objetos/cores
            l_blend = cv2.addWeighted(l_final, 0.70, l_ch, 0.30, 0)
            out = cv2.cvtColor(cv2.merge((l_blend, a_ch, b_ch)), cv2.COLOR_LAB2BGR)

        ok, enc = cv2.imencode(".jpg", out, [int(cv2.IMWRITE_JPEG_QUALITY), int(jpeg_quality)])
        if not ok:
            return image_bytes, {"enhanced": False, "engine": "cv2-encode-failed"}
        nh, nw = out.shape[:2]
        return enc.tobytes(), {
            "enhanced": remove_shadow,
            "engine": "opencv",
            "width": nw,
            "height": nh,
            "sharpness": round(sharpness, 2),
        }
    except ImportError:
        pass
    except Exception:
        return image_bytes, {"enhanced": False, "engine": "cv2-error"}

    # Fallback leve com Pillow (quando OpenCV não está no container)
    try:
        from PIL import Image, ImageOps  # type: ignore

        with Image.open(io.BytesIO(image_bytes)) as im:
            im = ImageOps.exif_transpose(im).convert("RGB")
            im.thumbnail((max_side, max_side))
            if remove_shadow:
                im = ImageOps.autocontrast(im, cutoff=1)
            buf = io.BytesIO()
            im.save(buf, format="JPEG", quality=jpeg_quality, optimize=True)
            return buf.getvalue(), {
                "enhanced": remove_shadow,
                "engine": "pillow",
                "width": im.width,
                "height": im.height,
            }
    except Exception:
        return image_bytes, {"enhanced": False, "engine": "passthrough"}


def compute_frame_signature(image_bytes: bytes, size: int = 32) -> Optional[bytes]:
    """Gera assinatura compacta em escala de cinza (`size*size` bytes) para frame-diff barato."""
    if not image_bytes:
        return None
    try:
        import cv2  # type: ignore
        import numpy as np  # type: ignore

        arr = np.frombuffer(image_bytes, dtype=np.uint8)
        gray = cv2.imdecode(arr, cv2.IMREAD_GRAYSCALE)
        if gray is None:
            return None
        small = cv2.resize(gray, (size, size), interpolation=cv2.INTER_AREA)
        return small.tobytes()
    except ImportError:
        pass
    except Exception:
        return None
    try:
        from PIL import Image  # type: ignore

        with Image.open(io.BytesIO(image_bytes)) as im:
            small = im.convert("L").resize((size, size))
            return small.tobytes()
    except Exception:
        return None


def frame_diff_ratio(sig_a: Optional[bytes], sig_b: Optional[bytes]) -> float:
    """Diferença L1 normalizada em `[0.0, 1.0]` entre duas assinaturas de frame."""
    if not sig_a or not sig_b or len(sig_a) != len(sig_b):
        return 1.0
    total = sum(abs(a - b) for a, b in zip(sig_a, sig_b))
    return total / (255.0 * len(sig_a))
