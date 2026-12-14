#!/usr/bin/env bash
# Qwen3-8B Q4 YaRN - Extended 65K context via YaRN scaling
# Model: ~4.7GB, native 32K → extended 65K via YaRN
# YaRN params: orig-ctx=32768, ext-factor=2.0 (65K), attn-factor=1.0, beta-slow=32, beta-fast=1
# Optimized: KV cache quantization, tuned batch sizes

CONTAINER="nvidia-box"
PORT=9931
LLAMA_LIB_PATH="/home/viper/llama/lib"

podman exec "$CONTAINER" pkill -9 -f "llama-server.*$PORT" 2>/dev/null
sleep 2

echo "Starting Qwen3-8B Q4 YaRN-65K on port $PORT..."
echo "Model: qwen3-8b.q4.gguf"
echo "GPU layers: 99 | Context: 65536 (YaRN 2x) | VRAM: ~6.5GB (KV q4_K)"

podman exec -d "$CONTAINER" bash -c "export LD_LIBRARY_PATH=$LLAMA_LIB_PATH:\$LD_LIBRARY_PATH && exec /home/viper/llama/llama-server \
  -m /home/viper/llama/models/qwen3-8b.q4.gguf \
  -c 65536 \
  --gpu-layers 99 \
  -fa on \
  --parallel 4 \
  -b 4096 \
  -ub 512 \
  --threads 8 \
  --cont-batching \
  --rope-scaling yarn \
  --yarn-orig-ctx 32768 \
  --yarn-ext-factor 2.0 \
  --yarn-attn-factor 1.0 \
  --yarn-beta-slow 32 \
  --yarn-beta-fast 1 \
  -ctk q4_0 \
  -ctv q4_0 \
  --host 127.0.0.1 \
  --port $PORT"

echo "Server starting in background..."
sleep 5
curl -s http://127.0.0.1:$PORT/v1/models 2>&1 | python3 -c "import sys,json; d=json.load(sys.stdin); print('Model:', d['data'][0]['id'])" 2>/dev/null || echo "Server starting..."
