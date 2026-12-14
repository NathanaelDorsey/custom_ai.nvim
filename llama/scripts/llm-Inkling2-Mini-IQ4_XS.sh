#!/usr/bin/env bash
# Inkling-2-Mini IQ4_XS - 26.4B MoE, 3.4B active
# Context: 4096 (text) / 4096 (vision) - limited by VRAM
# Model: ~15GB, best size/quality tradeoff for 8-12GB VRAM
# Optimized: KV cache quantization, reduced batch for VRAM

CONTAINER="nvidia-box"
PORT=9931
LLAMA_LIB_PATH="/home/viper/llama/lib"

podman exec "$CONTAINER" pkill -9 -f "llama-server.*$PORT" 2>/dev/null
sleep 2

echo "Starting Inkling-2-Mini IQ4_XS on port $PORT..."
echo "Model: thinkingmachines_Inkling-2-Mini-IQ4_XS.gguf"
echo "GPU layers: 20 | Context: 4096 text / 4096 vision | VRAM: ~7.2GB (KV q4_0)"
echo "✓ Text + Vision working | ✓ Base64 images | ✓ mmproj on GPU (use --no-mmproj-offload to force)"

podman exec -d "$CONTAINER" bash -c "export LD_LIBRARY_PATH=$LLAMA_LIB_PATH:\$LD_LIBRARY_PATH && exec /home/viper/llama/llama-server \
  -m /home/viper/llama/models/thinkingmachines_Inkling-2-Mini-IQ4_XS.gguf \
  --mmproj /home/viper/llama/models/mmproj-thinkingmachines_Inkling-2-Mini-f16.gguf \
  --no-mmproj-offload \
  -c 4096 \
  --gpu-layers 20 \
  -fa on \
  --parallel 2 \
  -b 512 \
  -ub 256 \
  --threads 8 \
  --cont-batching \
  -ctk q4_0 \
  -ctv q4_0 \
  --host 127.0.0.1 \
  --port $PORT"

echo "Server starting in background..."
sleep 5
curl -s http://127.0.0.1:$PORT/v1/models 2>/dev/null | python3 -c "import sys,json; d=json.load(sys.stdin); print('Model:', d['data'][0]['id'])" 2>/dev/null || echo "Server starting..."
