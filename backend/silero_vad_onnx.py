"""Detector de atividade de voz (VAD) neural em streaming usando `crash-sv/scribe-silero-vad` (Silero VAD v6.2 ONNX).

Projetado para barge-in em sub-100 ms no modo ao vivo:
- Janela nativa do Silero v6 em 16 kHz = 512 samples (32 ms), inferência ~0,25 ms em CPU.
- Assim que 2 janelas consecutivas (~64 ms — literalmente falar "A!" ou qualquer sílaba)
  superam `barge_in_threshold`, `is_strong_speech` vira True imediatamente para abortar
  LLM + TTS sem esperar o fim da frase.
- Mantém estado LSTM recorrente `[2, 1, 128]` entre frames e fallback seguro por RMS
  quando o arquivo `.onnx` não está presente em ambientes offline de teste.
"""

from __future__ import annotations

import math
import os
import struct
from collections import deque
from typing import Any, Deque, Optional

SAMPLE_RATE = 16_000
FRAME_SAMPLES = 512  # 32 ms em 16 kHz (nativo Silero VAD v6)
FRAME_BYTES = FRAME_SAMPLES * 2  # PCM16 mono

_SHARED_SESSION: Any = None
_SHARED_MODEL_PATH: str = ""


def _pcm16_rms(pcm_bytes: bytes) -> float:
    n = len(pcm_bytes) // 2
    if n <= 0:
        return 0.0
    samples = struct.unpack(f"<{n}h", pcm_bytes[: n * 2])
    return math.sqrt(sum((s / 32768.0) ** 2 for s in samples) / n)


def get_silero_session(model_path: Optional[str] = None) -> Any:
    """Carrega e reutiliza uma sessão ONNX Runtime thread-safe para `silero_vad.onnx`."""
    global _SHARED_SESSION, _SHARED_MODEL_PATH
    path = (model_path or os.environ.get("SILERO_VAD_ONNX_PATH", "")).strip()
    if not path or not os.path.isfile(path):
        return None
    if _SHARED_SESSION is not None and _SHARED_MODEL_PATH == path:
        return _SHARED_SESSION
    try:
        import onnxruntime as ort  # type: ignore

        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 1
        opts.inter_op_num_threads = 1
        _SHARED_SESSION = ort.InferenceSession(path, sess_options=opts, providers=["CPUExecutionProvider"])
        _SHARED_MODEL_PATH = path
        return _SHARED_SESSION
    except Exception:
        return None


