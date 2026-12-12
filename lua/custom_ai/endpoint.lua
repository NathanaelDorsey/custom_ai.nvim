-- custom_ai.nvim — Endpoint & model resolution helpers
-- Supports standalone llama.cpp servers and NVIDIA PAIR proxy endpoints

local M = {}

-- Compute root HTTP URL (without trailing / or /v1) for an endpoint table
function M.root_url(ep, fallback_server)
  if ep and type(ep.base_url) == "string" and ep.base_url ~= "" then
    return (ep.base_url:gsub("/+$", ""):gsub("/v1$", ""))
  end
  local host = (ep and ep.host) or (fallback_server and fallback_server.host) or "127.0.0.1"
  local port = (ep and ep.port) or (fallback_server and fallback_server.port) or 9931
  return string.format("http://%s:%d", host, port)
end

-- Resolve endpoint table and name for a model key (or current active state)
function M.get_endpoint(config, state, model_key)
  local cfg = config or {}
  local st = state or {}
  local key = model_key or st.current_model_key or cfg.default_model
  local model_cfg = (key and cfg.model_config and cfg.model_config[key]) or nil
  local dyn = (key and st.dynamic_models and st.dynamic_models[key]) or nil

  local ep_name = (model_cfg and model_cfg.endpoint) or (dyn and dyn.endpoint_name)
  if ep_name and cfg.endpoints and cfg.endpoints[ep_name] then
    return cfg.endpoints[ep_name], ep_name
  end

  if not model_cfg and st.current_endpoint_name and cfg.endpoints and cfg.endpoints[st.current_endpoint_name] then
    return cfg.endpoints[st.current_endpoint_name], st.current_endpoint_name
  end

  if not model_cfg and cfg.endpoints and cfg.endpoints["local"] and not (cfg.server and cfg.server.type == "pair") then
    return cfg.endpoints["local"], "local"
  end

  local srv = cfg.server or { host = "127.0.0.1", port = 9931 }
  if not model_cfg and not ep_name and type(cfg.endpoints) == "table" then
    local srv_url = M.root_url(srv)
    local ep_names = {}
    for name in pairs(cfg.endpoints) do
      table.insert(ep_names, name)
    end
    table.sort(ep_names)
    for _, name in ipairs(ep_names) do
      if M.root_url(cfg.endpoints[name], srv) == srv_url then
        return cfg.endpoints[name], name
      end
    end
  end
  return srv, ep_name or "server"
end

function M.chat_url(ep, fallback_server)
  return M.root_url(ep, fallback_server) .. "/v1/chat/completions"
end

function M.models_url(ep, fallback_server)
  return M.root_url(ep, fallback_server) .. "/v1/models"
end

function M.completions_url(ep, fallback_server)
  return M.root_url(ep, fallback_server) .. "/v1/completions"
end

function M.ollama_ps_url(ep, fallback_server)
  return M.root_url(ep, fallback_server) .. "/api/ps"
end

-- Determine whether an endpoint config is a PAIR / multi-model proxy
function M.is_pair_endpoint(ep, ep_name, model_cfg)
  if ep then
    if ep.pair == true then
      return true
    end
    local t = type(ep.type) == "string" and ep.type:lower() or ""
    if t == "pair" or t == "openai" or t == "ollama" or t == "vllm" or t == "lmstudio" then
      return true
    end
  end
  if type(ep_name) == "string" and ep_name:lower():find("pair", 1, true) then
    return true
  end
  if model_cfg and type(model_cfg.model_id) == "string" and model_cfg.model_id ~= "" then
    if not (ep and ep.type == "llama") then
      return true
    end
  end
  return false
end

-- Inspect decoded /v1/models JSON to determine if server is a PAIR / router inventory
function M.is_pair_inventory(data)
  if type(data) ~= "table" or type(data.data) ~= "table" then
    return false
  end
  if #data.data > 1 then
    return true
  end
  for _, item in ipairs(data.data) do
    if type(item) == "table" then
      if (type(item.status) == "table" and item.status.value ~= nil) or type(item.architecture) == "table" then
        return true
      end
    end
  end
  return false
end

-- Return deduplicated, ordered list of configured endpoints to probe:
-- active endpoint first, then configured endpoints, then config.server
function M.all_endpoints(config, state)
  local cfg = config or {}
  local list = {}
  local seen_urls = {}

  local function add(name, ep)
    if not ep then return end
    local url = M.root_url(ep, cfg.server)
    if seen_urls[url] then return end
    seen_urls[url] = true
    table.insert(list, { name = name, ep = ep, url = url })
  end

  local curr_ep, curr_name = M.get_endpoint(cfg, state)
  add(curr_name, curr_ep)

  if type(cfg.endpoints) == "table" then
    local names = {}
    for name in pairs(cfg.endpoints) do
      table.insert(names, name)
    end
    table.sort(names, function(a, b)
      local a_pair = M.is_pair_endpoint(cfg.endpoints[a], a)
      local b_pair = M.is_pair_endpoint(cfg.endpoints[b], b)
      if a_pair ~= b_pair then
        return a_pair
      end
      return a < b
    end)
    for _, name in ipairs(names) do
      add(name, cfg.endpoints[name])
    end
  end

  if cfg.server then
    add("server", cfg.server)
  end

  return list
