-- custom_ai.nvim — Remote Model Management
-- Handles user-provided launch scripts, port management, model detection,
-- vision/reasoning detection, loaded/ejected state, and streaming.
-- "Bring your own script" - users provide launch scripts; plugin manages the rest.

---@diagnostic disable: undefined-global
local M = {}

local config_loader = require("custom_ai.config")
local remote_config = require("custom_ai.config.remote")

-- Module state
local state = {
  endpoints = {},           -- Resolved endpoint configs
  running_models = {},      -- Currently running models per endpoint
  model_states = {},        -- Per-model state (loaded/ejected/loading/error)
  health_timers = {},       -- Health check timers
  script_cache = {},        -- Cached script configs
}

-- Initialize remote module
function M.setup(user_config)
  local cfg = config_loader.merge(user_config)
  local remote_cfg = remote_config.get_defaults()

  -- Merge user remote config with defaults
  if user_config and user_config.remote then
    for k, v in pairs(user_config.remote) do
      if type(v) == "table" and type(remote_cfg[k]) == "table" then
        remote_cfg[k] = vim.tbl_deep_extend("force", remote_cfg[k], v)
      else
        remote_cfg[k] = v
      end
    end
  end

  -- Resolve endpoints
  state.endpoints = M.resolve_endpoints(cfg, remote_cfg)
  state.running_models = {}
  state.model_states = {}
  state.health_timers = {}

  -- Start health checks if enabled
  if remote_cfg.health_check.enabled then
    M.start_health_checks(remote_cfg)
  end

  return M
end

-- Resolve endpoint configurations from user config
function M.resolve_endpoints(cfg, remote_cfg)
  local endpoints = {}

  -- Add default local endpoint if not overridden
  local server = cfg.server or { host = "127.0.0.1", port = 9931 }
  endpoints["local"] = vim.tbl_deep_extend("force", {
    name = "local",
    host = server.host,
    port = server.port,
    type = "llama",
    container = server.container,
  }, remote_cfg.endpoints["local"] or {})

  -- Add user-defined endpoints
  for name, ep in pairs(remote_cfg.endpoints) do
    if name ~= "local" then
      endpoints[name] = vim.tbl_deep_extend("force", {
        name = name,
        host = "127.0.0.1",
        port = 9931,
        type = "llama",
      }, ep)
    end
  end

  return endpoints
end

-- Get endpoint config by name
function M.get_endpoint(name)
  return state.endpoints[name]
end

-- Get all endpoint names
function M.get_endpoint_names()
  local names = {}
  for name in pairs(state.endpoints) do
    table.insert(names, name)
  end
  table.sort(names)
  return names
end

-- Get script config for a model
function M.get_script_config(model_key)
  local _ = config_loader.merge()
  local remote_cfg = remote_config.get_defaults()
  local scripts = remote_cfg.scripts
  return scripts[model_key]
end

-- Run a model launch script (local or remote via SSH)
function M.launch_model(model_key, callback)
  local script_cfg = M.get_script_config(model_key)
  if not script_cfg then
    local err = "No launch script configured for model: " .. model_key
    vim.notify("custom_ai.nvim: " .. err, vim.log.levels.ERROR)
    if callback then callback(false, err) end
    return
  end

  local endpoint_name = script_cfg.endpoint or "local"
  local endpoint = state.endpoints[endpoint_name]
  if not endpoint then
    local err = "Endpoint not found: " .. endpoint_name
    vim.notify("custom_ai.nvim: " .. err, vim.log.levels.ERROR)
    if callback then callback(false, err) end
    return
  end

  local port = script_cfg.port or endpoint.port
  local command = script_cfg.command

  -- Update state
  state.model_states[model_key] = {
    status = "loading",
    endpoint = endpoint_name,
    port = port,
    start_time = vim.loop.now(),
  }

  vim.notify("custom_ai.nvim: Launching " .. model_key .. " on " .. endpoint_name .. "...")

  -- Determine if local or remote
  local is_remote = endpoint.ssh ~= nil or endpoint.host ~= "127.0.0.1" and endpoint.host ~= "localhost"

  if is_remote then
    M.launch_remote(model_key, endpoint, command, port, callback)
  else
    M.launch_local(model_key, command, port, callback)
  end
