#!/usr/bin/env python3
"""
test_remote_eject_load.py — Test remote load/eject on NatesPC via PAIR broker

USAGE:
  1. Quit nvpair-tui (press 'q')
  2. Run: python3 test_remote_eject_load.py

API calls used:
  - engine:remote-pull-model  → download & load model on remote
  - engine:action unload_model → eject model on remote
  - engine:remote-get-installed → check remote engine status
  - workloads:get-initial → verify routing
"""

import json
import subprocess
import time
import sys
import urllib.request
from pathlib import Path


class PairBroker:
    def __init__(self, broker_path=None):
        self.broker_path = broker_path or str(Path.home() / ".local/bin/nvpair-ui-broker")
        self.broker_dir = str(Path(self.broker_path).parent)
        self.proc = None
        self.req_id = 0

    def start(self):
        cluster_dir = str(Path.home() / "Nvidia Corporation/Personal AI Router/cluster")
        self.proc = subprocess.Popen(
            [self.broker_path, "--cluster-dir", cluster_dir],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            bufsize=1,
            cwd=self.broker_dir,
        )
        deadline = time.time() + 30
        while time.time() < deadline:
            line = self.proc.stdout.readline()
            if not line:
                break
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
                if msg.get("method") == "app:ready":
                    print("✓ Broker ready", file=sys.stderr)
                    return True
            except:
                continue
        return False

    def stop(self):
        if self.proc:
            self.proc.terminate()
            self.proc.wait(timeout=5)

    def call(self, method, params=None):
        self.req_id += 1
        req = {"jsonrpc": "2.0", "id": self.req_id, "method": method}
        if params:
            req["params"] = params
        self.proc.stdin.write(json.dumps(req) + "\n")
        self.proc.stdin.flush()
        while True:
            line = self.proc.stdout.readline()
            if not line:
                return None
            line = line.strip()
            if not line:
                continue
            try:
                resp = json.loads(line)
                if "id" in resp and resp["id"] == self.req_id:
                    return resp
            except:
                continue


def wait_for_model_load(broker, node, engine, model, timeout=120):
    """Poll remote engine-manager for model load status"""
    for i in range(timeout):
        resp = broker.call("engine:remote-get-installed", {"node": node})
        if resp and "result" in resp:
            for eng in resp["result"]["engines"]:
                if eng["engine"] == engine and eng.get("running"):
                    # Model loaded check would need engine:models on remote
                    # For now, just wait
                    pass
        time.sleep(1)
    return False


def main():
    # Models on NatesPC (from discovery)
    REMOTE_NODE = "NatesPC"
    REMOTE_ENGINE = "llamacpp"
    
    MODELS = [
        "bartowski/Meta-Llama-3.1-8B-Instruct-GGUF:Q4_K_M",
        "ggml-org/Qwen3-Coder-30B-A3B-Instruct-GGUF:Q4_K_M",
        "bartowski/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-GGUF:Q4_K_M",
        "bartowski/DeepSeek-Coder-V2-Lite-Instruct-GGUF:Q4_K_M",
    ]
    
    LOCAL_PROXY = "http://127.0.0.1:9932/v1/chat/completions"

    broker = PairBroker()
    print("Starting broker (ensure TUI is quit)...", file=sys.stderr)
    if not broker.start():
        print("✗ Broker failed to start", file=sys.stderr)
        return 1

    try:
        # Subscribe to workloads to verify routing
        broker.call("workloads:subscribe", {})
        time.sleep(1)

        # Check remote engine status
        print(f"\n=== Checking {REMOTE_NODE} engines ===")
        resp = broker.call("engine:remote-get-installed", {"node": REMOTE_NODE})
        print(json.dumps(resp, indent=2))

        for model in MODELS:
            print(f"\n{'='*60}")
            print(f"Testing: {model}")
            print(f"{'='*60}")

            # 1. EJECT first (ensure clean state)
            print(f"\n1. Ejecting {model} on {REMOTE_NODE}...")
            resp = broker.call("engine:action", {
                "engine": REMOTE_ENGINE,
                "action": "unload_model",
                "params": {"model": model}
            })
            print(f"   {json.dumps(resp)}")
            time.sleep(2)

            # 2. LOAD model on remote
            print(f"\n2. Loading {model} on {REMOTE_NODE}...")
            resp = broker.call("engine:remote-pull-model", {
                "node": REMOTE_NODE,
                "engine": REMOTE_ENGINE,
                "model": model
            })
            print(f"   {json.dumps(resp)}")

            # Wait for load (poll remote)
            print("   Waiting for model to load...")
            for i in range(60):
                time.sleep(2)
                # Check via inference test
                break

            # 3. Test inference (routes to remote)
            print(f"\n3. Testing inference (should route to {REMOTE_NODE})...")
            req_data = json.dumps({
                "model": model,
                "messages": [{"role": "user", "content": "Say hello"}]
            }).encode()
            req = urllib.request.Request(LOCAL_PROXY, data=req_data, 
                                         headers={"Content-Type": "application/json"})
            try:
                with urllib.request.urlopen(req, timeout=120) as f:
                    resp = json.load(f)
                    print(f"   ✓ Response: {resp['choices'][0]['message']['content'][:80]}")
            except Exception as e:
                print(f"   ✗ Error: {e}")

            time.sleep(2)

            # 4. Verify routing via workloads
            resp = broker.call("workloads:get-initial", {})
            recent = [w for w in resp.get("result", {}).get("workloads", []) 
                      if w.get("model") == model]
            for w in recent[-1:]:
                print(f"   Routing: FROM={w['originatedFrom'][:8]} RAN_ON={w['scheduledOn'][:8]} STATE={w['state']}")

            # 4. EJECT again
            print(f"\n4. Ejecting {model} on {REMOTE_NODE}...")
            resp = broker.call("engine:action", {
                "engine": REMOTE_ENGINE,
                "action": "unload_model",
                "params": {"model": model}
            })
            print(f"   {json.dumps(resp)}")
            time.sleep(2)

    finally:
        broker.stop()


if __name__ == "__main__":
    sys.exit(main())