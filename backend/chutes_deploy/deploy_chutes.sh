#!/usr/bin/env bash
set -euo pipefail

# Deploy dos 2 modelos EXATOS HauhauCS (Chat 31B MTP + Live 26B-A4B) nos mineradores da Chutes (Bittensor SN64).
# Requer:
#   1. Linux / WSL / Codespaces com Python 3.11+ (`pip install chutes`)
#   2. Credenciais `~/.chutes/config.ini` (`chutes register`) e saldo positivo em https://chutes.ai (~US$ 3-5)

export PYTHONPATH="${PYTHONPATH:-}:$(pwd)"

echo "[1/3] Build remoto da imagem CUDA llama.cpp (SM 86/89/90/120)..."
chutes build backend.chutes_deploy.chute_gemma4_31b_mtp:chute --wait

echo "[2/3] Deploy do Chat Principal (HauhauCS Gemma 4 31B QAT Uncensored MTP)..."
chutes deploy backend.chutes_deploy.chute_gemma4_31b_mtp:chute --accept-fee

echo "[3/3] Deploy do Modo Ao Vivo (HauhauCS Gemma 4 26B-A4B Uncensored Q4_K_P)..."
chutes deploy backend.chutes_deploy.chute_gemma4_26b_live:chute --accept-fee

echo ""
echo "DEPLOY CONCLUÍDO! Configure no Render:"
echo "  LLM_PROVIDER=chutes"
echo "  LLM_API_BASE=https://${CHUTES_USERNAME:-jonataskettle19}-gemma4-31b-uncensored-mtp.chutes.ai/v1"
echo "  LLM_MODEL=HauhauCS/Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP"
echo "  LLM_LIVE_API_BASE=https://${CHUTES_USERNAME:-jonataskettle19}-gemma4-26b-a4b-uncensored-live.chutes.ai/v1"
echo "  LLM_LIVE_MODEL=HauhauCS/Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced"