end

-- Launch model locally (podman/docker/host)
function M.launch_local(model_key, command, port, callback)
  local _ = string.format("bash -c '%s'", command)

  local _ = vim.fn.jobstart({ "bash", "-c", command }, {
    on_stdout = function(_, data)
      if data and #data > 0 then
        for _, line in ipairs(data) do
          if line ~= "" then
            vim.notify("custom_ai.nvim: " .. line, vim.log.levels.INFO)
          end
        end
      end
    end,
    on_stderr = function(_, data)
      if data and #data > 0 then
        for _, line in ipairs(data) do
          if line ~= "" then
            vim.notify("custom_ai.nvim: " .. line, vim.log.levels.WARN)
          end
        end
      end
    end,
    on_exit = function(_, _)
      if _ ~= 0 then
        state.model_states[model_key].status = "error"
        vim.notify("custom_ai.nvim: Model launch failed with code " .. _, vim.log.levels.ERROR)
      end
    end,
    detach = false,
  })

  -- Wait for server to be ready
  M.wait_for_server(model_key, port, callback)
end

-- Launch model on remote machine via SSH
function M.launch_remote(model_key, endpoint, command, port, callback)
  local ssh_host = endpoint.ssh and endpoint.ssh.host or endpoint.host
  local ssh_cmd

  if endpoint.ssh then
    -- SSH with port forwarding
    local local_port = endpoint.ssh.local_port or port
    local remote_port = endpoint.ssh.remote_port or port
    ssh_cmd = string.format(
      'ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 -L %d:127.0.0.1:%d %s "cd ~ && %s &"',
      local_port, remote_port, ssh_host, command
    )
  else
    -- Direct SSH command execution (backgrounded with &)
    ssh_cmd = string.format(
      'ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 %s "cd ~ && %s &"',
      ssh_host, command
    )
  end

  local _ = vim.fn.jobstart({ "bash", "-c", ssh_cmd }, {
    on_stdout = function(_, data)
      if data and #data > 0 then
        for _, line in ipairs(data) do
          if line ~= "" then
            vim.notify("custom_ai.nvim: " .. line, vim.log.levels.INFO)
          end
        end
      end
    end,
    on_stderr = function(_, data)
      if data and #data > 0 then
        for _, line in ipairs(data) do
          if line ~= "" then
            vim.notify("custom_ai.nvim: " .. line, vim.log.levels.WARN)
          end
        end
      end
    end,
    on_exit = function(_, code)
      -- SSH may exit while server keeps running
    end,
    detach = false,
  })

  -- Wait for server to be ready (poll remote endpoint)
  M.wait_for_server(model_key, port, callback, endpoint)
end

-- Wait for model server to be ready (poll /v1/models)
function M.wait_for_server(model_key, port, callback, endpoint)
  local _ = config_loader.merge()
  local remote_cfg = remote_config.get_defaults()
  local detection_cfg = remote_cfg.detection
  local max_attempts = detection_cfg.retry_attempts or 3
  local retry_delay = detection_cfg.retry_delay_ms or 1000
  local timeout_ms = detection_cfg.timeout_ms or 5000
  local host = endpoint and endpoint.host or "127.0.0.1"

  local attempts = 0

  local function check()
    attempts = attempts + 1

    local url = string.format("http://%s:%d/v1/models", host, port)
    vim.system({ "curl", "-s", "--max-time", tostring(math.floor(timeout_ms / 1000)), url }, { text = true }, function(result)
      vim.schedule(function()
        if state.model_states[model_key] and state.model_states[model_key].status == "ejected" then
          return -- Model was ejected while loading
        end

        if result.code == 0 and result.stdout and result.stdout:match("data") then
          local ok, data = pcall(vim.json.decode, result.stdout)
          if ok and data and data.data and #data.data > 0 then
            state.model_states[model_key].status = "loaded"
            state.model_states[model_key].model_id = data.data[1].id
            state.running_models[model_key] = true

            -- Detect vision/reasoning capabilities
            M.detect_capabilities(model_key, data.data[1])

            vim.notify("custom_ai.nvim: Model " .. model_key .. " loaded on port " .. port)
            if callback then callback(true) end
            return
          end
        end

        if attempts >= max_attempts then
          state.model_states[model_key].status = "error"
          vim.notify("custom_ai.nvim: Model " .. model_key .. " failed to load after " .. max_attempts .. " attempts", vim.log.levels.ERROR)
          if callback then callback(false, "timeout") end
          return
        end

        -- Retry
        vim.defer_fn(check, retry_delay)
      end)
    end)
  end

  check()
