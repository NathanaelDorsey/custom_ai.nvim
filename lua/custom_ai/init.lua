-- custom_ai.nvim
-- Local llama.cpp AI integration for Neovim
-- Connects to a llama.cpp server (e.g. llama-server on port 9931)
--
-- Features:
--   * Auto-detects running model via /v1/models
--   * Model switching with server restart
--   * Vision support (image_url content parts for LLaVA, etc.)
--   * Message queue (prevents overlapping requests)
--   * Read-only chat buffer with toggle show/hide
--   * File-aware asking, code editing, selection editing
--   * Test output truncation to fit context window
--   * AI-powered inline completion via blink.cmp
--
-- Usage:
--   local custom_ai = require("custom_ai")
--   custom_ai.setup({
--     server = { host = "127.0.0.1", port = 9931, container = "cuda-dev" },
--     -- models, scripts, model_config, keymaps, etc. can be overridden here
--   })
--   vim.keymap.set("n", "<leader>.", custom_ai.chat)

local M = {}

-- ---------------------------------------------------------------------------
-- Configuration (modular, loaded from lua/custom_ai/config/)
-- ---------------------------------------------------------------------------

local config_loader = require("custom_ai.config")
local endpoint = require("custom_ai.endpoint")
local remote = require("custom_ai.remote")

-- ---------------------------------------------------------------------------
-- Module state
-- ---------------------------------------------------------------------------

local state = {
  buf = nil,
  win = nil,
  messages = {},
  queue = {},
  sending = false,
  detected_model = nil,
  detected_model_id = nil,
  detected_model_meta = nil,
  detected_load_state = nil,
  detected_vision = false,
  server_pid = nil,
  current_model_key = nil,
  current_model_id = nil,
  current_endpoint_name = nil,
  configured_default_model = nil,
  dynamic_models = {},
  completion_enabled = true,
}

local config = {}

-- ---------------------------------------------------------------------------
-- Setup
-- ---------------------------------------------------------------------------

function M.setup(opts)
  -- Merge user opts with modular defaults
  config = config_loader.merge(opts or {})

  -- Validate default_model exists
  if config.models and config.default_model and not config.models[config.default_model] then
    vim.notify("custom_ai.nvim: default_model '" .. config.default_model .. "' not found in models config", vim.log.levels.WARN)
    config.default_model = next(config.models)
  end

  state.configured_default_model = config.default_model
  state.current_model_key = config.default_model
  state.current_model_id = endpoint.resolve_model_id(config, state, state.current_model_key)
  local _, init_ep_name = endpoint.get_endpoint(config, state, state.current_model_key)
  state.current_endpoint_name = init_ep_name
  state.dynamic_models = {}

  -- Initialize completion module with config/state refs
  local completion = require("custom_ai.completion")
  completion.set_refs(config, state)

  -- Register blink.cmp source if completion enabled and blink.cmp available
  if config.completion and config.completion.enabled then
    local ok, blink = pcall(require, "blink.cmp")
    if ok then
      -- Merge custom_ai source into user's blink.cmp sources
      local sources = blink.config and blink.config.sources or {}
      sources.default = sources.default or {}
      -- Add custom_ai to default sources if not already present
      local has_custom_ai = false
      for _, src in ipairs(sources.default) do
        if src == "custom_ai" then has_custom_ai = true end
      end
      if not has_custom_ai then
        table.insert(sources.default, "custom_ai")
      end
      sources.providers = sources.providers or {}
      sources.providers.custom_ai = {
        name = "custom_ai",
        module = "custom_ai.completion",
        enabled = true,
      }
      -- Update blink.cmp config
      blink.setup({ sources = sources })
    else
      vim.notify("custom_ai.nvim: blink.cmp not found, completion disabled", vim.log.levels.WARN)
    end
  end

  -- Set up insert-mode completion trigger keymap
  local km = config.keymaps
  if km.completion_trigger then
    vim.keymap.set("i", km.completion_trigger, function()
      local ok, blink = pcall(require, "blink.cmp")
      if ok then
        blink.show({ providers = { "custom_ai" } })
      else
        vim.notify("custom_ai.nvim: blink.cmp not available for completion", vim.log.levels.WARN)
      end
    end, { desc = "Trigger AI completion" })
  end

  -- Always set up keymaps that work from anywhere (model mgmt, file ops, tests)
  M.setup_global_keymaps()

  -- Set up chat-window keymaps as global or buffer-local based on config
  if config.global_keymaps ~= false then
    M.setup_chat_keymaps_global()
  end

  -- Always create user command for opening chat (works regardless of global_keymaps)
  vim.api.nvim_create_user_command("AIChat", M.chat, { desc = "Open AI chat window" })
  vim.api.nvim_create_user_command("AICompletionToggle", M.toggle_completion, { desc = "Toggle AI completion" })
  vim.api.nvim_create_user_command("AIPairLoad", M.nvpair_load_model_remote, { desc = "Load model on remote nvpair node" })
  vim.api.nvim_create_user_command("AIPairEject", M.nvpair_eject_model_remote, { desc = "Eject model from remote nvpair node" })
  vim.api.nvim_create_user_command("AIPairCheck", M.nvpair_check_remote_engines, { desc = "Check remote engines on nvpair node" })

  -- Initialize remote model module (user-provided scripts, multi-endpoint)
  remote.setup(opts)

  -- Remote model management commands
  vim.api.nvim_create_user_command("AIRemoteStatus", function()
    remote.get_all_status()
  end, { desc = "Show remote model status across all endpoints" })
  vim.api.nvim_create_user_command("AIRemoteList", function()
    local remote_cfg = require("custom_ai.config.remote").get_defaults()
    local scripts = remote_cfg.scripts or {}
    local lines = {}
    for k, v in pairs(scripts) do
      table.insert(lines, string.format("  %s [%s:%s]", k, v.endpoint or "local", v.port or "?"))
    end
    if #lines == 0 then
      table.insert(lines, "  (no remote scripts configured)")
    end
    vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO, { title = "Remote Scripts" })
  end, { desc = "List available remote model scripts" })
  vim.api.nvim_create_user_command("AIRemoteLoad", function(opts_cmd)
    local target = opts_cmd.fargs[1]
    local model = opts_cmd.fargs[2]
    if not target or not model then
      vim.notify("Usage: AIRemoteLoad <endpoint> <model>", vim.log.levels.ERROR)
      return
    end
    require("custom_ai.remote").launch_model(model)
  end, { nargs = "+", desc = "Load model on endpoint (frees current): AIRemoteLoad <endpoint> <model>" })
  vim.api.nvim_create_user_command("AIRemoteEject", function(opts_cmd)
    local target = opts_cmd.fargs[1] or "local"
    remote.eject_all(target)
  end, { nargs = "?", desc = "Eject/free all models on endpoint: AIRemoteEject [endpoint]" })
  vim.api.nvim_create_user_command("AIRemoteEjectAll", function(opts_cmd)
    local target = opts_cmd.fargs[1]
    if not target then
      vim.notify("Usage: AIRemoteEjectAll <endpoint>", vim.log.levels.ERROR)
      return
    end
    require("custom_ai.remote").eject_all(target)
  end, { nargs = 1, desc = "Eject all models on endpoint: AIRemoteEjectAll <endpoint>" })
end

-- Set up keymaps that work from any buffer (model mgmt, file ops, tests)
function M.setup_global_keymaps()
  local km = config.keymaps

  vim.keymap.set("n", km.switch_model, M.switch_model, { desc = "Switch AI model" })
  vim.keymap.set("n", km.refresh_model, M.refresh_model, { desc = "Refresh model detection" })
  vim.keymap.set("n", km.ask_file, M.ask_file, { desc = "Ask AI about current file" })
  vim.keymap.set("n", km.run_tests, M.run_tests, { desc = "Run tests -> AI analysis" })
  vim.keymap.set("n", km.edit_code, M.edit_code, { desc = "Edit whole file with AI" })
  vim.keymap.set("n", km.edit_sel, M.edit_selection, { desc = "AI edit highlighted selection" })
  vim.keymap.set("n", km.show_scripts, M.show_scripts, { desc = "Show AI startup scripts" })

  -- nvpair remote model management keymaps (require server.nvpair_enabled = true)
  if km.nvpair_load then
    vim.keymap.set("n", km.nvpair_load, function()
      M.nvpair_load_model_remote()
    end, { desc = "Load model on remote nvpair node" })
  end
  if km.nvpair_eject then
    vim.keymap.set("n", km.nvpair_eject, function()
      M.nvpair_eject_model_remote()
    end, { desc = "Eject model from remote nvpair node" })
  end
  if km.nvpair_check then
    vim.keymap.set("n", km.nvpair_check, function()
      M.nvpair_check_remote_engines()
    end, { desc = "Check remote engines on nvpair node" })
  end

  -- Completion toggle keymap
  if km.toggle_completion then
    vim.keymap.set("n", km.toggle_completion, function()
      M.toggle_completion()
    end, { desc = "Toggle AI completion" })
  end
end

-- Set up chat-window keymaps as global (when global_keymaps=true)
function M.setup_chat_keymaps_global()
  local km = config.keymaps

  vim.keymap.set("n", km.toggle_chat, M.chat, { desc = "Toggle AI chat window" })
  vim.keymap.set("n", km.new_chat, M.new_chat, { desc = "New AI chat (clear history)" })
  -- send_msg and vision_msg are context-dependent; defined in setup_keymaps for chat buffer
end

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- Get current endpoint config and name for a model key (or active model)
local function current_endpoint(model_key)
  return endpoint.get_endpoint(config, state, model_key)
end

-- Get current API model identifier for a model key (or active model)
local function current_model_id(model_key)
  return endpoint.resolve_model_id(config, state, model_key)
end

-- Get human-readable display name for a model key
local function model_display_name(key_or_id)
  if not key_or_id then return "no model running" end
  if config.models and config.models[key_or_id] then
    return config.models[key_or_id]
  end
  return tostring(key_or_id)
end

-- Expose endpoint/model helpers publicly
M.current_endpoint = current_endpoint
M.current_model_id = current_model_id

-- Get container name from config (nil/false = run on host)
local function server_container()
  return config.server and config.server.container
end

-- Build API URL for chat completions
local function api_url(model_key)
  local ep = current_endpoint(model_key)
  return endpoint.chat_url(ep, config.server)
end

-- Build models URL
local function models_url(model_key)
  local ep = current_endpoint(model_key)
  return endpoint.models_url(ep, config.server)
end

-- Verbose logging helper
local function log_info(msg)
  if config.verbose then
    vim.notify(msg, vim.log.levels.INFO)
  end
end

-- Encode a local image file to a base64 data URL for vision models
local function image_to_data_url(image_path)
  local file = io.open(image_path, "rb")
  if not file then
    vim.notify("custom_ai.nvim: Cannot read image: " .. image_path, vim.log.levels.WARN)
    return nil
  end
  local data = file:read("*a")
  file:close()

  local ext = image_path:match("%.([%w]+)$") or ""
  ext = ext:lower()
  local mime = "image/jpeg"
  if ext == "png" then mime = "image/png"
  elseif ext == "gif" then mime = "image/gif"
  elseif ext == "webp" then mime = "image/webp"
  elseif ext == "bmp" then mime = "image/bmp"
  elseif ext == "jpg" or ext == "jpeg" then mime = "image/jpeg"
  end

  local b64 = vim.base64.encode(data)
  return string.format("data:%s;base64,%s", mime, b64)