end

-- Resolve the API model identifier to send in JSON payloads
function M.resolve_model_id(config, state, model_key)
  local cfg = config or {}
  local st = state or {}
  local key = model_key or st.current_model_key

  if key and cfg.model_config and cfg.model_config[key] then
    local mid = cfg.model_config[key].model_id
    if type(mid) == "string" and mid ~= "" then
      return mid
    end
  end

  if key and st.dynamic_models and st.dynamic_models[key] and st.dynamic_models[key].id then
    return st.dynamic_models[key].id
  end

  if st.current_model_id and (not model_key or model_key == st.current_model_key) then
    return st.current_model_id
  end

  if st.detected_model_id and (not model_key or model_key == st.detected_model) then
    return st.detected_model_id
  end

  return (key and cfg.models and cfg.models[key]) or cfg.default_model or key
end

-- Strip path, .gguf extension, and :quant suffix from a model id for filename/keyword matching
function M.parse_model_filename(model_id)
  if type(model_id) ~= "string" or model_id == "" then
    return nil
  end
  local base = model_id:match("([^/]+)$") or model_id
  base = base:gsub("%.gguf$", "")
  base = base:gsub(":[^:]+$", "")
  if base == "" then
    return nil
  end
  return base
end

-- Compare two model IDs (exact, case-insensitive, or Ollama :latest normalized)
function M.models_equal(a, b)
  if type(a) ~= "string" or type(b) ~= "string" or a == "" or b == "" then
    return false
  end
  if a == b then
    return true
  end
  local al, bl = a:lower(), b:lower()
  if al == bl then
    return true
  end
  local function strip_latest(s)
    return (s:gsub(":latest$", ""))
  end
  if not al:find("/", 1, true) and not bl:find("/", 1, true) then
    return strip_latest(al) == strip_latest(bl)
  end
  return false
end

-- Match a raw model ID from /v1/models against config.model_config and config.models
function M.match_config_key(config, raw_id, target_ep_name)
  if type(raw_id) ~= "string" or raw_id == "" then
    return nil
  end
  local cfg = config or {}
  local models = cfg.models or {}
  local model_config = cfg.model_config or {}

  local sorted_keys = {}
  for k in pairs(models) do
    table.insert(sorted_keys, k)
  end
  for k in pairs(model_config) do
    if not models[k] then
      table.insert(sorted_keys, k)
    end
  end
  table.sort(sorted_keys)

  local function ep_matches(key)
    local mc = model_config[key]
    if not target_ep_name then return true end
    if mc and mc.endpoint then
      return mc.endpoint == target_ep_name
    end
    return target_ep_name == "local" or target_ep_name == "server"
  end

  -- Pass 1: exact model_id match (prefer matching endpoint)
  for _, prefer_ep in ipairs({ true, false }) do
    for _, key in ipairs(sorted_keys) do
      local mc = model_config[key]
      if mc and type(mc.model_id) == "string" and mc.model_id == raw_id then
        if not prefer_ep or ep_matches(key) then
          return key
        end
      end
    end
  end

  -- Pass 2: normalized model_id match (case-insensitive / Ollama :latest)
  for _, prefer_ep in ipairs({ true, false }) do
    for _, key in ipairs(sorted_keys) do
      local mc = model_config[key]
      if mc and type(mc.model_id) == "string" and M.models_equal(mc.model_id, raw_id) then
        if not prefer_ep or ep_matches(key) then
          return key
        end
      end
    end
  end

  -- Pass 3: filename-based matching for local llama.cpp models
  local model_filename = raw_id:match("([^/]+)%.gguf$") or raw_id:match("([^/]+)$") or raw_id
  local filename_lower = model_filename:lower()
  local filename_no_ext = (M.parse_model_filename(raw_id) or filename_lower):lower()

  local is_pair_ep = type(target_ep_name) == "string" and target_ep_name:lower():find("pair", 1, true) ~= nil
  if not is_pair_ep then
    for _, key in ipairs(sorted_keys) do
      local mc = model_config[key]
      if not (mc and mc.model_id) and ep_matches(key) then
        if key == "vision" and filename_lower:find("llava", 1, true) then
          return key
        elseif key == "allrounder" and filename_lower:find("nemotron", 1, true) then
          return key
        elseif key == "coder" and filename_lower:find("qwen3", 1, true) and filename_lower:find("8b", 1, true) then
          return key
        elseif key == "specialist" and filename_lower:find("qwen2.5", 1, true) then
          return key
        elseif key == "efficient" and filename_lower:find("qwen3.5", 1, true) then
          return key
        elseif key == "inkling_iq4" and filename_lower:find("inkling", 1, true) and filename_lower:find("iq4", 1, true) then
          return key
        elseif key == "coder_yarn" and filename_lower:find("qwen3", 1, true) and filename_lower:find("8b", 1, true) then
          return key
        end
      end
    end
  end

  -- Pass 4: plain substring fallback against display name
  for _, prefer_ep in ipairs({ true, false }) do
    for _, key in ipairs(sorted_keys) do
      local name = models[key]
      local mc = model_config[key]
      if type(name) == "string" and filename_no_ext ~= "" and not (mc and mc.model_id) then
        if name:lower():find(filename_no_ext, 1, true) then
          if not prefer_ep or ep_matches(key) then
            return key
          end
        end
      end
    end
  end

  return nil
