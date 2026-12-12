#!/usr/bin/env bash
# pair-http-model-control.sh — Load/eject models via PAIR HTTP proxy API
# Run on your bazzite machine
# Your llama.cpp proxy is on port 9932 (from your nvpair-tui output)

set -euo pipefail

PROXY_PORT="${PAIR_PROXY_PORT:-9932}"
BASE_URL="http://127.0.0.1:${PROXY_PORT}/v1"

cmd="${1:-}"
model="${2:-}"

case "$cmd" in
    list)
        curl -s "$BASE_URL/models" | jq -r '.data[] | "\(.id)\t\(.owned_by // "unknown")"'
        ;;
    load)
        [[ -z "$model" ]] && { echo "Usage: $0 load <model-id>"; exit 1; }
        # Note: PAIR's HTTP proxy doesn't have a direct load/eject endpoint
        # Load/eject is done via the broker's engine:load/engine:eject JSON-RPC
        echo "ERROR: Load/eject not available via HTTP proxy."
        echo "Use the broker JSON-RPC API (pair-model-control.sh) or nvpair-tui (Tab 1 → Enter → Models → Enter/e)"
        exit 1
        ;;
    chat)
        [[ -z "$model" ]] && { echo "Usage: $0 chat <model-id> [prompt]"; exit 1; }
        prompt="${3:-Hello}"
        curl -s "$BASE_URL/chat/completions" \
            -H "Content-Type: application/json" \
            -d "{\"model\":\"$model\",\"messages\":[{\"role\":\"user\",\"content\":\"$prompt\"}]}" | jq .
        ;;
    models)
        curl -s "$BASE_URL/models" | jq .
        ;;
    *)
        echo "Usage: $0 <list|chat|models> [model-id] [prompt]"
        echo "  PAIR_PROXY_PORT defaults to 9932 (your llama.cpp proxy port)"
        echo "  Load/eject requires broker JSON-RPC (see pair-model-control.sh)"
        exit 1
        ;;
esac