end

-- Ensure container is running (for podman exec)
local function ensure_container_running()
  local container = server_container()
  if not container then return true end

  local result = vim.system({ "podman", "inspect", container, "--format", "{{.State.Status}}" }, { text = true }):wait()
  if result.code == 0 and result.stdout and result.stdout:match("running") then
    return true
  end

  log_info("custom_ai.nvim: Starting container " .. container .. "...")
  local start_result = vim.system({ "podman", "start", container }, { text = true }):wait()
  if start_result.code ~= 0 then
    vim.notify("custom_ai.nvim: Failed to start container " .. container .. ": " .. (start_result.stderr or "unknown"), vim.log.levels.ERROR)
    return false
  end
  log_info("custom_ai.nvim: Container " .. container .. " started")
  return true
end

-- Kill existing local llama.cpp server (container-aware and port-scoped so PAIR's managed engine is never killed)
local function kill_server()
  if state.server_pid then
    vim.fn.jobstart({ "kill", "-9", tostring(state.server_pid) }, { detach = true })
    state.server_pid = nil
    log_info("custom_ai.nvim: Stopped previous llama.cpp server")
  end

  local container = server_container()
  if container then
    -- Ensure container is running before trying to exec
    if not ensure_container_running() then
      return
    end
    -- Kill inside container where llama-server runs
    vim.fn.jobstart({ "podman", "exec", container, "pkill", "-9", "-f", "llama-server" }, { detach = true })
  else
    -- Kill only the local standalone server port on host (never blanket-kill PAIR's managed llama-server on 8081)
    local local_ep = (config.endpoints and config.endpoints["local"]) or config.server
    local local_port = (local_ep and local_ep.port) or 9931
    local port_pattern = string.format("llama-server.*(--port|-p)[= ]+%d", local_port)
    vim.fn.jobstart({ "pkill", "-9", "-f", port_pattern }, { detach = true })
  end
end

-- ============================================================================
-- nvpair broker API (remote model management on a PAIR cluster node)
-- Requires server.nvpair_enabled = true. Talks JSON-RPC to the nvpair broker
-- over stdio; routing/detection still goes through the endpoint module.
-- ============================================================================

-- Get nvpair broker path
local function nvpair_broker_path()
  return config.server.nvpair_broker_path or "~/.local/bin/nvpair-ui-broker"
end

-- Get nvpair cluster directory (mTLS certs)
local function nvpair_cluster_dir()
  return config.server.nvpair_cluster_dir or "~/.config/Nvidia Corporation/Personal AI Router/cluster"
end

-- Execute a JSON-RPC call to the nvpair broker (starts it on demand)
local function nvpair_rpc(method, params, callback)
  local broker_path = vim.fn.expand(nvpair_broker_path())
  local cluster_dir = vim.fn.expand(nvpair_cluster_dir())

  local job_id = vim.fn.jobstart({ broker_path, "--cluster-dir", cluster_dir }, {
    stdin = "pipe",
    stdout = "pipe",
    stderr = "null",
    cwd = vim.fn.fnamemodify(broker_path, ":h"),
    on_stdout = function(_, data)
      if not data then return end
      for _, line in ipairs(data) do
        if line and line ~= "" then
          local ok, resp = pcall(vim.json.decode, line)
          if ok and resp and resp.id then
            if state.nvpair_pending and state.nvpair_pending[resp.id] then
              local cb = state.nvpair_pending[resp.id]
              state.nvpair_pending[resp.id] = nil
              vim.schedule(function() cb(resp) end)
            end
          end
        end
      end
    end,
    on_stderr = function() end,
  })

  if job_id <= 0 then
    vim.notify("custom_ai.nvim: Failed to start nvpair broker", vim.log.levels.ERROR)
    return
  end

  state.nvpair_job_id = job_id
  state.nvpair_pending = state.nvpair_pending or {}
  state.nvpair_req_id = (state.nvpair_req_id or 0) + 1

  local req_id = state.nvpair_req_id
  state.nvpair_pending[req_id] = function(resp)
    vim.fn.jobstop(state.nvpair_job_id)
    state.nvpair_job_id = nil
    callback(resp)
  end

  local req = { jsonrpc = "2.0", id = req_id, method = method, params = params or {} }
  vim.fn.chansend(state.nvpair_job_id, vim.json.encode(req) .. "\n")
end

-- nvpair: Load model on a remote node
local function nvpair_load_model_remote(node, engine, model, callback)
  if not config.server.nvpair_enabled then
    vim.notify("custom_ai.nvim: nvpair not enabled in config", vim.log.levels.WARN)
    if callback then callback(false) end
    return
  end

  nvpair_rpc("engine:remote-pull-model", {
    node = node,
    engine = engine or "llamacpp",
    model = model,
  }, function(resp)
    if resp.error then
      vim.notify("custom_ai.nvim: nvpair load failed: " .. (resp.error.message or "unknown"), vim.log.levels.ERROR)
      if callback then callback(false) end
    else
      log_info("custom_ai.nvim: nvpair model loaded on " .. node)
      if callback then callback(true) end
    end
  end)
end

-- nvpair: Eject model from a remote node
local function nvpair_eject_model_remote(node, engine, model, callback)
  if not config.server.nvpair_enabled then
    vim.notify("custom_ai.nvim: nvpair not enabled in config", vim.log.levels.WARN)
    if callback then callback(false) end
    return
  end

  nvpair_rpc("engine:action", {
    engine = engine or "llamacpp",
    action = "unload_model",
    params = { model = model },
  }, function(resp)
    if resp.error then
      vim.notify("custom_ai.nvim: nvpair eject failed: " .. (resp.error.message or "unknown"), vim.log.levels.ERROR)
      if callback then callback(false) end
    else
      log_info("custom_ai.nvim: nvpair model ejected from " .. node)
      if callback then callback(true) end
    end
  end)
end

-- nvpair: Check remote engines on a node
local function nvpair_check_remote_engines(node, callback)
  if not config.server.nvpair_enabled then
    if callback then callback(nil) end
    return
  end

  nvpair_rpc("engine:remote-get-installed", { node = node }, function(resp)
    if resp.error then
      vim.notify("custom_ai.nvim: nvpair remote check failed: " .. (resp.error.message or "unknown"), vim.log.levels.ERROR)
      if callback then callback(nil) end
    else
      if callback then callback(resp.result) end
    end
  end)
end

-- Pick a configured model as "key: name" (same shape as switch_model choices)
local function nvpair_select_model(prompt, on_pick)
  local choices = {}
  for key, name in pairs(config.models or {}) do
    table.insert(choices, key .. ": " .. name)
  end
  table.sort(choices)
  vim.ui.select(choices, { prompt = prompt, format_item = function(item) return item end }, function(choice)
    if not choice then return end
    local model_key = choice:match("^([%w_]+):")
    on_pick(model_key, config.models[model_key] or choice)
  end)
end

-- Load a model on the remote nvpair node (user command / keymap)
function M.nvpair_load_model_remote()
  if not config.server.nvpair_enabled then
    vim.notify("custom_ai.nvim: nvpair not enabled. Set server.nvpair_enabled = true in config.", vim.log.levels.WARN)
    return
  end

  local node = config.server.nvpair_remote_node or "NatesPC"
  local engine = config.server.nvpair_remote_engine or "llamacpp"

  nvpair_select_model("Select model to load on " .. node .. " (" .. engine .. "):", function(_, model_id)
    vim.notify("custom_ai.nvim: Loading " .. model_id .. " on " .. node .. "...", vim.log.levels.INFO)
    nvpair_load_model_remote(node, engine, model_id, function(success)
      if success then
        vim.notify("custom_ai.nvim: Model loaded on " .. node, vim.log.levels.INFO)
      end
    end)
  end)
end

-- Eject a model from the remote nvpair node (user command / keymap)
function M.nvpair_eject_model_remote()
  if not config.server.nvpair_enabled then
    vim.notify("custom_ai.nvim: nvpair not enabled. Set server.nvpair_enabled = true in config.", vim.log.levels.WARN)
    return
  end

  local node = config.server.nvpair_remote_node or "NatesPC"
  local engine = config.server.nvpair_remote_engine or "llamacpp"

  nvpair_select_model("Select model to eject from " .. node .. " (" .. engine .. "):", function(_, model_id)
    vim.notify("custom_ai.nvim: Ejecting " .. model_id .. " from " .. node .. "...", vim.log.levels.INFO)
    nvpair_eject_model_remote(node, engine, model_id, function(success)
      if success then
        vim.notify("custom_ai.nvim: Model ejected from " .. node, vim.log.levels.INFO)
      end
    end)
  end)
end

-- Check remote engines on the nvpair node (user command / keymap)
function M.nvpair_check_remote_engines()
  if not config.server.nvpair_enabled then
    vim.notify("custom_ai.nvim: nvpair not enabled. Set server.nvpair_enabled = true in config.", vim.log.levels.WARN)
    return
  end

  local node = config.server.nvpair_remote_node or "NatesPC"
  vim.notify("custom_ai.nvim: Checking engines on " .. node .. "...", vim.log.levels.INFO)

  nvpair_check_remote_engines(node, function(result)
    if result and result.engines then
      local lines = { "=== Remote Engines on " .. node .. " ===" }
      for _, eng in ipairs(result.engines) do
        table.insert(lines, string.format("  %s: installed=%s running=%s healthy=%s port=%s",
          eng.engine, tostring(eng.installed), tostring(eng.running), tostring(eng.healthy), tostring(eng.port)))
      end
      vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO, { title = "nvpair Remote Engines" })
    else
      vim.notify("custom_ai.nvim: Failed to get remote engines", vim.log.levels.ERROR)
    end
  end)
end

-- Start llama.cpp server for a model key (no-op for PAIR-managed models)
local function start_server(model_key)
  local ep, ep_name = current_endpoint(model_key)
  local model_cfg = config.model_config and config.model_config[model_key]
  if endpoint.is_pair_endpoint(ep, ep_name, model_cfg) then
    log_info("custom_ai.nvim: Using PAIR endpoint (" .. endpoint.root_url(ep, config.server) .. "); skipping local server startup")
    return true
  end

  local script = config.scripts and config.scripts[model_key]
  if not script then
    vim.notify("custom_ai.nvim: No startup script for model: " .. tostring(model_key), vim.log.levels.ERROR)
    return false
  end

  kill_server()

  -- Ensure container is running before starting script (if using container)
  if not ensure_container_running() then
    return false
  end

  log_info("custom_ai.nvim: Starting server: " .. script)

  -- Run script (user's script handles container vs host)
  vim.fn.jobstart({ "bash", "-c", "cd ~ && " .. script }, {
    on_stdout = function(_, data)
      if data then
        for _, line in ipairs(data) do
          if line and line ~= "" then
            log_info("custom_ai.nvim: " .. line)
          end
        end
      end
    end,
    on_stderr = function(_, data)
      if data then
        for _, line in ipairs(data) do
          if line and line ~= "" then
            vim.notify("custom_ai.nvim: Server stderr: " .. line, vim.log.levels.WARN)
          end
        end
      end
    end,
    detach = false,
  })

  -- Verify server is up via API
  vim.defer_fn(function()
    local verify_url = models_url(model_key)
    vim.system({ "curl", "-s", verify_url }, { text = true }, function(result)
      vim.schedule(function()
        if result.code == 0 and result.stdout and result.stdout:match("models") then
          log_info("custom_ai.nvim: Server ready: " .. tostring(config.models[model_key]))
        else
          vim.notify("custom_ai.nvim: Server started but not responding yet", vim.log.levels.WARN)
        end
      end)
    end)
  end, 5000)  -- Increased wait time for model loading

  return true
end

-- Strip path, .gguf extension, and :quant suffix from a model id, returning the bare filename
local function parse_model_filename(model_id)
  return endpoint.parse_model_filename(model_id)
end

-- Query Ollama /api/ps for loaded models when endpoint is an Ollama proxy
local function fetch_ollama_loaded_set(ep)
  local url = endpoint.ollama_ps_url(ep, config.server)
  local res = vim.system({ "curl", "-s", "-m", "1", url }, { text = true }):wait()
  if res.code ~= 0 or not res.stdout or res.stdout == "" then
    return nil
  end
  local ok, ps_data = pcall(vim.json.decode, res.stdout)
  if not ok or type(ps_data) ~= "table" or type(ps_data.models) ~= "table" then
    return nil
  end
  local set = {}
  for _, m in ipairs(ps_data.models) do
    local name = m.model or m.name
    if type(name) == "string" and name ~= "" then
      set[name:lower()] = true
    end
  end
  return set
end

-- Detect running server across configured endpoints (active endpoint first) and identify active model
-- Synchronous: uses vim.system(...):wait() which blocks until curl completes
local function detect_running_model()
  local endpoints_to_check = endpoint.all_endpoints(config, state)
  local last_err = nil
  local fallback = nil

  local function commit_candidate(cand)
    if not cand.matched_key then
      state.dynamic_models[cand.selected_item.id] = {
        id = cand.selected_item.id,
        endpoint_name = cand.ep_name,
        meta = cand.selected_item,
      }
    end
    state.detected_model = cand.resolved_key
    state.detected_model_id = cand.selected_item.id
    state.detected_model_meta = cand.selected_item
    state.detected_load_state = cand.load_state
    state.current_endpoint_name = cand.ep_name
    return cand.resolved_key, cand.display, cand.selected_item.id, cand.ep_name, cand.load_state, cand.selected_item, cand.is_pair
  end

  for _, entry in ipairs(endpoints_to_check) do
    local ep_url = endpoint.models_url(entry.ep, config.server)
    local result = vim.system({ "curl", "-s", "-m", "2", ep_url }, { text = true }):wait()

    if result.code == 0 and result.stdout and result.stdout ~= "" then
      local ok, data = pcall(vim.json.decode, result.stdout)
      if ok and type(data) == "table" and type(data.data) == "table" and #data.data > 0 then
        local loaded_set = nil
        if entry.ep.type == "ollama" or entry.url:match(":11434$") then
          loaded_set = fetch_ollama_loaded_set(entry.ep)
        end

        local selected_item, matched_key, load_state, is_pair = endpoint.select_active_item(
          config, state, data, entry.name, entry.ep, loaded_set
        )

        if selected_item then
          local resolved_key = matched_key or selected_item.id
          local display = matched_key and model_display_name(matched_key) or selected_item.id
          local cand = {
            selected_item = selected_item,
            matched_key = matched_key,
            resolved_key = resolved_key,
            display = display,
            ep_name = entry.name,
            load_state = load_state,
            is_pair = is_pair,
          }

          if load_state == "loaded" or load_state == "loading" then
            return commit_candidate(cand)
          elseif not fallback then
            fallback = cand
          end
        end
      elseif ok and type(data) == "table" and data.error then
        last_err = tostring(data.error.message or data.error)
      else
        last_err = "JSON decode failed: " .. tostring(result.stdout:sub(1, 200))
      end
    else
      last_err = "curl failed (code=" .. tostring(result.code) .. ", stderr=" .. tostring((result.stderr or ""):sub(1, 200)) .. ")"
    end
  end

  if fallback then
    return commit_candidate(fallback)
  end

  if last_err then
    log_info("custom_ai.nvim: Model detection failed: " .. last_err)
  end

  state.detected_model = nil
  state.detected_model_id = nil
  state.detected_model_meta = nil
  state.detected_load_state = nil
  return nil, "no model running", nil
end

-- Asynchronously fetch the active model id (and metadata) from GET /v1/models
local function fetch_model_id(on_complete)
  local ep, ep_name = current_endpoint()
  local url = endpoint.models_url(ep, config.server)
  vim.system({ "curl", "-s", "-m", "2", url }, { text = true }, function(result)
    vim.schedule(function()
      local model_id = nil
      local selected_item = nil
      if result.code == 0 and result.stdout and result.stdout ~= "" then
        local ok, data = pcall(vim.json.decode, result.stdout)
        if ok and data and data.data and #data.data > 0 then
          selected_item = endpoint.select_active_item(config, state, data, ep_name, ep)
          model_id = selected_item and selected_item.id or nil
        end
      end
      on_complete(model_id, selected_item)
    end)
  end)
end

-- Detect vision capability from the model filename using config.vision_keywords.
-- Strips path, .gguf extension, and :quant suffix, then does a case-insensitive substring
-- match against each keyword (both lowered). Returns result via on_complete(vision_ok).
-- If model_id is not provided, fetches it asynchronously from /v1/models.
local function detect_vision_from_filename(model_id, on_complete)
  if not model_id or model_id == "" then
    fetch_model_id(function(fetched)
      detect_vision_from_filename(fetched, on_complete)
    end)
    return
  end

  local filename = parse_model_filename(model_id)
  if not filename or filename == "" then
    if on_complete then on_complete(false) end
    return
  end

  local filename_lower = filename:lower()
  for _, keyword in ipairs(config.vision_keywords or {}) do
    if filename_lower:find(keyword:lower(), 1, true) then
      if on_complete then on_complete(true) end
      return
    end
  end
  if on_complete then on_complete(false) end
end

-- Build a minimal vision probe payload with a dummy image_url content part
local function probe_request_payload(model_id)
  local dummy_image = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
  return vim.json.encode({
    model = model_id,
    messages = {
      { role = "user", content = { { type = "image_url", image_url = { url = dummy_image } } } },
    },
    stream = false,
    max_tokens = 1,
  })
end

-- Write JSON payload to a temp file, return the path or nil
local function write_temp_json(payload)
  local tmp_file = vim.fn.tempname() .. "_vision_probe.json"
  local f = io.open(tmp_file, "w")
  if not f then return nil end
  f:write(payload)
  f:close()
  return tmp_file
end

-- POST probe payload to the chat API asynchronously; invoke on_complete(vision_ok)
local function make_probe_request(payload, on_complete, target_url)
  local tmp_file = write_temp_json(payload)
  if not tmp_file then
    vim.schedule(function() on_complete(false) end)
    return
  end

  local url = target_url or api_url()
  local timeout_ms = config.vision_probe_timeout_ms or 5000

  vim.system(
    { "curl", "-s", "-X", "POST", url, "-H", "Content-Type: application/json", "-d", "@" .. tmp_file },
    { text = true, timeout = timeout_ms },
    function(result)
      vim.schedule(function()
        os.remove(tmp_file)

        local vision_ok = false
        if result.code == 0 and result.stdout and result.stdout ~= "" then
          local ok, data = pcall(vim.json.decode, result.stdout)
          if ok and data and not data.error and data.choices then
            vision_ok = true
          end
        end
        on_complete(vision_ok)
      end)
    end
  )
end

-- Probe vision capability via the API: sends a minimal chat request with a
-- dummy image_url content part. Runs asynchronously via vim.system callback.
-- Invokes on_complete(vision_ok) when the probe settles.
local function detect_vision_via_probe(model_id, on_complete, target_url)
  local payload = probe_request_payload(model_id)
  make_probe_request(payload, on_complete, target_url)
end

-- Detect vision capability:
--   1. PAIR /v1/models architecture.input_modalities metadata (if present)
--   2. Explicit per-model model_config[key].vision boolean (if set)
--   3. API probe (skipped on unloaded PAIR models to avoid unintended cold-load)
--   4. Filename keyword fallback
-- Sets state.detected_vision and invokes on_complete(vision_ok).
local function detect_vision_capability(model_id, on_complete, model_meta)
  local function use_fallback(quiet)
    if not quiet then
      vim.notify("custom_ai.nvim: Using filename fallback for vision detection", vim.log.levels.WARN)
    end
    detect_vision_from_filename(model_id, function(vision)
      state.detected_vision = vision
      if on_complete then on_complete(vision) end
    end)
  end

  if not model_id then
    state.detected_vision = false
    if on_complete then on_complete(false) end
    return
  end

  local meta = model_meta or (state.detected_model_id == model_id and state.detected_model_meta) or nil
  local meta_vision = endpoint.extract_vision_from_meta(meta)
  if meta_vision ~= nil then
    state.detected_vision = meta_vision
    if on_complete then on_complete(meta_vision) end
    return
  end

  local model_cfg = state.current_model_key and config.model_config and config.model_config[state.current_model_key]
  if model_cfg and type(model_cfg.vision) == "boolean" then
    state.detected_vision = model_cfg.vision
    if on_complete then on_complete(model_cfg.vision) end
    return
  end

  if config.vision_probe == false then
    return use_fallback(false)
  end

  -- Avoid triggering a cold model load on PAIR just for a vision probe
  local ep, ep_name = current_endpoint()
  if endpoint.is_pair_endpoint(ep, ep_name, model_cfg) and state.detected_load_state == "unloaded" then
    return use_fallback(true)
  end

  detect_vision_via_probe(model_id, function(vision_ok)
    if vision_ok then
      state.detected_vision = true
      if on_complete then on_complete(true) end
    else
      use_fallback(false)
    end
  end, api_url())
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

local function apply_detected_model(key, name, model_id, ep_name)
  state.current_model_key = key
  state.current_model_id = model_id
  state.current_endpoint_name = ep_name
  config.default_model = name
end

local function format_endpoint_list()
  local urls = {}
  for _, entry in ipairs(endpoint.all_endpoints(config, state)) do
    table.insert(urls, entry.url .. " (" .. entry.name .. ")")
  end
  if #urls == 0 then
    local srv = config.server or { host = "127.0.0.1", port = 9931 }
    return (srv.host or "127.0.0.1") .. ":" .. tostring(srv.port or 9931)
  end
  return table.concat(urls, ", ")
end

function M.check_server_on_startup()
  local function try_detect(attempt)
    local key, name, model_id, ep_name, load_state, item = detect_running_model()
    if key then
      apply_detected_model(key, name, model_id, ep_name)

      -- Detect vision capability (PAIR metadata / config / probe / filename fallback)
      detect_vision_capability(model_id, function(has_vision)
        state.detected_vision = has_vision
        log_info("custom_ai.nvim: Vision: " .. (has_vision and "enabled" or "disabled"))
      end, item)

      local status_info = load_state and (" [" .. load_state .. "]") or ""
      log_info("custom_ai.nvim: Server detected (" .. tostring(ep_name) .. "): " .. config.default_model .. status_info)
    else
      if attempt < 5 then
        log_info("custom_ai.nvim: Server not ready, retrying in 3s... (attempt " .. attempt .. "/5)")
        vim.defer_fn(function()
          try_detect(attempt + 1)
        end, 3000)
        return
      else
        config.default_model = "no model running"
        state.detected_vision = false
        local lines = {
          "=== AI Server Not Running ===",
          "No AI server detected on: " .. format_endpoint_list(),
        }
        if config.scripts and next(config.scripts) ~= nil then
          table.insert(lines, "")
          table.insert(lines, "Start a local script in a terminal (or start PAIR):")
          local script_keys = {}
          for skey in pairs(config.scripts) do
            table.insert(script_keys, skey)
          end
          table.sort(script_keys)
          for _, skey in ipairs(script_keys) do
            table.insert(lines, "  " .. config.scripts[skey] .. "  # " .. skey)
          end
        end
        table.insert(lines, "")
        table.insert(lines, "Vision: disabled")
        vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO, { title = "Local AI" })
      end
    end
  end

  try_detect(1)
end

function M.refresh_model()
  local key, name, model_id, ep_name, load_state, item = detect_running_model()
  if key then
    apply_detected_model(key, name, model_id, ep_name)

    -- Synchronously reflect authoritative metadata/config vision state if known
    local meta_vision = endpoint.extract_vision_from_meta(item)
    local model_cfg = config.model_config and config.model_config[key]
    if meta_vision ~= nil then
      state.detected_vision = meta_vision
    elseif model_cfg and type(model_cfg.vision) == "boolean" then
      state.detected_vision = model_cfg.vision
    end

    local status_info = load_state and (" [" .. load_state .. "]") or ""
    log_info("custom_ai.nvim: Detected model (" .. tostring(ep_name) .. "): " .. config.default_model .. status_info)
  else
    config.default_model = "no model running"
    state.detected_vision = false
    vim.notify("custom_ai.nvim: No AI server running on " .. format_endpoint_list(), vim.log.levels.WARN)
  end
  return config.default_model
end

-- Remote model management public API
function M.remote_status()
  return remote.get_all_status()
end

function M.remote_list_scripts()
  local remote_cfg = require("custom_ai.config.remote").get_defaults()
  local scripts = remote_cfg.scripts or {}
  local result = {}
  for k, v in pairs(scripts) do
    table.insert(result, { key = k, endpoint = v.endpoint, port = v.port, gpu_layers = v.gpu_layers })
  end
  return result
end

function M.remote_load_model(model)
  return remote.launch_model(model)
end

function M.remote_eject_model(target)
  return remote.eject_model(target)
end

function M.remote_eject_all(target)
  return remote.eject_all(target)
end

function M.remote_get_status(model_key)
  return remote.get_model_status(model_key)
end

function M.remote_get_all_status()
  return remote.get_all_status()
end

function M.remote_has_vision(model_key)
  return remote.has_vision(model_key)
end

function M.remote_has_reasoning(model_key)
  return remote.has_reasoning(model_key)
end

function M.remote_get_stream_url(model_key)
  return remote.get_stream_url(model_key)
end

function M.remote_is_loaded(model_key)
  return remote.is_loaded(model_key)
end

-- Force re-detection of running server (useful if auto-detection missed it)
function M.force_detect()
  log_info("custom_ai.nvim: Force-detecting server...")
  M.refresh_model()
end

-- Forward-declared so M.switch_model's deferred callback can reference it;
-- setup_keymaps is defined later in this chunk.
local setup_keymaps

local function update_chat_vision_and_keymaps(model_id, model_meta)
  detect_vision_capability(model_id, function(has_vision)
    state.detected_vision = has_vision
    log_info("custom_ai.nvim: Vision: " .. (has_vision and "enabled" or "disabled"))
    if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
      M.write_to_buf(state.buf, state.win, { "Vision: " .. (has_vision and "enabled" or "disabled") })
    end
    if state.buf and vim.api.nvim_buf_is_valid(state.buf) and state.win and vim.api.nvim_win_is_valid(state.win) then
      setup_keymaps(state.buf, state.win, state.messages, state.detected_vision)
    end
  end, model_meta)
end

-- Query PAIR endpoints briefly to annotate status and discover unconfigured cluster models
local function fetch_pair_inventories()
  local inventories = {}

  -- Fetch from PAIR endpoints
  for _, ep_entry in ipairs(endpoint.all_endpoints(config, state)) do
    if endpoint.is_pair_endpoint(ep_entry.ep, ep_entry.name) then
      local url = endpoint.models_url(ep_entry.ep, config.server)
      local res = vim.system({ "curl", "-s", "-m", "1", url }, { text = true }):wait()
      if res.code == 0 and res.stdout and res.stdout ~= "" then
        local ok, data = pcall(vim.json.decode, res.stdout)
        if ok and type(data) == "table" and type(data.data) == "table" then
          local loaded_set = nil
          if ep_entry.ep.type == "ollama" or ep_entry.url:match(":11434$") then
            loaded_set = fetch_ollama_loaded_set(ep_entry.ep)
          end
          local by_id = {}
          for _, item in ipairs(data.data) do
            if type(item) == "table" and type(item.id) == "string" and item.id ~= "" then
              local st_val = type(item.status) == "table" and item.status.value or nil
              if not st_val and loaded_set then
                st_val = loaded_set[item.id:lower()] and "loaded" or "unloaded"
              end
              by_id[item.id] = { item = item, status = st_val }
            end
          end
          inventories[ep_entry.name] = {
            items = data.data,
            by_id = by_id,
          }
        end
      end
    end
  end

  -- Poll nvpair for loaded models on remote node (if enabled)
  if config.server.nvpair_enabled then
    local node = config.server.nvpair_remote_node or "NatesPC"
    local engine = config.server.nvpair_remote_engine or "llamacpp"
    local broker_path = vim.fn.expand(nvpair_broker_path())
    local cluster_dir = vim.fn.expand(nvpair_cluster_dir())

    local job_id = vim.fn.jobstart({ broker_path, "--cluster-dir", cluster_dir }, {
      stdin = "pipe",
      stdout = "pipe",
      stderr = "null",
      cwd = vim.fn.fnamemodify(broker_path, ":h"),
      on_stdout = function(_, data)
        if not data then return end
        for _, line in ipairs(data) do
          if line and line ~= "" then
            local ok, resp = pcall(vim.json.decode, line)
            if ok and resp and resp.id and resp.result then
              -- Store nvpair loaded models in a special inventory entry
              if resp.result and resp.result.models then
                local nvpair_inv = {
                  items = resp.result.models,
                  by_id = {},
                }
                for _, model in ipairs(resp.result.models) do
                  if type(model) == "table" and type(model.id) == "string" and model.id ~= "" then
                    nvpair_inv.by_id[model.id] = { item = model, status = model.status or "loaded" }
                  end
                end
                inventories["nvpair:" .. node] = nvpair_inv
              end
            end
          end
        end
      end,
      on_stderr = function() end,
    })

    if job_id > 0 then
      -- Send nvpair RPC request synchronously (with short timeout)
      local req_id = 999
      local req = { jsonrpc = "2.0", id = req_id, method = "engine:remote-get-loaded", params = { node = node, engine = engine } }
      vim.fn.chansend(job_id, vim.json.encode(req) .. "\n")

      -- Wait briefly for response (max 2 seconds)
      vim.wait(2000, function()
        return vim.fn.jobwait({ job_id }, 0)[1] ~= -1
      end, 100)

      vim.fn.jobstop(job_id)
    end
  end

  return inventories
end

-- Fetch model inventories from remote endpoints (Windows, GPU boxes, etc.)
local function fetch_remote_inventories()
  local inventories = {}

  for _, ep_entry in ipairs(endpoint.all_endpoints(config, state)) do
    -- Skip local and PAIR endpoints (handled separately)
    if ep_entry.name ~= "local" and not endpoint.is_pair_endpoint(ep_entry.ep, ep_entry.name) then
      local url = endpoint.models_url(ep_entry.ep, config.server)
      local res = vim.system({ "curl", "-s", "-m", "3", url }, { text = true }):wait()
      if res.code == 0 and res.stdout and res.stdout ~= "" then
        local ok, data = pcall(vim.json.decode, res.stdout)
        if ok and type(data) == "table" and type(data.data) == "table" then
          local loaded_set = nil
          if ep_entry.ep.type == "ollama" or ep_entry.url:match(":11434$") then
            loaded_set = fetch_ollama_loaded_set(ep_entry.ep)
          end
          local by_id = {}
          for _, item in ipairs(data.data) do
            if type(item) == "table" and type(item.id) == "string" and item.id ~= "" then
              local st_val = type(item.status) == "table" and item.status.value or nil
              if not st_val and loaded_set then
                st_val = loaded_set[item.id:lower()] and "loaded" or "unloaded"
              end
              by_id[item.id] = { item = item, status = st_val }
            end
          end
          inventories[ep_entry.name] = {
            items = data.data,
            by_id = by_id,
          }
        end
      end
    end
  end

  return inventories
end

local function find_inventory_entry(inv, target_id)
  if not inv or not target_id then return nil end
  if inv.by_id[target_id] then
    return inv.by_id[target_id]
  end
  for id, info in pairs(inv.by_id) do
    if endpoint.models_equal(id, target_id) then
      return info
    end
  end
  return nil
end

function M.switch_model()
  local pair_inventories = fetch_pair_inventories()
  local remote_inventories = fetch_remote_inventories()
  local choices = {}
  local choice_map = {}

  local sorted_keys = {}
  for key in pairs(config.models or {}) do
    table.insert(sorted_keys, key)
  end
  table.sort(sorted_keys, function(a, b)
    local a_ep, a_ep_name = current_endpoint(a)
    local b_ep, b_ep_name = current_endpoint(b)
    local a_pair = endpoint.is_pair_endpoint(a_ep, a_ep_name, config.model_config and config.model_config[a])
    local b_pair = endpoint.is_pair_endpoint(b_ep, b_ep_name, config.model_config and config.model_config[b])
    local a_remote = not a_pair and a_ep_name ~= "local"
    local b_remote = not b_pair and b_ep_name ~= "local"
    -- Sort: local first, then remote, then PAIR
    if a_remote ~= b_remote then
      return b_remote -- remote after local, before pair
    end
    if a_pair ~= b_pair then
      return not a_pair -- local models first, then PAIR models
    end
    return a < b
  end)

  local seen_pair_ids = {}
  local seen_remote_ids = {}
  for _, key in ipairs(sorted_keys) do
    local name = config.models[key]
    local ep, ep_name = current_endpoint(key)
    local model_cfg = config.model_config and config.model_config[key]
    local is_pair = endpoint.is_pair_endpoint(ep, ep_name, model_cfg)
    local is_remote = not is_pair and ep_name ~= "local"
    local mid = current_model_id(key)
    local tag = ep_name or (is_pair and "pair" or "local")
    local inv_info = nil
    if is_pair then
      inv_info = find_inventory_entry(pair_inventories[ep_name], mid)
      if inv_info and inv_info.status then
        tag = tag .. " | " .. inv_info.status
      elseif is_pair and pair_inventories[ep_name] then
        tag = tag .. " | missing"
      end
      if type(mid) == "string" then
        seen_pair_ids[ep_name .. "\0" .. mid:lower()] = true
      end
    elseif is_remote then
      -- Remote model (Windows, GPU box, etc.)
      inv_info = find_inventory_entry(remote_inventories[ep_name], mid)
      if inv_info and inv_info.status then
        tag = tag .. " | " .. inv_info.status
      end
      if type(mid) == "string" then
        seen_remote_ids[ep_name .. "\0" .. mid:lower()] = true
      end
    end

    local marker = (state.current_model_key == key) and "* " or ""
    local label = string.format("%s%s [%s]: %s", marker, key, tag, name)
    table.insert(choices, label)
    choice_map[label] = {
      kind = "configured",
      key = key,
      ep_name = ep_name,
      is_pair = is_pair,
      is_remote = is_remote,
      model_id = mid,
      display = name,
      meta = inv_info and inv_info.item or nil,
      load_state = inv_info and inv_info.status or (is_pair and "available" or nil),
    }
  end

  -- Append any live PAIR cluster models not already configured in config.models
  local inv_names = {}
  for ep_name in pairs(pair_inventories) do
    table.insert(inv_names, ep_name)
  end
  table.sort(inv_names)
  for _, ep_name in ipairs(inv_names) do
    local inv = pair_inventories[ep_name]
    local items = {}
    for _, item in ipairs(inv.items) do
      if type(item) == "table" and type(item.id) == "string" and item.id ~= "" then
        table.insert(items, item)
      end
    end
    table.sort(items, function(a, b) return a.id < b.id end)
    for _, item in ipairs(items) do
      local matched = endpoint.match_config_key(config, item.id, ep_name)
      if not matched and not seen_pair_ids[ep_name .. "\0" .. item.id:lower()] then
        local info = find_inventory_entry(inv, item.id)
        local status_str = (info and info.status) or "available"
        local marker = (state.current_model_key == item.id and state.current_endpoint_name == ep_name) and "* " or ""
        local label = string.format("%s%s [%s | dynamic | %s]", marker, item.id, ep_name, status_str)
        table.insert(choices, label)
        choice_map[label] = {
          kind = "dynamic",
          key = item.id,
          ep_name = ep_name,
          is_pair = true,
          model_id = item.id,
          display = item.id,
          meta = item,
          load_state = status_str,
        }
      end
    end
  end

  -- Append any live remote cluster models not already configured
  for ep_name, inv in pairs(remote_inventories) do
    if ep_name == "local" then goto continue end
    local items = {}
    for _, item in ipairs(inv.items) do
      if type(item) == "table" and type(item.id) == "string" and item.id ~= "" then
        table.insert(items, item)
      end
    end
    table.sort(items, function(a, b) return a.id < b.id end)
    for _, item in ipairs(items) do
      local matched = endpoint.match_config_key(config, item.id, ep_name)
      if not matched and not seen_remote_ids[ep_name .. "\0" .. item.id:lower()] then
        local info = find_inventory_entry(inv, item.id)
        local status_str = (info and info.status) or "available"
        local marker = (state.current_model_key == item.id and state.current_endpoint_name == ep_name) and "* " or ""
        local label = string.format("%s%s [%s | dynamic | %s]", marker, item.id, ep_name, status_str)
        table.insert(choices, label)
        choice_map[label] = {
          kind = "dynamic",
          key = item.id,
          ep_name = ep_name,
          is_pair = false,
          is_remote = true,
          model_id = item.id,
          display = item.id,
          meta = item,
          load_state = status_str,
        }
      end
    end
    ::continue::
  end

  local stop_label = "Stop local server (free VRAM)"
  table.insert(choices, stop_label)
  choice_map[stop_label] = { kind = "stop_local" }

  vim.ui.select(choices, {
    prompt = "Select model (current: " .. tostring(config.default_model) .. "):",
  }, function(choice)
    if not choice then return end

    local entry = choice_map[choice]
    if not entry then
      vim.notify("custom_ai.nvim: Invalid selection", vim.log.levels.WARN)
      return
    end

    if entry.kind == "stop_local" then
      local prev_ep, prev_ep_name = current_endpoint()
      local prev_cfg = state.current_model_key and config.model_config and config.model_config[state.current_model_key]
      local is_pair_current = endpoint.is_pair_endpoint(prev_ep, prev_ep_name, prev_cfg)
      local is_remote_current = not is_pair_current and state.current_endpoint_name and state.current_endpoint_name ~= "local"
      local was_local = not is_pair_current and not is_remote_current
      local current_model_id = state.current_model_id

      kill_server()

      -- If we were using a PAIR/nvpair model, also eject it from the remote node to free VRAM
      if is_pair_current and current_model_id and config.server.nvpair_enabled then
        local node = config.server.nvpair_remote_node or "NatesPC"
        local engine = config.server.nvpair_remote_engine or "llamacpp"
        vim.notify("custom_ai.nvim: Unloading " .. current_model_id .. " from " .. node .. "...", vim.log.levels.INFO)
        nvpair_eject_model_remote(node, engine, current_model_id, function(success)
          if success then
            vim.notify("custom_ai.nvim: Model unloaded from " .. node, vim.log.levels.INFO)
          else
            vim.notify("custom_ai.nvim: Failed to unload model from " .. node, vim.log.levels.WARN)
          end
        end)
      end

      -- If we were using a remote model, eject it from the remote node
      if is_remote_current and current_model_id then
        local endpoint_name = state.current_endpoint_name
        vim.notify("custom_ai.nvim: Ejecting model " .. current_model_id .. " on " .. endpoint_name .. "...", vim.log.levels.INFO)
        remote.eject_model(current_model_id)
      end

      if was_local then
        state.detected_model = nil
        state.detected_model_id = nil
        state.detected_model_meta = nil
        state.detected_load_state = nil
        state.detected_vision = false
        config.default_model = "no model running"
      end
      log_info("custom_ai.nvim: Local server stopped")
      if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
        M.write_to_buf(state.buf, state.win, {
          "\n======================",
          "=== Local Server Stopped ===",
          is_pair_current and ("Unloaded PAIR model: " .. (current_model_id or "unknown")) or
            (is_remote_current and ("Unloaded remote model: " .. (current_model_id or "unknown"))) or
            "Local server stopped",
          "======================",
        })
      end
      return
    end

    local old_model = config.default_model
    local prev_ep, prev_ep_name = current_endpoint()
    local prev_cfg = state.current_model_key and config.model_config and config.model_config[state.current_model_key]
    local was_local = state.detected_model ~= nil and not endpoint.is_pair_endpoint(prev_ep, prev_ep_name, prev_cfg)

    if entry.kind == "dynamic" then
      state.dynamic_models[entry.model_id] = {
        id = entry.model_id,
        endpoint_name = entry.ep_name,
        meta = entry.meta,
      }
    end

    state.current_model_key = entry.key
    state.current_model_id = entry.model_id
    state.current_endpoint_name = entry.ep_name
    state.detected_model = entry.key
    state.detected_model_id = entry.model_id
    state.detected_model_meta = entry.meta
    state.detected_load_state = entry.load_state or (entry.is_pair and "available" or "loading")
    config.default_model = entry.display

    if entry.is_pair then
      if was_local then
        kill_server()
      end
      start_server(entry.key) -- logs PAIR usage and skips local startup script

      log_info("custom_ai.nvim: Model switched to PAIR: " .. config.default_model .. " (" .. tostring(entry.model_id) .. ")")

      if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
        M.write_to_buf(state.buf, state.win, {
          "\n======================",
          "=== Model Changed (PAIR) ===",
          "Old: " .. tostring(old_model),
          "New: " .. tostring(config.default_model),
          "Model ID: " .. tostring(entry.model_id),
          "Server: " .. api_url(entry.key),
          "======================",
        })
      end

      -- Synchronously apply known metadata/config vision state so UI updates immediately
      local model_cfg = config.model_config and config.model_config[entry.key]
      local immediate_vision = endpoint.extract_vision_from_meta(entry.meta)
      if immediate_vision == nil and model_cfg and type(model_cfg.vision) == "boolean" then
        immediate_vision = model_cfg.vision
      end
      if immediate_vision ~= nil then
        state.detected_vision = immediate_vision
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) and state.win and vim.api.nvim_win_is_valid(state.win) then
          setup_keymaps(state.buf, state.win, state.messages, state.detected_vision)
        end
      end

      -- Asynchronously verify availability and metadata against PAIR /v1/models
      local verify_url = models_url(entry.key)
      local expected_key = entry.key
      local expected_id = entry.model_id
      vim.system({ "curl", "-s", "-m", "2", verify_url }, { text = true }, function(result)
        vim.schedule(function()
          if state.current_model_key ~= expected_key then
            return
          end

          local found_item = entry.meta
          if result.code == 0 and result.stdout and result.stdout ~= "" then
            local ok, data = pcall(vim.json.decode, result.stdout)
            if ok and type(data) == "table" and type(data.data) == "table" then
              local matched_item = nil
              for _, item in ipairs(data.data) do
                if type(item) == "table" and endpoint.models_equal(item.id, expected_id) then
                  matched_item = item
                  break
                end
              end
              if matched_item then
                found_item = matched_item
                state.detected_model_meta = matched_item
                state.detected_load_state = (type(matched_item.status) == "table" and matched_item.status.value) or "available"
              else
                vim.notify(
                  "custom_ai.nvim: Model '" .. tostring(expected_id) .. "' not listed on PAIR endpoint " .. verify_url,
                  vim.log.levels.WARN
                )
              end
            end
          else
            log_info("custom_ai.nvim: PAIR verification skipped (endpoint unreachable): " .. verify_url)
          end

          update_chat_vision_and_keymaps(expected_id, found_item)
        end)
      end)
    elseif entry.is_remote then
      -- Remote model (Windows, GPU box, etc.)
      if was_local then
        kill_server()
      elseif was_pair then
        -- Eject PAIR model
        local current_model_id = state.current_model_id
        if current_model_id and config.server.nvpair_enabled then
          local node = config.server.nvpair_remote_node or "NatesPC"
          local engine = config.server.nvpair_remote_engine or "llamacpp"
          vim.notify("custom_ai.nvim: Unloading " .. current_model_id .. " from " .. node .. "...", vim.log.levels.INFO)
          nvpair_eject_model_remote(node, engine, current_model_id, function(success)
            if success then
              vim.notify("custom_ai.nvim: Model unloaded from " .. node, vim.log.levels.INFO)
            else
              vim.notify("custom_ai.nvim: Failed to unload model from " .. node, vim.log.levels.WARN)
            end
          end)
        end
      elseif not was_local and state.current_endpoint_name ~= entry.ep_name then
        -- Switching from one remote endpoint to another
        remote.eject_model(state.current_model_id)
      end

      log_info("custom_ai.nvim: Switching to remote model: " .. config.default_model .. " on " .. entry.ep_name)
      remote.launch_model(entry.key)

      log_info("custom_ai.nvim: Model switched to remote: " .. config.default_model .. " (" .. tostring(entry.model_id) .. ")")

      if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
        M.write_to_buf(state.buf, state.win, {
          "\n======================",
          "=== Model Changed (Remote) ===",
          "Old: " .. tostring(old_model),
          "New: " .. tostring(config.default_model),
          "Model ID: " .. tostring(entry.model_id),
          "Server: " .. api_url(entry.key),
          "======================",
        })
      end

      -- Synchronously apply known metadata/config vision state so UI updates immediately
      local model_cfg = config.model_config and config.model_config[entry.key]
      local immediate_vision = endpoint.extract_vision_from_meta(entry.meta)
      if immediate_vision == nil and model_cfg and type(model_cfg.vision) == "boolean" then
        immediate_vision = model_cfg.vision
      end
      if immediate_vision ~= nil then
        state.detected_vision = immediate_vision
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) and state.win and vim.api.nvim_win_is_valid(state.win) then
          setup_keymaps(state.buf, state.win, state.messages, state.detected_vision)
        end
      end

      -- Asynchronously verify availability and metadata against remote /v1/models
      local verify_url = models_url(entry.key)
      local expected_key = entry.key
      local expected_id = entry.model_id
      vim.system({ "curl", "-s", "-m", "2", verify_url }, { text = true }, function(result)
        vim.schedule(function()
          if state.current_model_key ~= expected_key then
            return
          end

          local found_item = entry.meta
          if result.code == 0 and result.stdout and result.stdout ~= "" then
            local ok, data = pcall(vim.json.decode, result.stdout)
            if ok and type(data) == "table" and type(data.data) == "table" then
              local matched_item = nil
              for _, item in ipairs(data.data) do
                if type(item) == "table" and endpoint.models_equal(item.id, expected_id) then
                  matched_item = item
                  break
                end
              end
              if matched_item then
                found_item = matched_item
                state.detected_model_meta = matched_item
                state.detected_load_state = (type(matched_item.status) == "table" and matched_item.status.value) or "available"
              else
                vim.notify(
                  "custom_ai.nvim: Model '" .. tostring(expected_id) .. "' not listed on remote endpoint " .. verify_url,
                  vim.log.levels.WARN
                )
              end
            end
          else
            log_info("custom_ai.nvim: Remote verification skipped (endpoint unreachable): " .. verify_url)
          end

          update_chat_vision_and_keymaps(expected_id, found_item)
        end)
      end)
    else
      log_info("custom_ai.nvim: Switching model... restarting local server")
      start_server(entry.key)

      log_info("custom_ai.nvim: Model switched to: " .. tostring(config.default_model))

      if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
        M.write_to_buf(state.buf, state.win, {
          "\n======================",
          "=== Model Changed ===",
          "Old: " .. tostring(old_model),
          "New: " .. tostring(config.default_model),
          "Server restarting...",
          "======================",
        })
      end

      local expected_key = entry.key
      -- Re-detect vision capability once the new local server is up
      -- Wait longer for server to fully start (llama.cpp can take 8-10s for large models)
      vim.defer_fn(function()
        if state.current_model_key ~= expected_key then return end
        log_info("custom_ai.nvim: Checking server status...")
        local fresh_key, fresh_name, fresh_model_id, _, _, fresh_item = detect_running_model()
        if fresh_key then
          state.detected_model = fresh_key
          log_info("custom_ai.nvim: Detected: " .. fresh_name)
          update_chat_vision_and_keymaps(fresh_model_id, fresh_item)
        else
          log_info("custom_ai.nvim: Server not ready, retrying in 5s...")
          vim.defer_fn(function()
            if state.current_model_key ~= expected_key then return end
            local retry_key, retry_name, retry_model_id, _, _, retry_item = detect_running_model()
            if retry_key then
              state.detected_model = retry_key
              log_info("custom_ai.nvim: Retry detected: " .. retry_name)
            else
              log_info("custom_ai.nvim: Server still not responding")
              retry_model_id = nil
              retry_item = nil
            end
            update_chat_vision_and_keymaps(retry_model_id, retry_item)
          end, 5000)
        end
      end, 8000)
    end
  end)
