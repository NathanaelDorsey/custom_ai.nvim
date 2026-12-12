# custom_ai.nvim

Local **llama.cpp** AI integration for Neovim — connect directly to a `llama-server` instance running on your machine, or to NVIDIA PAIR proxy endpoints.

Designed for single-GPU setups (e.g. 8GB VRAM) where you run one model at a time on a single port, switching between specialized models as needed.

## Key Features

| Feature | Description |
|---------|-------------|
| **Auto-detection** | Queries `GET /v1/models` to detect which model is running |
| **Model switching** | Kills old server, starts new one, verifies health — safe across local and PAIR endpoints |
| **Vision support** | Sends `image_url` content parts for multimodal models (LLaVA, Inkling, etc.) |
| **Message queue** | Prevents overlapping requests; messages processed in order |
| **Read-only chat** | Toggle show/hide chat buffer; responses persist while closed |
| **File-aware asking** | Send current file content + question to AI |
| **Code editing** | Edit whole file or highlighted selection with full-file context |
| **Test analysis** | Run tests, truncate output, send to AI for analysis |
| **Inline completion** | AI code completions via blink.cmp with project context |
| **Multi-endpoint** | Route per-model to local llama.cpp or NVIDIA PAIR proxy endpoints |
| **nvpair remote mgmt** | Load/eject/check models on remote PAIR cluster nodes |
| **Container-aware** | Auto-starts podman/docker container if not running |
| **Configurable** | Models, scripts, keymaps, server URL all configurable via `setup()` |

---

## Installation

### With [lazy.nvim](https://github.com/folke/lazy.nvim)

**Option 1: Inline config**
```lua
{
  dir = "~/custom_ai.nvim",  -- or your repo
  config = function()
    require("custom_ai").setup({
      server = { host = "127.0.0.1", port = 9931, container = "cuda-dev" },
      models = {
        allrounder = "Nemotron-Bolt-E4B Q4_K_M (allrounder: 65K, reasoning, tools)",
        coder      = "Qwen3 8B Q4 (coder: 32K native, reasoning, tools)",
        vision     = "LLaVA-NeXT-8B Q6_K (vision: 4K, multimodal, OCR)",
      },
      scripts = {
        allrounder = "llama/scripts/llm-NEMOTRON-allrounder-reasoning-tools-65k.sh",
        coder      = "llama/scripts/llm-QWEN3-8B-coder-reasoning-tools-24k.sh",
        vision     = "llama/scripts/llm-llava-next-8b-vision.sh",
      },
    })

    vim.keymap.set("n", "<leader>.", require("custom_ai").chat)
  end,
}
```

**Option 2: Separate config file (recommended)**

Copy `lua/custom_ai/config/user_example.lua` to your Neovim config:

```bash
# Linux/macOS
cp ~/custom_ai.nvim/lua/custom_ai/config/user_example.lua ~/.config/nvim/lua/custom_ai_config.lua

# Windows
copy %USERPROFILE%\custom_ai.nvim\lua\custom_ai\config\user_example.lua %LOCALAPPDATA%\nvim\lua\custom_ai_config.lua
```

Edit `custom_ai_config.lua` with your models/scripts, then:

```lua
{
  dir = "~/custom_ai.nvim",
  config = function()
    local ok, user_config = pcall(require, "custom_ai_config")
    if not ok then user_config = {} end
    require("custom_ai").setup(user_config)
  end,
}
```

This keeps your personal config separate from the plugin — easy to update the plugin without losing your settings.

### Manual

Copy `lua/custom_ai/init.lua` into your Neovim config (e.g. `~/.config/nvim/lua/custom_ai/init.lua`):

```lua
local custom_ai = require("custom_ai")
custom_ai.setup({
  server = { host = "127.0.0.1", port = 9931, container = nil },
  -- ... see Configuration below
})

vim.keymap.set("n", "<leader>.", custom_ai.chat)
```

---

## Configuration

Call `require("custom_ai").setup({ ... })` with any of these options. Defaults are loaded from `lua/custom_ai/config/` (models, scripts, model_config) and user config is deep-merged on top.

