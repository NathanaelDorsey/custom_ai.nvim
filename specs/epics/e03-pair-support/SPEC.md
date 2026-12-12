# Epic e03: NVIDIA PAIR Support & Model Switching Detection

## Goal
Enable `custom_ai.nvim` to work seamlessly with NVIDIA Personal AI Router (PAIR) endpoints alongside standalone local `llama.cpp` servers, specifically fixing model switching and model detection.

## Root Causes Addressed
1. **Hardcoded single-server URL (`config.server`)**: `init.lua` and `completion.lua` ignored `config.endpoints` and `model_config[key].endpoint`.
2. **Broken model payload ID**: `send_prompt`, `_send_with_file`, vision probes, and `completion.lua` sent `config.default_model` (often a human-readable display string) instead of `model_config[key].model_id`, causing PAIR's capability gate to reject requests with HTTP 502.
3. **Broken PAIR model detection**: `detect_running_model()` only checked `data.data[1].id` against hardcoded local model keys (`allrounder`, `coder`, etc.). On PAIR, `GET /v1/models` returns the entire cluster inventory; `data.data[1]` is arbitrary and does not reflect the loaded (`status.value == "loaded"`) or selected model.
4. **Unsafe model switching**: `switch_model()` killed host `llama-server` processes (`pkill -9 -f llama-server`, which can kill PAIR's managed `llama-server` on port 8081) and ran local startup scripts even for `endpoint = "pair"` models.
5. **Broken vision detection for PAIR**: `M.chat()` passed `state.detected_model` (a config key) instead of `model_id`, and `make_probe_request` used a 500ms timeout while ignoring `architecture.input_modalities` returned by PAIR `/v1/models`.

## Acceptance Criteria
- Multi-endpoint routing via `config.endpoints` + `model_config[key].endpoint` + `model_config[key].model_id`, with full backwards compatibility for `config.server`-only setups.
- Accurate PAIR model detection: prefers `status.value == "loaded"`/`"loading"` (and Ollama `/api/ps` when applicable), preserves active on-demand PAIR model when all models are `"unloaded"`, matches `model_id` (exact, case-insensitive, normalized) and dynamically registers unconfigured PAIR models.
- Safe model switching (`<leader>am`): supports switching between local and PAIR models and between PAIR models without running local scripts or killing PAIR's managed engine; verifies model availability on PAIR `/v1/models` and updates chat header + keymaps.
- Accurate vision detection using PAIR `architecture.input_modalities` first, explicit `model_cfg.vision`, API probe (for local/loaded servers), and `:quant`-aware filename fallback.
- Inline completion (`completion.lua`) routes to the active model's endpoint and sends `model_id`.

## Status & Verification
- **Status:** Completed on branch `fix/nvpair-model-switching`
- **Verified:** `nvim --headless -u NONE -l tests/pair_test.lua` (58/58 assertions passed, including mock PAIR HTTP server tests and read-only live verification against `127.0.0.1:9932/v1/models`) and headless preflight check (`PREFLIGHT_OK`).
