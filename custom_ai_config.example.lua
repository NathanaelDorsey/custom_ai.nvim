-- custom_ai.nvim - Personal Configuration
-- Copy from: ~/custom_ai.nvim/lua/custom_ai/config/user_example.lua
-- Edit this file for your setup; keep plugin updates separate from your config.

return {
  -- ============================================================
  -- SERVER CONFIGURATION
  -- ============================================================
  server = {
    host = "127.0.0.1",
    port = 9931,
    -- Container mode: set to container name (e.g., "cuda-dev") to run llama.cpp
    -- inside a podman/docker container. Set to nil/false to run on host directly.
    -- The plugin will AUTO-START the container if stopped.
    --
    -- Examples:
    --   container = "cuda-dev"     -- podman/distrobox container name
    --   container = "llama-server" -- docker container name
    --   container = nil            -- run llama-server directly on host
    container = "cuda-dev",
  },

  -- ============================================================
  -- ENDPOINTS
  -- ============================================================
  -- Configure multiple endpoints for different model providers
  -- Each model in model_config can specify `endpoint = "local"` or `endpoint = "pair"`
  endpoints = {
    -- Local llama.cpp server (started via scripts on port 9931)
    ["local"] = { host = "127.0.0.1", port = 9931, type = "llama" },
    -- NVPAIR proxy (OpenAI-compatible API on port 9932)
    -- Routes to cluster models (both local & remote nodes)
    pair  = { host = "127.0.0.1", port = 9932, type = "openai" },
  },

  -- Verbose logging: true = show INFO messages, false = only WARN/ERROR
  verbose = false,

  -- ============================================================
  -- MODEL DEFINITIONS
  -- ============================================================
  -- Key = internal identifier (used for scripts, model_config, switching)
  -- Value = display name shown in UI
  models = {
    -- Local models (run via scripts on port 9931)
    allrounder     = "Nemotron-Bolt-E4B Q4_K_M (allrounder: 65K native, reasoning, tools, KV q4_0)",
    coder          = "Qwen3 8B Q4 (coder: 32K native, reasoning, tools, KV q4_0)",
    coder_yarn     = "Qwen3 8B Q4 YaRN (coder: 65K extended 2x, reasoning, tools, KV q4_0)",
    specialist     = "Qwen2.5-Coder 7B Q6_K Instruct (specialist: 32K native, best code, KV q4_0)",
    efficient      = "Qwen3.5 4B Q8 (efficient: 16K native, reasoning, tools, KV q4_0)",
    vision         = "LLaVA-NeXT-8B Q6_K (vision: 4K mmproj limit, multimodal, OCR, KV q4_0)",
    inkling_iq4    = "Inkling-2-Mini IQ4_XS (26.4B MoE, 4K text/4K vision, tools, KV q4_0)",

    -- NVPAIR models (via NVPAIR proxy on port 9932 - both local & Windows cluster)
    pair_qwen25_coder  = "Qwen2.5-Coder-7B Q4 (PAIR: 32K native, best code)",
    pair_qwen3_8b      = "Qwen3-8B Q4 (PAIR: 32K native, reasoning)",
    pair_llava_mistral = "LLaVA-1.6-Mistral-7B Q4 (PAIR: 4K vision)",
    pair_nemotron_e4b  = "Nemotron-3.5-Bolt-E4B Q4 (PAIR: 128K native, fast)",
    pair_qwen35_4b     = "Qwen3.5-4B Q4 (PAIR: 16K native, efficient)",
    pair_deepseek_coder = "DeepSeek-Coder-V2-Lite Q4 (PAIR: 128K, 338 langs, MoE)",
    pair_llama31_8b    = "Llama-3.1-8B Q4 (PAIR: 128K native, general)",
    pair_nemotron_30b  = "Nemotron-3.5-Lightning-30B Q4 (PAIR: 128K, MoE)",
    pair_qwen3_coder_30b = "Qwen3-Coder-30B Q4 (PAIR: 256K, MoE, agentic)",
    pair_inkling       = "Inkling-2-Mini Q4 (PAIR: 4K vision, MoE)",
    pair_wizard_vicuna = "Wizard-Vicuna-13B Q4 (PAIR: Ollama, general chat)",
  },

  -- ============================================================
  -- STARTUP SCRIPTS
  -- ============================================================
  -- Maps model key -> script path (relative to ~ or absolute)
  -- Scripts should start llama-server and daemonize it.
  -- The plugin calls: bash -c "cd ~ && <script>"
  -- Only needed for LOCAL models (endpoint = "local" or no endpoint)
  scripts = {
    allrounder     = "llama/scripts/llm-NEMOTRON-allrounder-reasoning-tools-65k.sh",
    coder          = "llama/scripts/llm-QWEN3-8B-coder-reasoning-tools-24k.sh",
    coder_yarn     = "llama/scripts/llm-QWEN3-8B-coder-reasoning-tools-yarn-65k.sh",
    specialist     = "llama/scripts/llm-QWEN2.5-CODER-7B-specialist-32k.sh",
    efficient      = "llama/scripts/llm-QWEN3.5-4B-efficient-reasoning-tools-16k.sh",
    vision         = "llama/scripts/llm-llava-next-8b-vision.sh",
    inkling_iq4    = "llama/scripts/llm-Inkling2-Mini-IQ4_XS.sh",
    -- PAIR models don't need scripts (managed by NVPAIR)
  },

  -- ============================================================
  -- PER-MODEL GENERATION PARAMETERS
  -- ============================================================
  -- These override global defaults (temperature, max_tokens, top_p)
  -- Supports nested 'completion' table for inline completion settings
  -- IMPORTANT: Add `endpoint = "local"` or `endpoint = "pair"` to route requests
  -- For NVPAIR models, add `model_id` matching the NVPAIR model name
  model_config = {
    -- Local models (use local llama.cpp scripts)
    inkling_iq4 = {
      endpoint = "local",
      temperature = 0.7,
      top_p = 0.8,
      max_tokens = 4096,
      completion = {
        max_lines = 1,
        temperature = 0.2,
        top_p = 0.8,
        max_tokens = 64,
        stop_sequences = { "\n" }
      }
    },
    coder_yarn = {
      endpoint = "local",
      temperature = 0.3,
      top_p = 0.9,
      max_tokens = 8192,
      completion = { max_lines = 20, temperature = 0.1, top_p = 0.95, max_tokens = 256 }
    },

    -- NVPAIR models (via NVPAIR proxy on port 9932)
    pair_qwen25_coder = {
      endpoint = "pair",
      model_id = "Qwen/Qwen2.5-Coder-7B-GGUF:Q4_K_M",
      temperature = 0.2,
      top_p = 0.95,
      max_tokens = 8192,
      completion = { max_lines = 20, temperature = 0.1, top_p = 0.95, max_tokens = 256 }
    },
    pair_qwen3_8b = {
      endpoint = "pair",
      model_id = "Qwen/Qwen3-8B-GGUF:Q4_K_M",
      temperature = 0.3,
      top_p = 0.9,
      max_tokens = 8192,
      completion = { max_lines = 10, temperature = 0.2, top_p = 0.9, max_tokens = 128 }
    },
    pair_llava_mistral = {
      endpoint = "pair",
      model_id = "cjpais/llava-1.6-mistral-7b-gguf:Q4_K_M",
      temperature = 0.4,
      top_p = 0.9,
      max_tokens = 4096,
      completion = { max_lines = 1, temperature = 0.3, top_p = 0.9, max_tokens = 64 }
    },
    pair_nemotron_e4b = {
      endpoint = "pair",
      model_id = "nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB:Q4_K_M",
      temperature = 0.4,
      top_p = 0.9,
      max_tokens = 8192,
      completion = { max_lines = 10, temperature = 0.2, top_p = 0.9, max_tokens = 128 }
    },
    pair_qwen35_4b = {
      endpoint = "pair",
      model_id = "unsloth/Qwen3.5-4B-GGUF:Q4_K_M",
      temperature = 0.5,
      top_p = 0.9,
      max_tokens = 2048,
      completion = { max_lines = 5, temperature = 0.2, top_p = 0.9, max_tokens = 128 }
    },
    pair_deepseek_coder = {
      endpoint = "pair",
      model_id = "bartowski/DeepSeek-Coder-V2-Lite-Instruct-GGUF:Q4_K_M",
      temperature = 0.3,
      top_p = 0.9,
      max_tokens = 8192,
      completion = { max_lines = 20, temperature = 0.1, top_p = 0.95, max_tokens = 256 }
    },
    pair_llama31_8b = {
      endpoint = "pair",
      model_id = "bartowski/Meta-Llama-3.1-8B-Instruct-GGUF:Q4_K_M",
      temperature = 0.3,
      top_p = 0.9,
      max_tokens = 8192,
      completion = { max_lines = 20, temperature = 0.1, top_p = 0.95, max_tokens = 256 }
    },
    pair_nemotron_30b = {
      endpoint = "pair",
      model_id = "bartowski/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-GGUF:Q4_K_M",
      temperature = 0.4,
      top_p = 0.9,
      max_tokens = 8192,
      completion = { max_lines = 10, temperature = 0.2, top_p = 0.9, max_tokens = 128 }
    },
    pair_qwen3_coder_30b = {
      endpoint = "pair",
      model_id = "ggml-org/Qwen3-Coder-30B-A3B-Instruct-GGUF:Q4_K_M",
      temperature = 0.3,
      top_p = 0.95,
      max_tokens = 8192,
      completion = { max_lines = 20, temperature = 0.1, top_p = 0.95, max_tokens = 256 }
    },
    pair_inkling = {
      endpoint = "pair",
      model_id = "unsloth/Inkling-2-Mini-GGUF:Q4_K_M",
      temperature = 0.7,
      top_p = 0.8,
      max_tokens = 4096,
      completion = { max_lines = 1, temperature = 0.2, top_p = 0.8, max_tokens = 64, stop_sequences = { "\n" } }
    },
    pair_wizard_vicuna = {
      endpoint = "pair",
      model_id = "wizard-vicuna:13b-q4_K_M",
      temperature = 0.7,
      top_p = 0.9,
      max_tokens = 4096,
      completion = { max_lines = 5, temperature = 0.3, top_p = 0.9, max_tokens = 128 }
    },
  },

  -- ============================================================
  -- VISION DETECTION
  -- ============================================================
  -- Filename keywords that indicate a vision-capable model.
  -- Used for fallback detection when API probe fails.
  vision_keywords = { "llava", "bakllava", "llava-next", "llava-1.5", "llava-1.6", "vision", "inkling" },

  -- Enable API probe for vision capability (sends test image to /v1/chat/completions)
  -- If false, uses filename fallback only.
  vision_probe = true,

  -- ============================================================
  -- DEFAULT MODEL
  -- ============================================================
  -- Must match a key in 'models' table above
  default_model = "inkling_iq4",

  -- ============================================================
  -- GLOBAL GENERATION DEFAULTS
  -- ============================================================
  temperature = 0.7,
  max_tokens  = 4096,
  top_p       = 0.8,

  -- ============================================================
  -- CONTEXT GATHERING (for inline completion)
  -- ============================================================
  context = {
    max_tokens = 2000,
    include_imports = true,
    include_types = true,
    include_tests = true,
    max_related_files = 3,
  },

  -- ============================================================
  -- TEST COMMAND
  -- ============================================================
  -- % expands to current file path
  -- ${1:r} expands to file path without extension
  test_commands = {
    python = "python3 %",
    bash   = "bash %",
    java   = "javac % && java ${1:r}",
    node   = "node %",
    go     = "go run %",
    rust   = "rustc % && ./${1:r}",
    pytest = "pytest",
  },

  -- ============================================================
  -- KEYMAPS
  -- ============================================================
  -- All use <leader>a prefix by default
  keymaps = {
    send_msg           = "<leader>as",   -- Send message (text only)
    vision_msg         = "<leader>av",   -- Send message + image (vision models)
    new_chat           = "<leader>an",   -- New chat (clear history)
    toggle_chat        = "<leader>.",    -- Toggle chat window show/hide
    run_tests          = "<leader>at",   -- Run tests -> AI analysis
    edit_code          = "<leader>ae",   -- Edit code in place (whole file)
    ask_file           = "<leader>af",   -- Ask AI about current file
    edit_sel           = "<leader>ah",   -- AI edit highlighted selection
    show_scripts       = "<leader>ai",   -- Show startup scripts reminder
    switch_model       = "<leader>am",   -- Switch AI model
    refresh_model      = "<leader>ar",   -- Refresh model detection
    toggle_completion  = "<leader>ac",   -- Toggle AI completion on/off
    completion_trigger = "<C-space>",    -- Manual AI completion trigger (insert mode)
  },

  -- Keymap scope: true = global (work anywhere), false = buffer-local (chat window only)
  global_keymaps = true,

  -- ============================================================
  -- COMPLETION CONFIGURATION
  -- ============================================================
  completion = {
    enabled = true,
    keymap = "<C-space>",
    trigger_chars = {},
    max_items = 5,
    -- Global defaults (used as base for deep merge)
    temperature = 0.2,
    top_p = 0.8,
    max_tokens = 64,
    stop_sequences = { "\n" },
    max_lines = 1,
    prompt_template = nil,
    -- Filetype-specific overrides (merged on top of model_config.completion)
    filetypes = {
      lua = { max_lines = 10, temperature = 0.1, top_p = 0.95 },
      python = { max_lines = 5, temperature = 0.1, top_p = 0.9 },
      javascript = { max_lines = 8, temperature = 0.2 },
      typescript = { max_lines = 8, temperature = 0.2 },
      go = { max_lines = 10, temperature = 0.15 },
      rust = { max_lines = 15, temperature = 0.15 },
      c = { max_lines = 5, temperature = 0.1 },
      cpp = { max_lines = 5, temperature = 0.1 },
      java = { max_lines = 8, temperature = 0.15 },
      html = { max_lines = 3, temperature = 0.2 },
      css = { max_lines = 3, temperature = 0.2 },
      json = { max_lines = 1, temperature = 0.05 },
      yaml = { max_lines = 3, temperature = 0.1 },
      markdown = { max_lines = 3, temperature = 0.3 },
      sql = { max_lines = 5, temperature = 0.1 },
      sh = { max_lines = 3, temperature = 0.1 },
      bash = { max_lines = 3, temperature = 0.1 },
      zsh = { max_lines = 3, temperature = 0.1 },
      fish = { max_lines = 3, temperature = 0.1 },
      dockerfile = { max_lines = 3, temperature = 0.1 },
      toml = { max_lines = 3, temperature = 0.1 },
    },
  },
}