```lua
require("custom_ai").setup({
  -- Server connection (single local server fallback)
  server = {
    host = "127.0.0.1",
    port = 9931,
    -- nvpair remote model management (broker-based, off by default)
    nvpair_enabled = false,
    nvpair_broker_path = "~/.local/bin/nvpair-ui-broker",
    nvpair_cluster_dir = "~/.config/Nvidia Corporation/Personal AI Router/cluster",
    nvpair_remote_node = "NatesPC",
    nvpair_remote_engine = "llamacpp",
    -- container: nil/false = run on host, string = podman/docker container name
    --   container = "cuda-dev"     -- auto-starts container if stopped
    --   container = nil            -- run llama-server directly on host
    container = nil,
  },

  -- Optional multi-endpoint configuration (e.g., local llama.cpp + NVIDIA PAIR proxies)
  -- Each model in model_config can specify `endpoint = "local"` or `endpoint = "pair"`
  endpoints = {
    ["local"] = { host = "127.0.0.1", port = 9931, type = "llama" },
    pair      = { host = "127.0.0.1", port = 9932, type = "openai" },   -- PAIR llamacpp facade
    pair_ollama = { host = "127.0.0.1", port = 11434, type = "ollama" }, -- PAIR ollama facade
  },

  -- Verbose logging: true = show INFO messages, false = only WARN/ERROR (default: false)
  verbose = false,

  -- Model definitions: key -> display name
  -- Used for auto-detection matching and display
  models = {
    allrounder = "Nemotron-Bolt-E4B Q4_K_M (allrounder: 65K, reasoning, tools)",
    coder      = "Qwen3 8B Q4 (coder: 32K native, reasoning, tools)",
    specialist = "Qwen2.5-Coder 7B Q6_K Instruct (specialist: 32K native)",
    efficient  = "Qwen3.5 4B Q8 (efficient: 16K, reasoning, tools)",
    vision     = "LLaVA-NeXT-8B Q6_K (vision: 4K, multimodal, OCR)",
    coder_yarn = "Qwen3 8B Q4 YaRN (coder: 65K extended 2x)",
    inkling_iq4 = "Inkling-2-Mini IQ4_XS (26.4B MoE, 4K text/4K vision)",
    -- Add your own models here (override defaults or add new keys)
  },

  -- Per-model generation parameters
  model_config = {
    allrounder = { temperature = 0.7, top_p = 0.8, max_tokens = 4096,
      completion = { max_lines = 1, temperature = 0.2, max_tokens = 64 } },
    coder      = { temperature = 0.3, top_p = 0.9, max_tokens = 8192,
      completion = { max_lines = 10, temperature = 0.2, max_tokens = 256 } },
    specialist = { temperature = 0.2, top_p = 0.95, max_tokens = 8192,
      completion = { max_lines = 20, temperature = 0.2, max_tokens = 512 } },
    efficient  = { temperature = 0.5, top_p = 0.9, max_tokens = 2048,
      completion = { max_lines = 5, temperature = 0.2, max_tokens = 128 } },
    vision     = { temperature = 0.4, top_p = 0.9, max_tokens = 4096,
      completion = { max_lines = 1, temperature = 0.3, max_tokens = 64 } },
    coder_yarn = { temperature = 0.3, top_p = 0.9, max_tokens = 8192,
      completion = { max_lines = 20, temperature = 0.1, max_tokens = 256 } },
    inkling_iq4 = { temperature = 0.7, top_p = 0.8, max_tokens = 4096,
      completion = { max_lines = 1, temperature = 0.2, max_tokens = 64 } },
    -- PAIR models route via endpoint + model_id:
    -- pair_qwen25_coder = {
    --   endpoint = "pair",
    --   model_id = "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M",
    --   temperature = 0.2,
    --   top_p = 0.95,
    --   max_tokens = 8192,
    -- },
  },

  default_model = "allrounder",
  temperature = 0.7,
  max_tokens  = 4096,
  top_p       = 0.8,

  -- Startup scripts (run in terminal to start llama-server)
  -- Keys must match models table. Only needed for LOCAL models.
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

  -- Vision detection keywords (filename patterns for auto-detection)
  vision_keywords = { "llava", "bakllava", "llava-next", "llava-1.5", "llava-1.6", "vision", "inkling" },

  -- Enable API probe for vision capability (sends test image to /v1/chat/completions)
  vision_probe = true,

  -- Test commands for <leader>at
  test_commands = {
    python = "python3 %",
    bash   = "bash %",
    java   = "javac % && java ${1:r}",
    node   = "node %",
    go     = "go run %",
    rust   = "rustc % && ./${1:r}",
    pytest = "pytest",
  },

  -- Keymaps (all use <leader>a prefix by default)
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
    -- nvpair remote model management (requires server.nvpair_enabled = true)
    nvpair_load        = "<leader>aL",   -- Load model on remote nvpair node
    nvpair_eject       = "<leader>aE",   -- Eject model from remote nvpair node
    nvpair_check       = "<leader>aC",   -- Check remote engines on nvpair node
  },

  -- Keymap scope: true = global (work anywhere), false = buffer-local (chat window only)
  global_keymaps = true,

  -- Context gathering for completions (LSP + treesitter)
  context = {
    max_tokens = 2000,
    include_imports = true,
    include_types = true,
    include_tests = true,
    max_related_files = 3,
  },

  -- Completion configuration
  completion = {
    enabled = true,
    keymap = "<C-space>",
    trigger_chars = {},
    max_items = 5,
    temperature = 0.2,
    top_p = 0.8,
    max_tokens = 64,
    stop_sequences = { "\n" },
    max_lines = 1,
    prompt_template = nil,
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
})
```