end

function M.show_scripts()
  local lines = { "=== Startup Scripts (run in terminal first) ===" }
  for key, script in pairs(config.scripts or {}) do
    table.insert(lines, key .. ": " .. script)
  end
  table.insert(lines, "")
  table.insert(lines, "Run ONE before using local AI (PAIR models load on demand):")
  if config.scripts and config.scripts.allrounder then
    table.insert(lines, "  cd ~ && " .. config.scripts.allrounder)
  end
  log_info(table.concat(lines, "\n"))
end

local function write_request_temp_file(model_id, messages, temperature, max_tokens, top_p)
  local json = vim.json.encode({
    model = model_id,
    messages = messages,
    stream = false,
    temperature = temperature,
    max_tokens = max_tokens,
    top_p = top_p,
  })
  local tmp_file = vim.fn.tempname() .. "_ai_payload.json"
  local f = io.open(tmp_file, "w")
  if not f then
    return nil
  end
  f:write(json)
  f:close()
  return tmp_file
end

local function dispatch_next_queued()
  if #state.queue == 0 then return end
  local next_item = table.remove(state.queue, 1)
  local next_key = next_item.model_key or state.current_model_key
  local next_model_id = current_model_id(next_key)
  local next_cfg = (next_key and config.model_config and config.model_config[next_key]) or {}
  local temperature = next_cfg.temperature or config.temperature
  local max_tokens = next_cfg.max_tokens or config.max_tokens
  local top_p = next_cfg.top_p or config.top_p

  local next_tmp = write_request_temp_file(next_model_id, next_item.conversation_history, temperature, max_tokens, top_p)
  if next_tmp then
    next_item.model_key = next_key
    next_item.tmp_file = next_tmp
    M._send_with_file(next_item, next_tmp)
  else
    vim.notify("custom_ai.nvim: Cannot write temp file for queued AI request", vim.log.levels.ERROR)
  end