end

-- Detect vision/reasoning capabilities from /v1/models response
function M.detect_capabilities(model_key, model_data)
  local _ = config_loader.merge()
  local remote_cfg = remote_config.get_defaults()
  local script_cfg = M.get_script_config(model_key)

  -- Check vision from metadata
  local has_vision = false
  if remote_cfg.vision.probe_enabled and model_data.architecture and model_data.architecture.input_modalities then
    for _, mod in ipairs(model_data.architecture.input_modalities) do
      if mod:lower() == "image" then
        has_vision = true
        break
      end
    end
  end

  -- Check vision from filename keywords
  if not has_vision and remote_cfg.vision.probe_enabled then
    local model_id = model_data.id or ""
    local filename = model_id:match("([^/]+)$") or model_id
    local filename_lower = filename:lower()
    for _, kw in ipairs(remote_cfg.vision.keywords) do
      if filename_lower:find(kw:lower(), 1, true) then
        has_vision = true
        break
      end
    end
  end

  -- Check reasoning from config
  local has_reasoning = false
  if script_cfg and script_cfg.reasoning then
    has_reasoning = true
  elseif remote_cfg.reasoning.models then
    for _, m in ipairs(remote_cfg.reasoning.models) do
      if (model_data.id or ""):lower():find(m:lower(), 1, true) then
        has_reasoning = true
        break
      end
    end
  end

  -- Update state
  if state.model_states[model_key] then
    state.model_states[model_key].vision = has_vision
    state.model_states[model_key].reasoning = has_reasoning
  end
end

-- Eject/free a model (stop the server)
function M.eject_model(model_key, callback)
  local state_info = state.model_states[model_key]
  if not state_info then
    vim.notify("custom_ai.nvim: No state found for model: " .. model_key, vim.log.levels.WARN)
    if callback then callback(false, "not found") end
    return
  end

  local endpoint_name = state_info.endpoint
  local endpoint = state.endpoints[endpoint_name]
  local port = state_info.port

  vim.notify("custom_ai.nvim: Ejecting model " .. model_key .. " from " .. endpoint_name)

  -- Kill the server process
  local kill_cmd
  if endpoint.ssh or (endpoint.host ~= "127.0.0.1" and endpoint.host ~= "localhost") then
    -- Remote kill via SSH
    local ssh_host = endpoint.ssh and endpoint.ssh.host or endpoint.host
    kill_cmd = string.format(
      'ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 %s "pkill -f llama-server.*%d"',
      ssh_host, port
    )
  else
    if endpoint.container then
      kill_cmd = string.format("podman exec %s pkill -9 -f llama-server.*%d", endpoint.container, port)
    else
      kill_cmd = string.format("pkill -9 -f llama-server.*%d", port)
    end
  end

  local _ = vim.fn.jobstart({ "bash", "-c", kill_cmd }, {
    on_exit = function(_, _)
      state.model_states[model_key].status = "ejected"
      state.running_models[model_key] = nil
      vim.notify("custom_ai.nvim: Model " .. model_key .. " ejected from " .. endpoint_name)
      if callback then callback(true) end
    end,
  })