### User config file example

See `custom_ai_config.example.lua` in the repo root for a complete example that includes:

- Container mode (`container = "cuda-dev"`)
- Multi-endpoint setup (local + PAIR proxies)
- All 7 local models + 10 PAIR models
- Per-model `model_config` with `endpoint` + `model_id` for PAIR routing
- Full keymaps including nvpair remote management

---

## Completion (Inline AI Code Completion)

The plugin integrates with **blink.cmp** to provide inline AI-powered code completions.

### Setup

Requires [blink.cmp](https://github.com/Saghen/blink.cmp) to be installed and configured:

```lua
{
  "saghen/blink.cmp",
  dependencies = { "your-username/custom_ai.nvim" },
  opts = {
    sources = {
      default = { "lsp", "path", "snippets", "buffer", "custom_ai" },
      providers = {
        custom_ai = {
          name = "custom_ai",
          module = "custom_ai.completion",
        },
      },
    },
  },
}
```

**Note:** The plugin automatically registers itself as a blink.cmp source when `setup()` is called with `completion.enabled = true`. You only need to add `"custom_ai"` to your `sources.default` list.

### Configuration

```lua
require("custom_ai").setup({
  completion = {
    enabled = true,
    keymap = "<C-space>",
    trigger_chars = {},
    max_items = 5,
    timeout_ms = 5000,
    filetypes = { ... },   -- per-filetype overrides
  },
  model_config = {
    allrounder = { completion = { max_lines = 1, ... } },
    coder      = { completion = { max_lines = 10, ... } },
    specialist = { completion = { max_lines = 20, ... } },
  },
})
```

### Usage

1. **Trigger completion**: In insert mode, press `<C-space>` (or your configured `keymaps.completion_trigger`)
2. **Navigate**: Use `<C-n>` / `<C-p>` or arrow keys to select
3. **Accept**: Press `<CR>` or `<Tab>` to insert
4. **Toggle on/off**: Press `<leader>ac` or run `:AICompletionToggle`

### Commands

| Command | Action |
|---------|--------|
| `:AICompletionToggle` | Toggle AI completion on/off |

### Keymaps

| Key | Action | Mode |
|-----|--------|------|
| `<C-space>` | Trigger AI completion | Insert |
| `<leader>ac` | Toggle AI completion | Normal |

---

## Container Support

The plugin can auto-start a podman/docker container for `llama-server`:

```lua
server = {
  host = "127.0.0.1",
  port = 9931,
  container = "cuda-dev",  -- podman/docker container name
}
```

**Behavior:**
- Container running → proceeds normally
- Container stopped → auto-starts it, then runs your startup script
- Container doesn't exist → shows ERROR, doesn't run script
- `container = nil` (default) → runs on host directly

Your startup scripts should use `podman exec` or `distrobox-enter` to run inside the container. All scripts in `llama/scripts/` already use `CONTAINER="cuda-dev"` and run via `podman exec`.

---

## Multi-Endpoint & NVIDIA PAIR Support

custom_ai.nvim supports multiple endpoints simultaneously (e.g. a local `llama.cpp` on port 9931 and a NVIDIA PAIR proxy on port 9932). Each model can be routed to a specific endpoint via `model_config[key].endpoint` and identified by `model_config[key].model_id`.

### Example PAIR configuration

```lua
endpoints = {
  ["local"] = { host = "127.0.0.1", port = 9931, type = "llama" },
  pair      = { host = "127.0.0.1", port = 9932, type = "openai" },
  pair_ollama = { host = "127.0.0.1", port = 11434, type = "ollama" },
},

model_config = {
  -- Local model (started via script)
  allrounder = { temperature = 0.7, max_tokens = 4096 },

  -- PAIR model (managed by NVPAIR, no local script needed)
  pair_qwen25_coder = {
    endpoint = "pair",
    model_id = "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M",
    temperature = 0.2,
    max_tokens = 8192,
  },
  pair_llava_mistral = {
    endpoint = "pair",
    model_id = "cjpais/llava-1.6-mistral-7b-gguf:Q4_K_M",
    temperature = 0.4,
    max_tokens = 4096,
  },
}
```

### PAIR model detection

When connected to a PAIR endpoint, `GET /v1/models` returns the entire cluster inventory. The plugin:

- Prefers models with `status.value == "loaded"` / `"loading"`
- Falls back to preserving the active on-demand model when all are `"unloaded"`
- Matches `model_id` exactly (case-insensitive, Ollama `:latest` normalized)
- Dynamically registers unconfigured PAIR models so they appear in the model switcher
- Detects vision via `architecture.input_modalities` metadata first

### Safe model switching

Switching models (`<leader>am`):

- **Local models**: Kills the old local server, starts the new startup script, verifies health via `/v1/models`
- **PAIR models**: Skips local startup script, does NOT kill PAIR's managed engine, verifies availability on PAIR `/v1/models`
- **Local → PAIR or PAIR → local**: Stops the local server before switching to a PAIR model (frees VRAM)

---

## nvpair Remote Model Management

When `server.nvpair_enabled = true`, the plugin can talk to the NVIDIA PAIR broker (JSON-RPC over stdio) to manage models on remote cluster nodes:

| User command | Keymap | Description |
|--------------|--------|-------------|
| `:AIPairLoad` | `<leader>aL` | Load a model on the remote nvpair node |
| `:AIPairEject` | `<leader>aE` | Eject a model from the remote nvpair node |
| `:AIPairCheck` | `<leader>aC` | Check remote engines on the nvpair node |

See also `pair-model-control.sh` (shell script for load/eject/list) and `pair_broker_client.py` (Python client) in the repo root.

---

## Workflow

1. **Start a server** in a terminal:
   ```bash
   # Local model (runs llama-server inside cuda-dev container)
   cd ~ && llama/scripts/llm-NEMOTRON-allrounder-reasoning-tools-65k.sh

   # Or PAIR: ensure PAIR/nvpair-tui is running, models load on demand
   ```

2. **Open Neovim** — the plugin auto-detects the running model on startup (checks all configured endpoints)

3. **Open chat**: `<leader>.` (or run `:AIChat`)

4. **Send a message**: `<leader>as` (or `<leader>av` for vision with an image)

5. **Switch models**: `<leader>am` (or call `:lua require("custom_ai").switch_model()`)

6. **Refresh model detection**: `<leader>ar`

7. **Toggle completion**: `<leader>ac`

> **Note:** `:AIChat` works even when `global_keymaps = false` since it's a command, not a keymap.

---

## Default Models

The plugin ships with default models in `lua/custom_ai/config/models.lua`:

| Key | Description |
|-----|-------------|
| `allrounder` | Nemotron-Bolt-E4B — general purpose, 65K context |
| `coder` | Qwen3 8B — code-specialized, 32K native |
| `specialist` | Qwen2.5-Coder 7B — best code quality, 32K native |
| `efficient` | Qwen3.5 4B — small/fast, 16K native |
| `vision` | LLaVA-NeXT-8B — multimodal, 4K (mmproj limit) |
| `coder_yarn` | Qwen3 8B YaRN — 65K extended context |
| `inkling_iq4` | Inkling-2-Mini IQ4_XS — 26.4B MoE, 4K text/vision |

**To customize:** Add/override models in your `custom_ai_config.lua`:
```lua
models = {
  allrounder = "My Allrounder (65K)",
  coder      = "My Coder (32K)",
  vision     = "BakLLaVA 7B Q4 (vision)",
  my_model   = "Custom Model (128K)",  -- add more
}
```

PAIR models (via NVPAIR proxy) are configured separately with `endpoint = "pair"` and `model_id` — see `custom_ai_config.example.lua` for the full list of 10 example PAIR models.

---

## Startup Scripts

Local models are started via shell scripts in `llama/scripts/`. Each script:

- Kills any existing server on port 9931 inside the container
- Starts `llama-server` with KV cache quantization (`-ctk q4_0 -ctv q4_0`), batch 4096, and full GPU offload
- Daemonizes via `podman exec -d`

| Script | Model | Context | VRAM |
|--------|-------|---------|------|
| `llm-NEMOTRON-allrounder-reasoning-tools-65k.sh` | Nemotron-Bolt-E4B Q4_K_M | 65K native | ~5.8 GB |
| `llm-QWEN3-8B-coder-reasoning-tools-24k.sh` | Qwen3 8B Q4 | 32K native | ~5.2 GB |
| `llm-QWEN3-8B-coder-reasoning-tools-yarn-65k.sh` | Qwen3 8B Q4 YaRN | 65K (2x YaRN) | ~6.5 GB |
| `llm-QWEN2.5-CODER-7B-specialist-32k.sh` | Qwen2.5-Coder 7B Q6_K | 32K native | ~6.8 GB |
| `llm-QWEN3.5-4B-efficient-reasoning-tools-16k.sh` | Qwen3.5 4B Q8 | 16K native | ~5.0 GB |
| `llm-llava-next-8b-vision.sh` | LLaVA-NeXT-8B Q6_K | 4K (mmproj) | ~6.5 GB |
| `llm-Inkling2-Mini-IQ4_XS.sh` | Inkling-2-Mini IQ4_XS | 4K text/4K vision | ~7.2 GB |
| `pair-noop.sh` | PAIR models | N/A | N/A (PAIR manages) |
| `stop-all-llamas.sh` | — | — | stops all servers |

Run one local script before using local AI. PAIR models load on demand via NVPAIR — no script needed.

---

## User Commands

| Command | Description |
|---------|-------------|
| `:AIChat` | Open AI chat window |
| `:AICompletionToggle` | Toggle AI completion on/off |
| `:AIPairLoad` | Load model on remote nvpair node (requires `nvpair_enabled`) |
| `:AIPairEject` | Eject model from remote nvpair node |
| `:AIPairCheck` | Check remote engines on nvpair node |

---

## Keymaps

| Key | Action | Mode |
|-----|--------|------|
| `<leader>.` | Toggle AI chat window | Normal |
| `<leader>an` | New AI chat (clear history) | Normal |
| `<leader>as` | Send message (text only) | Normal (chat) |
| `<leader>av` | Send message + image (vision) | Normal (chat) |
| `<leader>af` | Ask AI about current file | Normal |
| `<leader>ae` | Edit whole file with AI | Normal |
| `<leader>ah` | AI edit highlighted selection | Normal |
| `<leader>at` | Run tests → AI analysis | Normal |
| `<leader>am` | Switch AI model | Normal |
| `<leader>ar` | Refresh model detection | Normal |
| `<leader>ai` | Show startup scripts reminder | Normal |
| `<leader>ac` | Toggle AI completion | Normal |
| `<C-space>` | Trigger AI completion | Insert |
| `<leader>aL` | Load model on remote nvpair node | Normal |
| `<leader>aE` | Eject model from remote nvpair node | Normal |
| `<leader>aC` | Check remote engines on nvpair node | Normal |

When `global_keymaps = false`, chat-window keymaps (`send_msg`, `vision_msg`, `new_chat`, `toggle_chat`) are buffer-local only; all other keymaps remain global.

---

## Requirements

- Neovim 0.10+
- A running `llama-server` instance (from [llama.cpp](https://github.com/ggerganov/llama.cpp)) — or NVIDIA PAIR proxy
- `curl` available in PATH
- `bash` available for starting server scripts
- `podman` or `docker` (optional, for container support)
- [blink.cmp](https://github.com/Saghen/blink.cmp) (optional, for inline AI completion)
