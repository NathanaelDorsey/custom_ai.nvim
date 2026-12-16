-- custom_ai.nvim — Remote Model Configuration
-- Defines remote endpoints and model launch scripts
-- Users provide their own launch scripts; plugin handles detection/management

local M = {}

-- Get default remote configuration
function M.get_defaults()
  return {
    -- Remote endpoint definitions
    -- Each endpoint defines how to reach a llama.cpp server
    endpoints = {
      -- Example local endpoint (default llama.cpp server)
      -- ["local"] = {
      --   host = "127.0.0.1",
      --   port = 9931,
      --   type = "llama",           -- "llama" | "openai" | "ollama" | "vllm"
      --   name = "local",           -- Display name
      -- },

      -- Example remote endpoint (Windows machine via Tailscale)
      -- ["windows"] = {
      --   host = "100.97.128.106",  -- Tailscale IP
      --   port = 9933,
      --   type = "llama",
      --   name = "windows",
      -- },

      -- Example remote via SSH tunnel
      -- ["remote-gpu"] = {
      --   host = "127.0.0.1",       -- Local tunnel endpoint
      --   port = 9934,              -- Local port forwarded via SSH
      --   type = "llama",
      --   name = "remote-gpu",
      --   ssh = {
      --     host = "gpu-box",       -- SSH host alias
      --     remote_port = 9931,     -- Remote port on GPU box
      --     local_port = 9934,      -- Local port to forward
      --   },
      -- },
    },

    -- Model launch script definitions
    -- Each model key maps to a script that starts the model server
    -- Scripts are user-provided; plugin only runs them and monitors health
    scripts = {
      -- Local models (run via podman/docker/host)
      -- ["qwen3-8b"] = {
      --   endpoint = "local",
      --   command = "~/llama/scripts/llm-qwen3-8b.sh",  -- User's launch script
      --   port = 9931,
      --   gpu_layers = 10,
      --   vision = false,
      --   reasoning = false,
      -- },

      -- Remote models (run via SSH on remote machine)
      -- ["gemma-4-12b"] = {
      --   endpoint = "windows",
      --   command = "~/llama/scripts/llm-gemma-4-12b-windows.sh",  -- Runs on remote via SSH
      --   port = 9933,
      --   gpu_layers = 10,
      --   vision = false,
      --   reasoning = false,
      -- },

      -- Vision models
      -- ["llava"] = {
      --   endpoint = "local",
      --   command = "~/llama/scripts/llm-llava.sh",
      --   port = 9931,
      --   vision = true,
      -- },

      -- Reasoning models (output to reasoning_content)
      -- ["nemotron-lightning"] = {
      --   endpoint = "windows",
      --   command = "~/llama/scripts/llm-nemotron-lightning.sh",
      --   port = 9933,
      --   reasoning = true,
      -- },
    },

    -- Endpoint health check configuration
    health_check = {
      enabled = true,
      interval_ms = 30000,        -- Check every 30 seconds
      timeout_ms = 5000,          -- Timeout for health check
      endpoints = nil,            -- nil = check all endpoints
    },

    -- Model detection settings
    detection = {
      auto_refresh = true,        -- Auto-refresh on model switch
      timeout_ms = 5000,          -- Timeout for /v1/models call
      retry_attempts = 3,         -- Retry failed detections
      retry_delay_ms = 1000,      -- Delay between retries
    },

    -- Streaming configuration
    streaming = {
      enabled = true,
      chunk_timeout_ms = 30000,   -- Timeout for stream chunks
      buffer_size = 8192,         -- Read buffer size
    },

    -- Vision detection
    vision = {
      probe_enabled = true,
      probe_timeout_ms = 5000,
      keywords = { "llava", "bakllava", "llava-next", "llava-1.5", "llava-1.6", "vision", "inkling" },
    },

    -- Reasoning detection
    reasoning = {
      -- Models that output reasoning_content (thinking tokens)
      -- Can be overridden per-model in scripts
      models = {},  -- e.g., { "nemotron-lightning-30b", "inkling-2-mini" }
    },
  }
end

return M