end

-- Send a request to llama.cpp / PAIR with full conversation history (non-blocking async, queued)
-- prompt can be a string (text only) or a table of content parts (for vision: text + image_url)
function M.send_prompt(prompt, callback, conversation_history)
  log_info("custom_ai.nvim: AI thinking...")

  local history = conversation_history or state.messages

  local user_content
  if type(prompt) == "table" then
    user_content = prompt
  else
    user_content = { { type = "text", text = prompt } }
  end

  table.insert(history, { role = "user", content = user_content })

  local model_key = state.current_model_key
  local model_id = current_model_id(model_key)
  local target_url = api_url(model_key)

  if state.sending then
    table.insert(state.queue, {
      prompt = prompt,
      callback = callback,
      conversation_history = history,
      model_key = model_key,
    })
    return
  end

  local model_cfg = (model_key and config.model_config and config.model_config[model_key]) or {}
  local temperature = model_cfg.temperature or config.temperature
  local max_tokens = model_cfg.max_tokens or config.max_tokens
  local top_p = model_cfg.top_p or config.top_p

  -- Write JSON to a temp file to avoid E2BIG: argument list too long
  -- (base64-encoded images can make the payload very large)
  local tmp_file = write_request_temp_file(model_id, history, temperature, max_tokens, top_p)
  if not tmp_file then
    vim.notify("custom_ai.nvim: Cannot write temp file for AI request", vim.log.levels.ERROR)
    return
  end

  state.sending = true

  vim.system(
    { "curl", "-s", "-X", "POST", target_url, "-H", "Content-Type: application/json", "-d", "@" .. tmp_file },
    { text = true },
    function(result)
      vim.schedule(function()
        state.sending = false
        os.remove(tmp_file)

        local response = nil
        if result.code ~= 0 then
          vim.notify("custom_ai.nvim: AI request failed (curl error): " .. (result.stderr or "unknown"), vim.log.levels.ERROR)
        elseif result.stdout == "" or result.stdout:match("^%s*$") then
          vim.notify("custom_ai.nvim: AI request failed: empty response from server. Is the AI server running at " .. target_url .. "?", vim.log.levels.ERROR)
        else
          local ok, data = pcall(vim.json.decode, result.stdout)
          if not ok then
            vim.notify("custom_ai.nvim: AI response parse error: " .. result.stdout:sub(1, 200), vim.log.levels.ERROR)
          elseif data.error then
            vim.notify("custom_ai.nvim: AI server error: " .. (data.error.message or data.error), vim.log.levels.ERROR)
          else
            response = data.choices and data.choices[1] and data.choices[1].message and data.choices[1].message.content
            if response then
              table.insert(history, { role = "assistant", content = response })
              callback(response)
            else
              vim.notify("custom_ai.nvim: AI returned empty response: " .. vim.inspect(data):sub(1, 200), vim.log.levels.WARN)
            end
          end
        end

        dispatch_next_queued()
      end)
    end
  )