end

-- Extract authoritative vision capability from PAIR /v1/models metadata if present.
-- Returns boolean when architecture.input_modalities is present, nil otherwise.
function M.extract_vision_from_meta(meta)
  if type(meta) == "table" and type(meta.architecture) == "table" and type(meta.architecture.input_modalities) == "table" then
    for _, mod in ipairs(meta.architecture.input_modalities) do
      if type(mod) == "string" and mod:lower() == "image" then
        return true
      end
    end
    return false
  end
  return nil
end

-- Select the active/detected model from a /v1/models response on an endpoint.
-- Returns selected_item, matched_key, load_state, is_pair
function M.select_active_item(config, state, data, ep_name, ep, loaded_names_set)
  if type(data) ~= "table" or type(data.data) ~= "table" or #data.data == 0 then
    return nil, nil, nil, false
  end

  local cfg = config or {}
  local st = state or {}
  local items = data.data
  local is_pair = M.is_pair_endpoint(ep, ep_name) or M.is_pair_inventory(data)

  if not is_pair then
    local item = items[1]
    if not item or not item.id then
      return nil, nil, nil, false
    end
    local matched_key = M.match_config_key(cfg, item.id, ep_name)
    return item, matched_key, "loaded", false
  end

  -- Collect actively loaded/loading items
  local loaded = {}
  for _, item in ipairs(items) do
    if type(item) == "table" and type(item.id) == "string" and item.id ~= "" then
      local st_val = type(item.status) == "table" and item.status.value or nil
      if st_val == "loaded" or st_val == "loading" then
        table.insert(loaded, item)
      elseif loaded_names_set and loaded_names_set[item.id:lower()] then
        table.insert(loaded, item)
      end
    end
  end

  local curr_key = st.current_model_key
  local curr_ep_matches = false
  local curr_model_id = nil
  if curr_key then
    local _, k_ep_name = M.get_endpoint(cfg, st, curr_key)
    curr_ep_matches = (k_ep_name == ep_name)
    curr_model_id = M.resolve_model_id(cfg, st, curr_key)
  elseif st.current_model_id then
    curr_ep_matches = (not st.current_endpoint_name or st.current_endpoint_name == ep_name)
    curr_model_id = st.current_model_id
  end

  local selected = nil
  local load_state = "available"

  if #loaded > 0 then
    -- Prefer current active model if it is among the loaded models
    if curr_ep_matches and curr_model_id then
      for _, item in ipairs(loaded) do
        if M.models_equal(item.id, curr_model_id) then
          selected = item
          break
        end
      end
    end
    -- Otherwise an external switch loaded another model on PAIR
    if not selected then
      selected = loaded[1]
    end
    load_state = (type(selected.status) == "table" and selected.status.value) or "loaded"
  else
    -- No model currently loaded in VRAM (e.g. idle sleep / on-demand PAIR)
    -- 1. Keep currently selected PAIR model if it is available in inventory
    if curr_ep_matches and curr_model_id then
      for _, item in ipairs(items) do
        if type(item) == "table" and M.models_equal(item.id, curr_model_id) then
          selected = item
          break
        end
      end
    end

    -- 2. Try configured default_model if it belongs to this endpoint
    local def_key = st.configured_default_model or cfg.default_model
    if not selected and def_key then
      local _, def_ep = M.get_endpoint(cfg, st, def_key)
      if def_ep == ep_name then
        local def_id = M.resolve_model_id(cfg, st, def_key)
        for _, item in ipairs(items) do
          if type(item) == "table" and M.models_equal(item.id, def_id) then
            selected = item
            break
          end
        end
      end
    end

    -- 3. Try first configured model matching this endpoint in inventory
    if not selected and type(cfg.model_config) == "table" then
      local keys = {}
      for k in pairs(cfg.model_config) do
        table.insert(keys, k)
      end
      table.sort(keys)
      for _, k in ipairs(keys) do
        local mc = cfg.model_config[k]
        if mc and mc.endpoint == ep_name and type(mc.model_id) == "string" then
          for _, item in ipairs(items) do
            if type(item) == "table" and M.models_equal(item.id, mc.model_id) then
              selected = item
              break
            end
          end
          if selected then break end
        end
      end
    end

    -- 4. Fallback to first available model in PAIR inventory
    if not selected then
      selected = items[1]
    end

    load_state = (type(selected.status) == "table" and selected.status.value) or "available"
  end

  if not selected or not selected.id then
    return nil, nil, nil, true
  end

  local matched_key = M.match_config_key(cfg, selected.id, ep_name)
  return selected, matched_key, load_state, true
end

return M
