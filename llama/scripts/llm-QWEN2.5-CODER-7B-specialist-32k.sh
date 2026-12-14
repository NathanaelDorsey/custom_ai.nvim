#!/usr/bin/env bash
# Qwen2.5-Coder-7B Instruct Q6_K - Native 32K context (best quality/speed balance)
# Model: ~6.3GB, full GPU offload on 8GB VRAM
# Optimized: KV cache quantization, tuned batch sizes

CONTAINER="nvidia-box"
PORT=9931
LLAMA_LIB_PATH="/home/viper/llama/lib"

podman exec "$CONTAINER" pkill -9 -f "llama-server.*$PORT" 2>/dev/null
sleep 2

echo "Starting Qwen2.5-Coder-7B Q6_K on port $PORT..."
echo "Model: Qwen2.5-Coder-7B-Instruct-Q6_K.gguf"
echo "GPU layers: 99 | Context: 32768 | VRAM: ~6.8GB (KV q4_K)"

podman exec -d "$CONTAINER" bash -c "export LD_LIBRARY_PATH=$LLAMA_LIB_PATH:\$LD_LIBRARY_PATH && exec /home/viper/llama/llama-server \
  -m /home/viper/llama/models/Qwen2.5-Coder-7B-Instruct-Q6_K.gguf \
  -c 32768 \
  --gpu-layers 99 \
  -fa on \
  --parallel 4 \
  -b 4096 \
  -ub 512 \
  --threads 8 \
  --cont-batching \
  -ctk q4_0 \
  -ctv q4_0 \
  --host 127.0.0.1 \
  --port $PORT"

echo "Server starting in background..."
sleep 3
curl -s http://127.0.0.1:$PORT/v1/models 2>/dev/null | python3 -c "import sys,json; d=json.load(sys.stdin); print('Model:', d['data'][0]['id'])" 2>/dev/null || echo "Server starting..."
