#!/usr/bin/env python3
"""
pair_broker_client.py — PAIR Broker JSON-RPC Client
Run on your bazzite machine to load/eject models programmatically.

Your setup:
  - llama.cpp proxy port: 9932
  - Broker at: ~/.local/bin/nvpair-ui-broker
  - Models on bazzite (local): 6 models, none loaded
  - Models on NatesPC (remote): 6 models
"""

import json
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional


class PairBrokerClient:
    def __init__(self, broker_path: str = None):
        self.broker_path = broker_path or str(Path.home() / ".local/bin/nvpair-ui-broker")
        self.proc: Optional[subprocess.Popen] = None
        self.request_id = 0

    def start(self) -> bool:
        """Start broker and wait for app:ready"""
        broker_dir = str(Path(self.broker_path).parent)
        self.proc = subprocess.Popen(
            [self.broker_path],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            bufsize=1,
            cwd=broker_dir,  # Workers must be in CWD
        )

        # Wait for app:ready notification (comes on stdout as JSON-RPC notification)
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
                    return True
            except json.JSONDecodeError:
                # Skip non-JSON log lines on stdout
                continue
        return False

    def stop(self):
        if self.proc:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()

    def _send(self, method: str, params: Dict = None) -> Dict:
        self.request_id += 1
        req = {"jsonrpc": "2.0", "id": self.request_id, "method": method}
        if params:
            req["params"] = params

        self.proc.stdin.write(json.dumps(req) + "\n")
        self.proc.stdin.flush()

        # Read response (skip notifications and non-JSON lines)
        while True:
            line = self.proc.stdout.readline()
            if not line:
                raise RuntimeError("Broker closed connection")
            line = line.strip()
            if not line:
                continue
            try:
                resp = json.loads(line)
                if "id" in resp and resp["id"] == self.request_id:
                    return resp
                # Notification - ignore
            except json.JSONDecodeError:
                # Skip log lines on stdout
                continue

    def call(self, method: str, params: Dict = None) -> Any:
        resp = self._send(method, params)
        if "error" in resp:
            raise RuntimeError(f"RPC error: {resp['error']}")
        return resp.get("result")

    # High-level methods
    def get_engine_status(self, engine: str = "llamacpp") -> Dict:
        return self.call("engine:status", {"engine": engine})

    def list_models(self, engine: str = "llamacpp") -> List[Dict]:
        # engine:models returns flat union + per-engine breakdown + loaded + downloaded
        result = self.call("engine:models", {})
        models_by_engine = result.get("modelsByEngine", {})
        loaded_by_engine = result.get("loadedByEngine", {})
        downloaded_by_engine = result.get("downloadedByEngine", {})
        
        # Combine into flat list with loaded status
        all_models = []
        for eng, models in models_by_engine.items():
            loaded_set = set(loaded_by_engine.get(eng, []))
            for m in models:
                all_models.append({
                    "id": m,
                    "engine": eng,
                    "loaded": m in loaded_set
                })
        return all_models

    def load_model(self, model: str, engine: str = "llamacpp") -> Dict:
        return self.call("engine:action", {"engine": engine, "action": "load_model", "params": {"model": model}})

    def eject_model(self, model: str, engine: str = "llamacpp") -> Dict:
        return self.call("engine:action", {"engine": engine, "action": "unload_model", "params": {"model": model}})

    def pull_model(self, model: str, engine: str = "llamacpp") -> Dict:
        return self.call("engine:action", {"engine": engine, "action": "pull_model", "params": {"model": model}})

    def install_engine(self, engine: str) -> Dict:
        return self.call("engine:install", {"engine": engine})

    def start_engine(self, engine: str) -> Dict:
        return self.call("engine:start", {"engine": engine})

    def subscribe_engine_events(self):
        return self.call("engine:subscribe", {})


def main():
    import argparse

    parser = argparse.ArgumentParser(description="PAIR Broker Model Control")
    parser.add_argument("action", choices=["list", "load", "eject", "pull", "status"],
                        help="Action to perform")
    parser.add_argument("model", nargs="?", help="Model ID (for load/eject/pull)")
    parser.add_argument("--engine", default="llamacpp", help="Engine name (default: llamacpp)")
    parser.add_argument("--broker", help="Path to nvpair-ui-broker")
    args = parser.parse_args()

    client = PairBrokerClient(args.broker)

    print(f"Starting broker at {client.broker_path}...", file=sys.stderr)
    if not client.start():
        print("ERROR: Broker failed to start", file=sys.stderr)
        sys.exit(1)

    print("Broker ready", file=sys.stderr)

    try:
        if args.action == "list":
            models = client.list_models(args.engine)
            if not models:
                print("No models found")
            else:
                print(f"{'MODEL':<60} {'ENGINE':<12} {'LOADED'}")
                print("-" * 85)
                for m in models:
                    loaded = "yes" if m.get("loaded") else "no"
                    print(f"{m.get('id', 'unknown'):<60} {args.engine:<12} {loaded}")

        elif args.action == "status":
            status = client.get_engine_status(args.engine)
            print(json.dumps(status, indent=2))

        elif args.action in ("load", "eject", "pull"):
            if not args.model:
                print("ERROR: Model ID required", file=sys.stderr)
                sys.exit(1)

            print(f"{args.action.capitalize()} model: {args.model}", file=sys.stderr)
            client.subscribe_engine_events()

            if args.action == "load":
                result = client.load_model(args.model, args.engine)
            elif args.action == "eject":
                result = client.eject_model(args.model, args.engine)
            else:
                result = client.pull_model(args.model, args.engine)

            print(f"Result: {json.dumps(result, indent=2)}")

            # Wait for model state change notification
            print("Waiting for confirmation...", file=sys.stderr)
            deadline = time.time() + 60
            while time.time() < deadline:
                line = client.proc.stdout.readline()
                if not line:
                    break
                line = line.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                    if msg.get("method") == "engine:models-changed" and args.model in json.dumps(msg):
                        print("Model state changed!", file=sys.stderr)
                        # Re-check status
                        models = client.list_models(args.engine)
                        for m in models:
                            if m.get("id") == args.model:
                                loaded = "yes" if m.get("loaded") else "no"
                                print(f"  {m['id']}: loaded={loaded}")
                                break
                        break
                except json.JSONDecodeError:
                    continue

    finally:
        client.stop()


if __name__ == "__main__":
    main()