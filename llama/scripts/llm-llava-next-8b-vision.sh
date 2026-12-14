#!/usr/bin/env bash
# LLaVA-NeXT-8B Q6_K - Vision model (limited by mmproj to 4K context)
# Model: ~6.2GB + mmproj ~0.6GB
# Optimized: KV cache quantization

CONTAINER="nvidia-box"
PORT=9931
LLAMA_LIB_PATH="/home/viper/llama/lib"

podman exec "$CONTAINER" pkill -9 -f "llama-server.*$PORT" 2>/dev/null
sleep 2

echo "Starting LLaVA-NeXT-8B Q6_K on port $PORT..."
echo "Model: llama3-llava-next-8b-Q6_K.gguf"
echo "GPU layers: 99 | Context: 4096 (mmproj limit) | VRAM: ~6.5GB (KV q4_K)"

podman exec -d "$CONTAINER" bash -c "export LD_LIBRARY_PATH=$LLAMA_LIB_PATH:\$LD_LIBRARY_PATH && exec /home/viper/llama/llama-server \
  -m /home/viper/llama/models/llama3-llava-next-8b-Q6_K.gguf \
  --mmproj /home/viper/llama/models/mmproj-model-f16.gguf \
  -c 4096 \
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
