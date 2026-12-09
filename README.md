# Chatbot v5.0 — Sem Censura · 100% Nuvem · Apple HIG

Aplicativo Android + PWA OLED puro estilo Gemini / Grok focado exclusivamente em conversa natural sem censura, visão multimodal, transcrição 100% em nuvem e voz expressiva adaptativa.

## Arquitetura v5.0 (100% Nuvem, zero processamento local no celular)

- **Chat Principal (Texto + Visão):** `Gemma-4-31B-Gembrain-uncensored-heretic` via NanoGPT (pay-per-token, zero custo ocioso).
- **Modo Ao Vivo (Voz + Câmera em tempo real):** `gemma-4-26b-a4b-it-chimeraxheretic` via WebSocket `/ws/live` com barge-in em 0 ms.
- **Voz Expressiva Adaptativa (TTS):** `gpt-4o-mini-tts` (24 kHz PCM16 nativo, vozes **Clara** e **Lucas** com adaptação emocional ao contexto).
- **Microfone 100% Nuvem (STT):** `Whisper-Large-V3` sob controle total do usuário (grava até tocar em ✓).
- **System Prompt Personalizável:** configurável diretamente no menu lateral (`Meu System Prompt`), substituindo 100% do prompt padrão sem injeções ocultas.
