#!/usr/bin/env bash
# pair-model-control.sh — Load/eject models via PAIR broker JSON-RPC
# Run on your bazzite machine (where nvpair-tui is running)
# Usage: ./pair-model-control.sh <load|eject|list> [model-id] [engine]

set -euo pipefail

BROKER_PATH="${BROKER_PATH:-$HOME/.local/bin/nvpair-ui-broker}"
BROKER_BIN="$(dirname "$BROKER_PATH")/nvpair-ui-broker"

if [[ ! -x "$BROKER_BIN" ]]; then
    echo "ERROR: Broker not found at $BROKER_BIN" >&2
    echo "Set BROKER_PATH or install PAIR" >&2
    exit 1
fi

rpc() {
    local method="$1"
    local params="${2:-{}}"
    local id="${3:-1}"
    printf '{"jsonrpc":"2.0","id":%d,"method":"%s","params":%s}\n' "$id" "$method" "$params"
}

# Start broker in background, capture stdout/stdin
start_broker() {
    coproc BROKER { "$BROKER_BIN" 2>/dev/null; }
    # Wait for app:ready
    local timeout=30
    while [[ $timeout -gt 0 ]]; do
        if read -r -t 1 line <&"${BROKER[0]}"; then
            if [[ "$line" == *'app:ready'* ]]; then
                return 0
            fi
        fi
        ((timeout--))
    done
    echo "ERROR: Broker didn't become ready" >&2
    kill "${BROKER_PID}" 2>/dev/null
    return 1
}

send_rpc() {
    local req="$1"
    echo "$req" >&"${BROKER[1]}"
    read -r -t 10 response <&"${BROKER[0]}"
    echo "$response"
}

stop_broker() {
    kill "${BROKER_PID}" 2>/dev/null
    wait "${BROKER_PID}" 2>/dev/null
}

cmd="${1:-}"
model="${2:-}"
engine="${3:-llamacpp}"

case "$cmd" in
    list)
        start_broker
        send_rpc "$(rpc "engine:get-status" "{\"engine\":\"$engine\"}")" | jq -r '.result.models[]? | "\(.id)\t\(.loaded // "unknown")"'
        stop_broker
        ;;
    load)
        [[ -z "$model" ]] && { echo "Usage: $0 load <model-id> [engine]"; exit 1; }
        start_broker
        # Subscribe to engine events to track load progress
        send_rpc "$(rpc "engine:subscribe" "{}")" >/dev/null
        # Load model
        resp=$(send_rpc "$(rpc "engine:load" "{\"engine\":\"$engine\",\"model\":\"$model\"}")")
        echo "$resp" | jq .
        # Wait for loaded confirmation
        for i in {1..60}; do
            if read -r -t 1 line <&"${BROKER[0]}"; then
                if [[ "$line" == *'engine:models-changed'* ]] && [[ "$line" == *"$model"* ]]; then
                    echo "Model loaded: $model"
                    break
                fi
            fi
        done
        stop_broker
        ;;
    eject)
        [[ -z "$model" ]] && { echo "Usage: $0 eject <model-id> [engine]"; exit 1; }
        start_broker
        send_rpc "$(rpc "engine:subscribe" "{}")" >/dev/null
        resp=$(send_rpc "$(rpc "engine:eject" "{\"engine\":\"$engine\",\"model\":\"$model\"}")")
        echo "$resp" | jq .
        stop_broker
        ;;
    status)
        start_broker
        send_rpc "$(rpc "engine:get-status" "{\"engine\":\"$engine\"}")" | jq .
        stop_broker
        ;;
    *)
        echo "Usage: $0 <list|load|eject|status> [model-id] [engine]"
        echo "  engine defaults to llamacpp"
        echo "  Set BROKER_PATH if broker is not at ~/.local/bin/nvpair-ui-broker"
        exit 1
        ;;
esac