class SileroVadTurnDetector:
    """Detector de turnos e barge-in instantâneo com Silero VAD v6 ONNX + fallback RMS."""

    def __init__(
        self,
        *,
        model_path: Optional[str] = None,
        sample_rate: int = SAMPLE_RATE,
        speech_prob_threshold: float = 0.45,
        barge_in_prob_threshold: float = 0.48,
        min_barge_frames: int = 2,  # 2 × 32 ms = 64 ms para cortar a fala do bot instantaneamente!
        silence_hangover_s: float = 0.32,
        min_utterance_s: float = 0.22,
        min_active_speech_s: float = 0.14,
        pre_roll_frames: int = 4,  # 128 ms de pré-buffer para não perder a primeira consoante ("A", "P", "T")
        rms_fallback_threshold: float = 0.025,
    ) -> None:
        self.sample_rate = sample_rate
        self.speech_prob_threshold = speech_prob_threshold
        self.barge_in_prob_threshold = barge_in_prob_threshold
        self.min_barge_frames = max(1, int(min_barge_frames))
        self.silence_hangover_s = silence_hangover_s
        self.min_utterance_s = min_utterance_s
        self.min_active_speech_s = min_active_speech_s
        self.rms_fallback_threshold = rms_fallback_threshold

        self._session = get_silero_session(model_path)
        self._input_names = (
            [inp.name for inp in self._session.get_inputs()] if self._session is not None else []
        )
        self._np: Any = None
        if self._session is not None:
            try:
                import numpy as np  # type: ignore

                self._np = np
            except ImportError:
                self._session = None

        self._state: Any = None
        self._sr_arr: Any = None
        self._context: Any = None
        self._pending_pcm = bytearray()
        self._pre_roll: Deque[bytes] = deque(maxlen=max(1, pre_roll_frames))
        self._buffer = bytearray()
        self._speaking = False
        self._silence_accum_s = 0.0
        self._active_speech_s = 0.0
        self._consec_barge_frames = 0
        self.last_speech_prob: float = 0.0
        self._init_onnx_state()

    @property
    def using_onnx(self) -> bool:
        return self._session is not None and self._np is not None

    @property
    def is_strong_speech(self) -> bool:
        if self.using_onnx:
            return self._consec_barge_frames >= self.min_barge_frames or (
                self._speaking and self._active_speech_s >= 0.09
            )
        return self._speaking and self._active_speech_s >= self.min_active_speech_s

    def _init_onnx_state(self) -> None:
        if not self.using_onnx:
            return
        np = self._np
        self._state = np.zeros((2, 1, 128), dtype=np.float32)
        self._sr_arr = np.array(self.sample_rate, dtype=np.int64)
        self._context = np.zeros((1, 64), dtype=np.float32)

    def _score_frame_onnx(self, frame_pcm: bytes) -> float:
        np = self._np
        wav = (np.frombuffer(frame_pcm, dtype=np.int16).astype(np.float32) / 32768.0).reshape(1, FRAME_SAMPLES)
        # Silero v5/v6 espera 64 amostras de contexto precedendo as 512 novas amostras quando input aceita 576,
        # ou exatamente 512 amostras; tentamos com contexto (576) se aceito, senão 512 puro.
        if self._state is None:
            self._init_onnx_state()
        inp_dict = {}
        try:
            x = np.concatenate([self._context, wav], axis=1)
            inp_dict = {"input": x, "state": self._state, "sr": self._sr_arr}
            outputs = self._session.run(None, inp_dict)
            self._context = wav[:, -64:]
        except Exception:
            inp_dict = {"input": wav, "state": self._state, "sr": self._sr_arr}
            outputs = self._session.run(None, inp_dict)
        prob = float(np.asarray(outputs[0]).reshape(-1)[0])
        if len(outputs) > 1:
            self._state = outputs[1]
        return prob

    def feed(self, pcm16: bytes) -> Optional[bytes]:
        """Processa um chunk PCM16 16 kHz mono; retorna a fala completa quando detectar pausa final."""
        if not pcm16:
            return None

        if not self.using_onnx:
            return self._feed_rms_fallback(pcm16)

        self._pending_pcm.extend(pcm16)
        completed: Optional[bytes] = None
        frame_dur = FRAME_SAMPLES / float(self.sample_rate)  # 0.032 s

        while len(self._pending_pcm) >= FRAME_BYTES:
            frame = bytes(self._pending_pcm[:FRAME_BYTES])
            del self._pending_pcm[:FRAME_BYTES]

            prob = self._score_frame_onnx(frame)
            self.last_speech_prob = prob

            if prob >= self.barge_in_prob_threshold:
                self._consec_barge_frames += 1
            else:
                self._consec_barge_frames = 0

            if prob >= self.speech_prob_threshold:
                if not self._speaking:
                    self._speaking = True
                    # Inclui 128 ms anteriores para preservar ataque da primeira palavra
                    for pre in self._pre_roll:
                        self._buffer.extend(pre)
                    self._pre_roll.clear()
                self._silence_accum_s = 0.0
                self._active_speech_s += frame_dur
                self._buffer.extend(frame)
            elif self._speaking:
                self._buffer.extend(frame)
                self._silence_accum_s += frame_dur
                if self._silence_accum_s >= self.silence_hangover_s:
                    utterance = bytes(self._buffer)
                    active_s = self._active_speech_s
                    self._reset_utterance_only()
                    min_bytes = int(self.min_utterance_s * self.sample_rate * 2)
                    if len(utterance) >= min_bytes and active_s >= self.min_active_speech_s:
                        if _pcm16_rms(utterance) >= 0.010:
                            completed = utterance
            else:
                self._pre_roll.append(frame)

        return completed

    def _feed_rms_fallback(self, pcm16: bytes) -> Optional[bytes]:
        duration_s = (len(pcm16) // 2) / float(self.sample_rate)
        level = _pcm16_rms(pcm16)
        self.last_speech_prob = min(1.0, level / max(0.001, self.rms_fallback_threshold * 1.5))
        if level >= self.rms_fallback_threshold:
            self._speaking = True
            self._silence_accum_s = 0.0
            self._active_speech_s += duration_s
            self._buffer.extend(pcm16)
            return None
        if self._speaking:
            self._buffer.extend(pcm16)
            self._silence_accum_s += duration_s
            if self._silence_accum_s >= self.silence_hangover_s:
                utterance = bytes(self._buffer)
                active_s = self._active_speech_s
                self._reset_utterance_only()
                min_bytes = int(self.min_utterance_s * self.sample_rate * 2)
                if len(utterance) >= min_bytes and active_s >= self.min_active_speech_s:
                    if _pcm16_rms(utterance) >= 0.018:
                        return utterance
        return None

    def _reset_utterance_only(self) -> None:
        self._buffer.clear()
        self._pre_roll.clear()
        self._speaking = False
        self._silence_accum_s = 0.0
        self._active_speech_s = 0.0
        self._consec_barge_frames = 0

    def reset(self) -> None:
        self._reset_utterance_only()
        self._pending_pcm.clear()
        self.last_speech_prob = 0.0
        self._init_onnx_state()
