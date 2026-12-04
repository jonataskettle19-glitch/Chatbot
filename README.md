# Chatbot

Aplicativo Android minimalista em tema OLED escuro inspirado na interface do Grok, alimentado integralmente pelos três pesos originais do Hugging Face em baixa latência na Modal:

- **Cérebro:** [`llmfan46/gemma-4-31B-it-uncensored-heretic-v2-GGUF`](https://huggingface.co/llmfan46/gemma-4-31B-it-uncensored-heretic-v2-GGUF) (`Q4_K_M` + visão `mmproj-BF16.gguf`) com suporte nativo ao modo **Pensar** (Cadeia de pensamento em tempo real), visão de fotos/arquivos e conversação livre sem censura.
- **Ouvido:** [`Qwen/Qwen3-ASR-1.7B`](https://huggingface.co/Qwen/Qwen3-ASR-1.7B) com ditado streaming antecipatório em tempo real no compositor e detecção de turno na sessão de voz.
- **Boca:** [`Qwen/Qwen3-TTS-12Hz-1.7B-Base`](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-Base) em fluxo PCM Hi-Fi 24 kHz (`USAGE_MEDIA`, sem compressão nem chiado de chamada telefônica) com voz travada em português brasileiro (Clara ou Lucas).