end

function M._send_with_file(queue_item, tmp_file)
  state.sending = true
  local model_key = queue_item.model_key or state.current_model_key
  local target_url = api_url(model_key)

  vim.system(
    { "curl", "-s", "-X", "POST", target_url, "-H", "Content-Type: application/json", "-d", "@" .. tmp_file },
    { text = true },
    function(result)
      vim.schedule(function()
        state.sending = false
        os.remove(tmp_file)

        local response = nil
        if result.code ~= 0 then
          vim.notify("custom_ai.nvim: AI request failed (curl error): " .. (result.stderr or "unknown"), vim.log.levels.ERROR)
        elseif result.stdout == "" or result.stdout:match("^%s*$") then
          vim.notify("custom_ai.nvim: AI request failed: empty response from server (" .. target_url .. ").", vim.log.levels.ERROR)
        else
          local ok, data = pcall(vim.json.decode, result.stdout)
          if not ok then
            vim.notify("custom_ai.nvim: AI response parse error: " .. result.stdout:sub(1, 200), vim.log.levels.ERROR)
          elseif data.error then
            vim.notify("custom_ai.nvim: AI server error: " .. (data.error.message or data.error), vim.log.levels.ERROR)
          else
            response = data.choices and data.choices[1] and data.choices[1].message and data.choices[1].message.content
            if response then
              table.insert(queue_item.conversation_history, { role = "assistant", content = response })
              queue_item.callback(response)
            else
              vim.notify("custom_ai.nvim: AI returned empty response: " .. vim.inspect(data):sub(1, 200), vim.log.levels.WARN)
            end
          end
        end

        dispatch_next_queued()
      end)
    end
  )
