#!/usr/bin/env bash
# Stop all llama servers running in the nvidia-box container

CONTAINER="nvidia-box"

echo "Stopping all llama servers..."
podman exec "$CONTAINER" pkill -9 -f "llama-server" 2>/dev/null
sleep 2

# Verify port is free
if ss -tlnp | grep -q 9931; then
    echo "Warning: Port 9931 still in use"
else
    echo "All llama servers stopped. Port 9931 is free."
fi
