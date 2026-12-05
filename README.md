# Chatbot — Gemma 4 31B Heretic v2 no Kaggle (GPU T4 x2 • R$ 0,00)

Aplicativo Android OLED estilo Grok conectado diretamente às suas **2x GPUs NVIDIA T4 gratuitas do Kaggle (32 GB VRAM combinada, 30h/semana a R$ 0,00)** — sem cobrança por segundo da Modal e sem cold reload entre mensagens.

## Como ligar em 1 minuto no Kaggle

1. Abra um Notebook no Kaggle -> **Settings**:
   - **Accelerator:** `GPU T4 x2`
   - **Internet:** `ON`
2. Cole e execute na primeira célula:
   ```python
   import os, urllib.request
   os.environ['KAGGLE_IDLE_MINUTES'] = '10'
   urllib.request.urlretrieve(
       'https://raw.githubusercontent.com/jonataskettle19-glitch/Chatbot/main/kaggle_heretic_server.py',
       'kaggle_heretic_server.py'
   )
   !python kaggle_heretic_server.py
   ```
3. Copie a URL `https://xxxx.trycloudflare.com` e o `GPU_CONTROL_TOKEN` impressos no console e cole em **Colar URL Kaggle** no topo do aplicativo.
4. Use o botão **Ligar GPU / Desligar GPU** no próprio topo do chat para acompanhar o tempo da sessão e encerrar o kernel remotamente assim que terminar (ou conte com o desligamento automático após 10 min ocioso).