end

function M.split_lines(response)
  local lines = {}
  for line in response:gmatch("([^\n]*)\n?") do
    if line ~= "" or #lines > 0 then
      table.insert(lines, line)
    end
  end
  if #lines == 0 then table.insert(lines, response) end
  return lines
end

function M.write_to_buf(buf, win, text_lines)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then return end

  local has_win = win and vim.api.nvim_win_is_valid(win)
  local was_readonly = vim.api.nvim_get_option_value("readonly", { buf = buf })

  if was_readonly then
    vim.api.nvim_set_option_value("readonly", false, { buf = buf })
  end
  vim.api.nvim_set_option_value("modifiable", true, { buf = buf })

  local all_lines = {}
  for _, line in ipairs(text_lines) do
    for sub_line in line:gmatch("([^\n]*)\n?") do
      if sub_line ~= "" or #all_lines > 0 then
        table.insert(all_lines, sub_line)
      end
    end
  end
  if #all_lines == 0 then table.insert(all_lines, "") end
  vim.api.nvim_buf_set_lines(buf, -1, -1, false, all_lines)

  if has_win then
    vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
  end

  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
  if was_readonly then
    vim.api.nvim_set_option_value("readonly", true, { buf = buf })
  end
end

-- ---------------------------------------------------------------------------
-- Keymaps
-- ---------------------------------------------------------------------------

