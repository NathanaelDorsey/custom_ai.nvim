#!/usr/bin/env bash
# Nemotron-Bolt-E4B Q4_K_M - Native 65K context
# Model: ~4.8GB, full GPU offload on 8GB VRAM
# Optimized: KV cache quantization, tuned batch sizes

CONTAINER="nvidia-box"
PORT=9931
LLAMA_LIB_PATH="/home/viper/llama/lib"

podman exec "$CONTAINER" pkill -9 -f "llama-server.*$PORT" 2>/dev/null
sleep 2

echo "Starting Nemotron-Bolt-E4B Q4_K_M on port $PORT..."
echo "Model: NVIDIA-Nemotron-3.5-Bolt-E4B-Q4_K_M.gguf"
echo "GPU layers: 99 | Context: 65536 | VRAM: ~5.8GB (KV q4_K)"

podman exec -d "$CONTAINER" bash -c "export LD_LIBRARY_PATH=$LLAMA_LIB_PATH:\$LD_LIBRARY_PATH && exec /home/viper/llama/llama-server \
  -m /home/viper/llama/models/NVIDIA-Nemotron-3.5-Bolt-E4B-Q4_K_M.gguf \
  -c 65536 \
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
curl -s http://127.0.0.1:$PORT/v1/models 2>&1 | python3 -c "import sys,json; d=json.load(sys.stdin); print('Model:', d['data'][0]['id'])" 2>/dev/null || echo "Server starting..."