end

-- Eject all models on an endpoint
function M.eject_all(endpoint_name, callback)
  local endpoint = state.endpoints[endpoint_name]
  if not endpoint then
    if callback then callback(false, "endpoint not found") end
    return
  end

  vim.notify("custom_ai.nvim: Ejecting all models from " .. endpoint_name)

  local kill_cmd
  if endpoint.ssh or (endpoint.host ~= "127.0.0.1" and endpoint.host ~= "localhost") then
    local ssh_host = endpoint.ssh and endpoint.ssh.host or endpoint.host
    kill_cmd = string.format('ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 %s "pkill -f llama-server"', ssh_host)
  else
    if endpoint.container then
      kill_cmd = string.format("podman exec %s pkill -9 -f llama-server", endpoint.container)
    else
      kill_cmd = "pkill -9 -f llama-server"
    end
  end

  local _ = vim.fn.jobstart({ "bash", "-c", kill_cmd }, {
    on_exit = function(_, _)
      -- Clear state for all models on this endpoint
      for key, info in pairs(state.model_states) do
        if info.endpoint == endpoint_name then
          info.status = "ejected"
          state.running_models[key] = nil
        end
      end
      vim.notify("custom_ai.nvim: All models ejected from " .. endpoint_name)
      if callback then callback(true) end
    end,
  })
end

-- Get current model status
function M.get_model_status(model_key)
  local info = state.model_states[model_key]
  if not info then
    return { status = "unknown" }
  end
  return vim.deepcopy(info)
end

-- Get all model states
function M.get_all_status()
  local status = {}
  for key, info in pairs(state.model_states) do
    status[key] = vim.deepcopy(info)
  end
  return status
end

-- Health check for endpoints
function M.check_endpoint_health(endpoint_name)
  local endpoint = state.endpoints[endpoint_name]
  if not endpoint then return false end

  local host = endpoint.host
  local port = endpoint.port
  local url = string.format("http://%s:%d/v1/models", host, port)

  return vim.system({ "curl", "-s", "--max-time", "5", url }, { text = true }):wait()
end

-- Start periodic health checks
function M.start_health_checks(remote_cfg)
  local hc = remote_cfg.health_check
  local interval = hc.interval_ms or 30000

  local function check_all()
    for name, endpoint in pairs(state.endpoints) do
      if not hc.endpoints or vim.tbl_contains(hc.endpoints, name) then
        local result = M.check_endpoint_health(name)
        if result.code ~= 0 or not result.stdout or not result.stdout:match("data") then
          vim.notify("custom_ai.nvim: Health check failed for " .. name, vim.log.levels.WARN)
        end
      end
    end

    -- Schedule next check
    state.health_timers.main = vim.defer_fn(check_all, interval)
  end

  -- Initial check
  vim.defer_fn(check_all, 5000)
end

-- Stop health checks
function M.stop_health_checks()
  if state.health_timers.main then
    vim.fn.timer_stop(state.health_timers.main)
    state.health_timers.main = nil
  end
end

-- Detect if a model supports vision
function M.has_vision(model_key)
  local info = state.model_states[model_key]
  return info and info.vision == true
end

-- Detect if a model supports reasoning
function M.has_reasoning(model_key)
  local info = state.model_states[model_key]
  return info and info.reasoning == true
end

-- Get streaming URL for a model
function M.get_stream_url(model_key)
  local info = state.model_states[model_key]
  if not info then return nil end

  local endpoint = state.endpoints[info.endpoint]
  if not endpoint then return nil end

  local host = endpoint.host
  local port = info.port
  return string.format("http://%s:%d/v1/chat/completions", host, port)
end

-- Check if model is loaded
function M.is_loaded(model_key)
  local info = state.model_states[model_key]
  return info and info.status == "loaded"
end

-- Cleanup on exit
function M.cleanup()
  M.stop_health_checks()
  -- Don't auto-eject models on plugin unload
end

return M