local function chat_header_lines(km, detected_vision, include_status)
  local _, ep_name = current_endpoint()
  local mid = current_model_id()
  local model_str = tostring(config.default_model)
  if mid and mid ~= "" and mid ~= config.default_model then
    model_str = model_str .. " [" .. mid .. "]"
  end
  if include_status and state.detected_model then
    local st_label = state.detected_load_state or "detected"
    model_str = model_str .. " (" .. st_label .. ")"
  end
  local header_label = ep_name and ("=== AI Chat (" .. ep_name .. ") ===") or "=== AI Chat (llama.cpp) ==="
  return {
    header_label,
    "Server: " .. api_url(),
    "Model: " .. model_str,
    "Vision: " .. (detected_vision and "enabled" or "disabled"),
    "Press '" .. km.send_msg .. "' to send a message",
    "Press '" .. (km.vision_msg or "<leader>av") .. "' to send a message + image (vision)",
    "Press '" .. km.edit_code .. "' to edit code in place",
    "Press '" .. km.ask_file .. "' to ask about this file",
    "Press '" .. km.new_chat .. "' to start a NEW chat",
    "Press '" .. km.toggle_chat .. "' to toggle hide/show",
    "",
  }
end

setup_keymaps = function(buf, win, messages, detected_vision)
  local km = config.keymaps
  local is_global = config.global_keymaps

  -- Helper to set keymap with correct scope
  local function set_keymap(mode, lhs, rhs, opts)
    local keymap_opts = opts or {}
    if not is_global then
      keymap_opts.buffer = buf
    end
    vim.keymap.set(mode, lhs, rhs, keymap_opts)
  end

  -- Send message (text only) - chat-context dependent
  set_keymap("n", km.send_msg, function()
    vim.ui.input({ prompt = "You: " }, function(user_input)
      if not user_input or user_input == "" then return end

      M.write_to_buf(buf, win, { "", "You: " .. user_input, "AI: ..." })

      M.send_prompt(user_input, function(response)
        if not buf or not vim.api.nvim_buf_is_valid(buf) then return end
        M.write_to_buf(buf, win, { "AI: " .. response, "" })
        log_info("custom_ai.nvim: AI responded!")
      end, messages)
    end)
  end)

  -- Send message with image (for vision models like LLaVA-NeXT)
  -- Bound only when the running model supports vision; otherwise shows a warning
  if detected_vision then
    set_keymap("n", km.vision_msg, function()
      vim.ui.input({ prompt = "You: " }, function(user_input)
        if not user_input or user_input == "" then return end

        vim.ui.input({ prompt = "Image path: " }, function(img_path)
          if not img_path or img_path == "" then
            vim.notify("custom_ai.nvim: No image path given — sending text only", vim.log.levels.WARN)
            M.send_prompt(user_input, function(response)
              if not buf or not vim.api.nvim_buf_is_valid(buf) then return end
              M.write_to_buf(buf, win, { "", "You: " .. user_input .. " [no image]", "AI: ..." })
              M.write_to_buf(buf, win, { "AI: " .. response, "" })
              log_info("custom_ai.nvim: AI responded!")
            end, messages)
            return
          end

          local data_url = image_to_data_url(img_path)
          if not data_url then return end

          local content_parts = {
            { type = "text", text = user_input },
            { type = "image_url", image_url = { url = data_url } },
          }

          M.write_to_buf(buf, win, {
            "", "You: " .. user_input,
            "  [image: " .. img_path .. "]",
            "AI: ...",
          })

          M.send_prompt(content_parts, function(response)
            if not buf or not vim.api.nvim_buf_is_valid(buf) then return end
            M.write_to_buf(buf, win, { "AI: " .. response, "" })
            log_info("custom_ai.nvim: AI responded!")
          end, messages)
        end)
      end)
    end)
  else
    set_keymap("n", km.vision_msg, function()
      vim.notify("Vision not supported by current model. Switch to a vision-capable model (e.g., LLaVA) to use image upload.", vim.log.levels.WARN)
    end)
  end

  -- When global_keymaps=false, these need to be buffer-local in chat window
  if not is_global then
    -- New chat
    set_keymap("n", km.new_chat, function()
      if win and vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_close, win, true)
      end
      if buf and vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end

      local new_buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_name(new_buf, "AI Chat")
      local detected_vision = state.detected_vision
      vim.api.nvim_buf_set_lines(new_buf, 0, -1, false, chat_header_lines(km, detected_vision, true))

      local new_win = vim.api.nvim_open_win(new_buf, true, {
        relative = "editor",
        width = math.floor(vim.o.columns * 0.4),
        height = math.floor(vim.o.lines * 0.8),
        row = math.floor(vim.o.lines * 0.1),
        col = math.floor(vim.o.columns * 0.55),
        style = "minimal",
        border = "rounded",
      })

      state.messages = {}
      setup_keymaps(new_buf, new_win, state.messages, detected_vision)

      vim.api.nvim_set_option_value("modifiable", false, { buf = new_buf })
      vim.api.nvim_set_option_value("readonly", true, { buf = new_buf })

      state.buf = new_buf
      state.win = new_win
    end)

    -- Toggle hide/show
    set_keymap("n", km.toggle_chat, function()
      if win and vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_close, win, true)
      end
      if state.win == win then
        state.win = nil
      end
    end)

    -- Run tests (buffer-local when global_keymaps=false)
    set_keymap("n", km.run_tests, function()
      M.run_tests()
    end)

    -- Edit code in place
    set_keymap("n", km.edit_code, function()
      M.edit_code()
    end)

    -- Edit highlighted/visual selection with AI
    set_keymap("n", km.edit_sel, function()
      M.edit_selection()
    end)

    -- Show startup scripts
    set_keymap("n", km.show_scripts, function()
      M.show_scripts()
    end)
  end
end

-- ---------------------------------------------------------------------------
-- Chat window
-- ---------------------------------------------------------------------------

-- New chat (clear history)
function M.new_chat()
  if state.win and vim.api.nvim_win_is_valid(state.win) then
    pcall(vim.api.nvim_win_close, state.win, true)
  end
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    pcall(vim.api.nvim_buf_delete, state.buf, { force = true })
  end

  local new_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(new_buf, "AI Chat")
  local detected_vision = state.detected_vision
  vim.api.nvim_buf_set_lines(new_buf, 0, -1, false, chat_header_lines(config.keymaps, detected_vision, true))

  local new_win = vim.api.nvim_open_win(new_buf, true, {
    relative = "editor",
    width = math.floor(vim.o.columns * 0.4),
    height = math.floor(vim.o.lines * 0.8),
    row = math.floor(vim.o.lines * 0.1),
    col = math.floor(vim.o.columns * 0.55),
    style = "minimal",
    border = "rounded",
  })

  state.messages = {}
  setup_keymaps(new_buf, new_win, state.messages, state.detected_vision)

  vim.api.nvim_set_option_value("modifiable", false, { buf = new_buf })
  vim.api.nvim_set_option_value("readonly", true, { buf = new_buf })

  state.buf = new_buf
  state.win = new_win
end

function M.chat()
  M.refresh_model()

  -- Re-detect vision capability for the current model (SF-2a)
  detect_vision_capability(current_model_id(), function(has_vision)
    state.detected_vision = has_vision
    -- Rebind keymaps for open chat window with updated vision state
    if state.buf and vim.api.nvim_buf_is_valid(state.buf) and state.win and vim.api.nvim_win_is_valid(state.win) then
      setup_keymaps(state.buf, state.win, state.messages, has_vision)
    end
  end, state.detected_model_meta)

  if state.win and vim.api.nvim_win_is_valid(state.win) then
    if vim.api.nvim_get_current_win() == state.win then
      pcall(vim.api.nvim_win_close, state.win, true)
      state.win = nil
      return
    end
    vim.api.nvim_set_current_win(state.win)
    return
  end

  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    state.win = vim.api.nvim_open_win(state.buf, true, {
      relative = "editor",
      width = math.floor(vim.o.columns * 0.4),
      height = math.floor(vim.o.lines * 0.8),
      row = math.floor(vim.o.lines * 0.1),
      col = math.floor(vim.o.columns * 0.55),
      style = "minimal",
      border = "rounded",
    })
    local detected_vision = state.detected_vision
    setup_keymaps(state.buf, state.win, state.messages, detected_vision)
    return
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, "AI Chat")
  local detected_vision = state.detected_vision
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, chat_header_lines(config.keymaps, detected_vision, true))

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = math.floor(vim.o.columns * 0.4),
    height = math.floor(vim.o.lines * 0.8),
    row = math.floor(vim.o.lines * 0.1),
    col = math.floor(vim.o.columns * 0.55),
    style = "minimal",
    border = "rounded",
  })

  if not win or not vim.api.nvim_win_is_valid(win) then
    vim.notify("custom_ai.nvim: Failed to create chat window", vim.log.levels.ERROR)
    return
  end

  state.messages = {}
  setup_keymaps(buf, win, state.messages, state.detected_vision)

  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
  vim.api.nvim_set_option_value("readonly", true, { buf = buf })

  state.buf = buf
  state.win = win
end

local function open_chat()
  if not state.win or not vim.api.nvim_win_is_valid(state.win) then
    M.chat()
  end
  if not state.win or not vim.api.nvim_win_is_valid(state.win) then
    vim.notify("custom_ai.nvim: Could not open chat window", vim.log.levels.ERROR)
    return false
  end
  return true
end

-- ---------------------------------------------------------------------------
-- Features
-- ---------------------------------------------------------------------------

function M.get_file_content()
  local buf = vim.api.nvim_get_current_buf()
  local file_path = vim.api.nvim_buf_get_name(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local content = table.concat(lines, "\n")
  return file_path, content
end

function M.show_response(response, title)
  local lines = M.split_lines(response)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

  local height = math.floor(vim.o.lines * 0.3)
  local width = vim.o.columns
  local row = math.max(0, vim.o.lines - height - 1)

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = 0,
    style = "minimal",
    border = "rounded",
  })

  vim.api.nvim_buf_set_name(buf, "AI Response - " .. title)
  vim.keymap.set("n", "q", function()
    vim.api.nvim_win_close(win, true)
  end, { buffer = buf })
end

function M.ask()
  local buf = vim.api.nvim_get_current_buf()
  local file_path = vim.api.nvim_buf_get_name(buf)
  local file_content = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")

  if not open_chat() then return end

  vim.ui.input({ prompt = "Ask AI: " }, function(input)
    if not input or input == "" then return end

    local full_prompt = "File: " .. file_path .. "\n\nFile content:\n" .. file_content .. "\n\nUser question: " .. input

    vim.notify("custom_ai.nvim: Asking AI...", vim.log.levels.INFO)

    M.send_prompt(full_prompt, function(response)
      if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then return end
      M.write_to_buf(state.buf, state.win, {
        "\n======================",
        "=== Ask AI ===",
        "Q: " .. input,
        "A: " .. response,
        "======================",
      })
      log_info("custom_ai.nvim: AI responded!")
    end, state.messages)
  end)
end

function M.ask_file()
  local buf = vim.api.nvim_get_current_buf()
  local file_path = vim.api.nvim_buf_get_name(buf)

  if not file_path or file_path == "" then
    vim.notify("custom_ai.nvim: no file is open rn", vim.log.levels.WARN)
    return
  end

  local display_name = vim.fn.fnamemodify(file_path, ":t")
  local file_content = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")

  if not open_chat() then return end

  vim.ui.input({ prompt = "Ask about " .. display_name .. ": " }, function(input)
    if not input or input == "" then return end

    local full_prompt = "File: " .. file_path .. "\n\nFile content:\n" .. file_content .. "\n\nUser question: " .. input

    vim.notify("custom_ai.nvim: Asking AI...", vim.log.levels.INFO)

    M.send_prompt(full_prompt, function(response)
      if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then return end
      M.write_to_buf(state.buf, state.win, {
        "\n======================",
        "=== Ask File ===",
        "File: " .. display_name,
        "Q: " .. input,
        "A: " .. response,
        "======================",
      })
      log_info("custom_ai.nvim: AI responded!")
    end, state.messages)
  end)
end

local function truncate_test_output(output)
  local lines = {}
  for line in output:gmatch("([^\n]*)\n?") do
    table.insert(lines, line)
  end

  local key_lines = {}
  local in_failure_block = false
  local failure_block_count = 0

  for _, line in ipairs(lines) do
    local lower = line:lower()

    if line:match("^Tests run:") or line:match("^BUILD ") or line:match("^%[INFO%] BUILD")
       or line:match("^%[ERROR%]") or line:match("FAILURE") or line:match("ERROR")
       or line:match("Failed tests:") or line:match("tests? failed") or line:match("tests? passed")
       or line:match("^%[WARNING%]") then
      table.insert(key_lines, line)
    end

    if lower:match("failed") or lower:match("error") or lower:match("assertionerror")
       or lower:match("expect") or lower:match("but was") then
      if not in_failure_block then
        in_failure_block = true
        failure_block_count = 0
        table.insert(key_lines, "")
        table.insert(key_lines, "--- FAILURE DETAILS ---")
      end
      if failure_block_count < 30 then
        table.insert(key_lines, line)
        failure_block_count = failure_block_count + 1
      end
    end

    if in_failure_block and not lower:match("failed") and not lower:match("error")
       and not lower:match("assertionerror") and not lower:match("expect")
       and not lower:match("but was") and not lower:match("at ")
       and not lower:match("caused by") then
      in_failure_block = false
    end
  end

  if #key_lines == 0 then
    local start_idx = math.max(1, #lines - 40)
    for i = start_idx, #lines do
      table.insert(key_lines, lines[i])
    end
  end

  local result = table.concat(key_lines, "\n")

  if #result > 3000 then
    result = result:sub(1, 3000) .. "\n... (output truncated)"
  end

  return result
end

function M.run_tests()
  local current_file = vim.fn.expand("%")
  local current_file_no_ext = vim.fn.expand("%:r")

  local function run_test_command(command)
    command = command:gsub("%%", current_file):gsub("%${1:r}", current_file_no_ext)

    local output_file = vim.fn.tempname() .. "_ai_test_output.txt"

    vim.notify("custom_ai.nvim: Running tests: " .. command, vim.log.levels.INFO)

    local result = vim.fn.system(command)
    local exit_code = vim.v.shell_error

    local file = io.open(output_file, "w")
    if file then
      file:write(result)
      file:close()
    end

    local truncated_output = truncate_test_output(result)
    local full_prompt = "Here are the test results from running: " .. command .. "\n\n"
      .. "Exit code: " .. tostring(exit_code) .. "\n\n"
      .. "Test output:\n" .. truncated_output .. "\n\n"
      .. "Please analyze these results and suggest fixes for any failing tests."

    vim.notify("custom_ai.nvim: Tests complete. Sending to AI...", vim.log.levels.INFO)

    M.send_prompt(full_prompt, function(response)
      if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then return end
      M.write_to_buf(state.buf, state.win, {
        "\n======================",
        "=== Test Results ===",
        "Command: " .. command,
        "Exit code: " .. tostring(exit_code),
        "Output file: " .. output_file,
        "AI analysis:",
        response,
        "======================",
      })
      log_info("custom_ai.nvim: AI analyzed test results!")
    end, state.messages)
  end

  if not open_chat() then return end

  local test_options = {}
  for name, cmd in pairs(config.test_commands) do
    table.insert(test_options, name .. ": " .. cmd)
  end
  table.insert(test_options, "custom: enter your own command")

  vim.ui.select(test_options, {
    prompt = "Select test command:",
  }, function(choice)
    if not choice then return end

    local cmd
    if choice == "custom: enter your own command" then
      vim.ui.input({ prompt = "Test command: ", default = "pytest" }, function(custom_cmd)
        if not custom_cmd or custom_cmd == "" then return end
        run_test_command(custom_cmd)
      end)
      return
    end

    local _, _, command = choice:find("^%w+: (.+)$")
    cmd = command or choice
    run_test_command(cmd)
  end)
end

function M.edit_code()
  local buf = vim.api.nvim_get_current_buf()
  local file_path = vim.api.nvim_buf_get_name(buf)

  if not file_path or file_path == "" then
    vim.notify("custom_ai.nvim: no file is open rn", vim.log.levels.WARN)
    return
  end

  local display_name = vim.fn.fnamemodify(file_path, ":t")
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local content = table.concat(lines, "\n")

  if not open_chat() then return end

  vim.ui.input({ prompt = "Edit instruction for " .. display_name .. ": " }, function(input)
    if not input or input == "" then return end

    local full_prompt = [[You are a code editor. Edit the following file content based on the user's instruction.

Return ONLY the complete edited file content, no explanations, no markdown, no commentary.

File: ]] .. file_path .. [[

User instruction: ]] .. input .. [[

Current content:
]] .. content .. [[

Edited content:
]]

    vim.notify("custom_ai.nvim: Editing file...", vim.log.levels.INFO)

    M.send_prompt(full_prompt, function(response)
      if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then return end

      -- Try to extract code block if present
      local edited = response
      local code_block = response:match("```[%w%_%-]*\n(.-)\n```")
      if code_block then
        edited = code_block
      end

      -- Apply edit
      local new_lines = {}
      for line in edited:gmatch("([^\n]*)\n?") do
        table.insert(new_lines, line)
      end
      if #new_lines > 0 and new_lines[#new_lines] == "" then
        table.remove(new_lines)
      end

      vim.api.nvim_buf_set_lines(buf, 0, -1, false, new_lines)

      M.write_to_buf(state.buf, state.win, {
        "\n======================",
        "=== Edit Applied ===",
        "File: " .. display_name,
        "Instruction: " .. input,
        "Lines: " .. #new_lines,
        "======================",
      })
      log_info("custom_ai.nvim: File edited!")
    end, state.messages)
  end)
end

function M.edit_selection()
  local buf = vim.api.nvim_get_current_buf()
  local mode = vim.api.nvim_get_mode().mode

  local start_line, end_line
  if mode == "v" or mode == "V" or mode == "\22" then -- visual, line-visual, block-visual
    local v_start = vim.fn.getpos("'<")
    local v_end = vim.fn.getpos("'>")
    start_line = v_start[2]
    end_line = v_end[2]
    if start_line > end_line then
      start_line, end_line = end_line, start_line
    end
  else
    -- No visual selection; use current line
    local cursor = vim.api.nvim_win_get_cursor(0)
    start_line = cursor[1]
    end_line = cursor[1]
  end

  local lines = vim.api.nvim_buf_get_lines(buf, start_line - 1, end_line, false)
  local selection = table.concat(lines, "\n")

  if not open_chat() then return end

  vim.ui.input({ prompt = "Edit instruction for selection: " }, function(input)
    if not input or input == "" then return end

    local full_prompt = [[You are a code editor. Edit the following code selection based on the user's instruction.

Return ONLY the edited code, no explanations, no markdown, no commentary.

User instruction: ]] .. input .. [[

Current selection:
]] .. selection .. [[

Edited selection:
]]

    vim.notify("custom_ai.nvim: Editing selection...", vim.log.levels.INFO)

    M.send_prompt(full_prompt, function(response)
      if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then return end

      local edited = response
      local code_block = response:match("```[%w%_%-]*\n(.-)\n```")
      if code_block then
        edited = code_block
      end

      local new_lines = {}
      for line in edited:gmatch("([^\n]*)\n?") do
        table.insert(new_lines, line)
      end
      if #new_lines > 0 and new_lines[#new_lines] == "" then
        table.remove(new_lines)
      end

      vim.api.nvim_buf_set_lines(buf, start_line - 1, end_line, false, new_lines)

      M.write_to_buf(state.buf, state.win, {
        "\n======================",
        "=== Selection Edited ===",
        "Lines: " .. start_line .. "-" .. end_line,
        "Instruction: " .. input,
        "New lines: " .. #new_lines,
        "======================",
      })
      log_info("custom_ai.nvim: Selection edited!")
    end, state.messages)
  end)
end

function M.toggle_completion()
  state.completion_enabled = not state.completion_enabled
  local status = state.completion_enabled and "enabled" or "disabled"
  vim.notify("custom_ai.nvim: AI completion " .. status, vim.log.levels.INFO)

  -- Update blink.cmp source enabled state
  local ok, blink = pcall(require, "blink.cmp")
  if ok and blink.config and blink.config.sources and blink.config.sources.providers then
    if blink.config.sources.providers.custom_ai then
      blink.config.sources.providers.custom_ai.enabled = state.completion_enabled
      -- Note: blink.cmp may need refresh; user can toggle off/on
    end
  end
end

return M