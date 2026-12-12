-- Headless Neovim unit and mock-HTTP integration tests for PAIR support & model switching
-- Run: nvim --headless -u NONE -l tests/pair_test.lua

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local endpoint = require("custom_ai.endpoint")
local custom_ai = require("custom_ai")
local completion = require("custom_ai.completion")

local passed = 0
local failed = 0

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    failed = failed + 1
    io.stderr:write(string.format("FAIL: %s\n  expected: %s\n  actual:   %s\n", msg, vim.inspect(expected), vim.inspect(actual)))
    error(msg, 2)
  end
  passed = passed + 1
end

local function assert_true(cond, msg)
  if not cond then
    failed = failed + 1
    io.stderr:write("FAIL: " .. msg .. "\n")
    error(msg, 2)
  end
  passed = passed + 1
end

-- ============================================================================
-- Part 1: Unit tests for lua/custom_ai/endpoint.lua
-- ============================================================================

do
  -- root_url & URL builders
  assert_eq(endpoint.root_url({ host = "127.0.0.1", port = 9932 }), "http://127.0.0.1:9932", "root_url host/port")
  assert_eq(endpoint.root_url({ base_url = "http://10.0.0.5:8080/v1/" }), "http://10.0.0.5:8080", "root_url strips /v1/")
  assert_eq(endpoint.chat_url({ host = "127.0.0.1", port = 9932 }), "http://127.0.0.1:9932/v1/chat/completions", "chat_url")
  assert_eq(endpoint.models_url({ host = "127.0.0.1", port = 9932 }), "http://127.0.0.1:9932/v1/models", "models_url")
  assert_eq(endpoint.completions_url({ host = "127.0.0.1", port = 9932 }), "http://127.0.0.1:9932/v1/completions", "completions_url")
  assert_eq(endpoint.ollama_ps_url({ host = "127.0.0.1", port = 11434 }), "http://127.0.0.1:11434/api/ps", "ollama_ps_url")

  -- parse_model_filename with :quant and .gguf
  assert_eq(endpoint.parse_model_filename("unsloth/Inkling-2-Mini-GGUF:Q4_K_M"), "Inkling-2-Mini-GGUF", "parse_model_filename strips org and :quant")
  assert_eq(endpoint.parse_model_filename("/models/llava-v1.6-8b.gguf"), "llava-v1.6-8b", "parse_model_filename strips dir and .gguf")

  -- models_equal
  assert_true(endpoint.models_equal("Qwen/Qwen3-8B-GGUF:Q4_K_M", "qwen/qwen3-8b-gguf:q4_k_m"), "models_equal case-insensitive")
  assert_true(endpoint.models_equal("llama3:latest", "llama3"), "models_equal ollama :latest")
  assert_true(not endpoint.models_equal("org1/model:Q4", "org2/model:Q4"), "models_equal distinguishes orgs")

  -- extract_vision_from_meta
  assert_eq(endpoint.extract_vision_from_meta({ architecture = { input_modalities = { "text", "image" } } }), true, "meta vision true")
  assert_eq(endpoint.extract_vision_from_meta({ architecture = { input_modalities = { "text" } } }), false, "meta vision false")
  assert_eq(endpoint.extract_vision_from_meta({ id = "foo" }), nil, "meta vision nil when absent")

  -- select_active_item: loaded model takes precedence over data[1]
  local cfg = {
    default_model = "pair_coder",
    server = { host = "127.0.0.1", port = 9931 },
    endpoints = {
      ["local"] = { host = "127.0.0.1", port = 9931, type = "llama" },
      pair = { host = "127.0.0.1", port = 9932, type = "openai" },
    },
    models = {
      allrounder = "Nemotron Local",
      pair_coder = "Qwen2.5-Coder PAIR",
      pair_vision = "Inkling PAIR",
    },
    model_config = {
      pair_coder = { endpoint = "pair", model_id = "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M" },
      pair_vision = { endpoint = "pair", model_id = "unsloth/Inkling-2-Mini-GGUF:Q4_K_M" },
    },
  }
  local pair_data_loaded = {
    object = "list",
    data = {
      { id = "bartowski/DeepSeek-Coder-V2-Lite-Instruct-GGUF:Q4_K_M", status = { value = "unloaded" } },
      { id = "unsloth/Inkling-2-Mini-GGUF:Q4_K_M", status = { value = "loaded" }, architecture = { input_modalities = { "text", "image" } } },
    },
  }
  local item, key, load_state, is_pair = endpoint.select_active_item(cfg, { current_model_key = "pair_coder" }, pair_data_loaded, "pair", cfg.endpoints.pair)
  assert_eq(item.id, "unsloth/Inkling-2-Mini-GGUF:Q4_K_M", "select_active_item picks loaded model over data[1]")
  assert_eq(key, "pair_vision", "select_active_item matches config key by model_id")
  assert_eq(load_state, "loaded", "select_active_item returns loaded state")
  assert_true(is_pair, "select_active_item detects pair")

  -- select_active_item: preserves selected on-demand model when all PAIR models are unloaded
  local pair_data_unloaded = {
    object = "list",
    data = {
      { id = "bartowski/DeepSeek-Coder-V2-Lite-Instruct-GGUF:Q4_K_M", status = { value = "unloaded" } },
      { id = "unsloth/Inkling-2-Mini-GGUF:Q4_K_M", status = { value = "unloaded" } },
      { id = "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M", status = { value = "unloaded" } },
    },
  }
  local u_item, u_key, u_state = endpoint.select_active_item(
    cfg,
    { current_model_key = "pair_vision", current_model_id = "unsloth/Inkling-2-Mini-GGUF:Q4_K_M" },
    pair_data_unloaded,
    "pair",
    cfg.endpoints.pair
  )
  assert_eq(u_item.id, "unsloth/Inkling-2-Mini-GGUF:Q4_K_M", "preserves active unloaded PAIR model")
  assert_eq(u_key, "pair_vision", "preserves active key")
  assert_eq(u_state, "unloaded", "reports unloaded state")

  -- select_active_item: works even when config.default_model was overwritten with display string
  local u_item2, u_key2 = endpoint.select_active_item(
    vim.tbl_extend("force", cfg, { default_model = "Qwen2.5-Coder PAIR" }),
    { configured_default_model = "pair_coder" },
    pair_data_unloaded,
    "pair",
    cfg.endpoints.pair
  )
  assert_eq(u_item2.id, "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M", "uses configured_default_model")
  assert_eq(u_key2, "pair_coder", "matches configured_default_model key")

  -- select_active_item: Ollama /api/ps loaded set
  local ollama_data = {
    object = "list",
    data = {
      { id = "llama3:latest" },
      { id = "wizard-vicuna:13b-q4_K_M" },
    },
  }
  local o_item = endpoint.select_active_item(cfg, {}, ollama_data, "pair_ollama", { host = "127.0.0.1", port = 11434, type = "ollama" }, { ["wizard-vicuna:13b-q4_k_m"] = true })
  assert_eq(o_item.id, "wizard-vicuna:13b-q4_K_M", "Ollama /api/ps picks loaded model")
end

-- ============================================================================
-- Part 2: Mock HTTP Server Integration Tests
-- ============================================================================

local mock_script = vim.fn.tempname() .. "_mock_pair.py"
local state_file = vim.fn.tempname() .. "_mock_state.json"
local req_log = vim.fn.tempname() .. "_mock_reqs.jsonl"
local port_file = vim.fn.tempname() .. "_mock_port.txt"

local py_code = [[
import json, sys, threading
from http.server import BaseHTTPRequestHandler, HTTPServer

state_path, req_log_path, port_path = sys.argv[1], sys.argv[2], sys.argv[3]

def read_state():
    with open(state_path) as f:
        return json.load(f)

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_HEAD(self):
        self.send_response(200)
        self.end_headers()
    def do_GET(self):
        if self.path.startswith("/v1/models") or self.path == "/models":
            st = read_state()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps({"object": "list", "data": st["models"]}).encode())
        else:
            self.send_response(404)
            self.end_headers()
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length).decode()
        payload = json.loads(body) if body else {}
        with open(req_log_path, "a") as f:
            f.write(json.dumps({"path": self.path, "payload": payload}) + "\n")
        st = read_state()
        known = {m["id"] for m in st["models"]}
        model_id = payload.get("model")
        if model_id not in known:
            self.send_response(502)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps({"error": {"message": f"unknown model_id: {model_id}"}}).encode())
            return
        if self.path == "/v1/chat/completions":
            resp = {"choices": [{"message": {"role": "assistant", "content": f"mock-chat:{model_id}"}}]}
        elif self.path == "/v1/completions":
            resp = {"choices": [{"text": f"mock-comp:{model_id}"}]}
        else:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(resp).encode())

srv = HTTPServer(("127.0.0.1", 0), Handler)
with open(port_path, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
]]

do
  local f = assert(io.open(mock_script, "w"))
  f:write(py_code)
  f:close()

  local sf = assert(io.open(state_file, "w"))
  sf:write(vim.json.encode({
    models = {
      {
        id = "bartowski/DeepSeek-Coder-V2-Lite-Instruct-GGUF:Q4_K_M",
        status = { value = "unloaded" },
        architecture = { input_modalities = { "text" }, output_modalities = { "text" } },
      },
      {
        id = "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M",
        status = { value = "unloaded" },
        architecture = { input_modalities = { "text" }, output_modalities = { "text" } },
      },
      {
        id = "unsloth/Inkling-2-Mini-GGUF:Q4_K_M",
        status = { value = "unloaded" },
        architecture = { input_modalities = { "text", "image" } },
      },
      {
        id = "dynamic/Cluster-Model-v1.5-Instruct:Q4_K_M",
        status = { value = "unloaded" },
        architecture = { input_modalities = { "text", "image" } },
      },
    },
  }))
  sf:close()
end

local server_job = vim.fn.jobstart({ "python3", mock_script, state_file, req_log, port_file }, { detach = false })
local got_port = vim.wait(3000, function()
  local f = io.open(port_file, "r")
  if not f then return false end
  local content = f:read("*a")
  f:close()
  return tonumber(content) ~= nil
end, 50)
assert_true(got_port, "Mock PAIR server started")

local pf = assert(io.open(port_file, "r"))
local mock_port = tonumber(pf:read("*a"))
pf:close()

local ok_tests, test_err = pcall(function()
  custom_ai.setup({
    server = { host = "127.0.0.1", port = 19999 }, -- unused offline local port
    endpoints = {
      ["local"] = { host = "127.0.0.1", port = 19999, type = "llama" },
      pair = { host = "127.0.0.1", port = mock_port, type = "openai" },
    },
    models = {
      local_all = "Local Allrounder (9931)",
      pair_coder = "Qwen2.5-Coder PAIR Display Name",
      pair_inkling = "Inkling PAIR Display Name",
    },
    scripts = {
      local_all = "true",
    },
    model_config = {
      local_all = { endpoint = "local", temperature = 0.7 },
      pair_coder = {
        endpoint = "pair",
        model_id = "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M",
        temperature = 0.15,
        max_tokens = 2048,
      },
      pair_inkling = {
        endpoint = "pair",
        model_id = "unsloth/Inkling-2-Mini-GGUF:Q4_K_M",
        temperature = 0.65,
      },
    },
    default_model = "pair_coder",
    completion = { enabled = false },
  })

  -- 1. refresh_model detects configured PAIR default when all models are unloaded
  local refreshed = custom_ai.refresh_model()
  assert_eq(refreshed, "Qwen2.5-Coder PAIR Display Name", "refresh_model keeps default unloaded PAIR model")
  assert_eq(custom_ai.current_model_id(), "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M", "current_model_id matches pair_coder")

  -- 2. send_prompt hits mock PAIR server with exact model_id (not display name)
  local chat_reply = nil
  custom_ai.send_prompt("hello PAIR", function(resp) chat_reply = resp end)
  local got_reply = vim.wait(3000, function() return chat_reply ~= nil end, 25)
  assert_true(got_reply, "send_prompt received response from mock PAIR server")
  assert_eq(chat_reply, "mock-chat:bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M", "send_prompt used exact model_id")

  -- 3. switch_model to PAIR vision model (no 8s sleep, updates model_id & vision immediately via metadata)
  local orig_select = vim.ui.select
  vim.ui.select = function(items, _, on_choice)
    local chosen = nil
    for _, item in ipairs(items) do
      if item:find("pair_inkling ", 1, true) then
        chosen = item
        break
      end
    end
    assert_true(chosen ~= nil, "switch_model lists pair_inkling")
    on_choice(chosen)
  end
  custom_ai.switch_model()
  assert_eq(custom_ai.current_model_id(), "unsloth/Inkling-2-Mini-GGUF:Q4_K_M", "switch_model updated current_model_id synchronously")

  -- Open chat and verify header lines + M.chat does not clobber selected unloaded model
  custom_ai.chat()
  vim.wait(300, function() return false end, 50)
  assert_eq(custom_ai.current_model_id(), "unsloth/Inkling-2-Mini-GGUF:Q4_K_M", "chat() preserves selected unloaded PAIR model")
  local chat_buf = vim.api.nvim_get_current_buf()
  local header = vim.api.nvim_buf_get_lines(chat_buf, 0, 5, false)
  assert_true(header[2]:find(tostring(mock_port), 1, true) ~= nil, "chat header shows PAIR endpoint URL")
  assert_true(header[3]:find("unsloth/Inkling-2-Mini-GGUF:Q4_K_M", 1, true) ~= nil, "chat header shows PAIR model_id")
  assert_eq(header[4], "Vision: enabled", "chat header shows Vision: enabled from PAIR input_modalities")

  -- 4. switch_model to dynamic unconfigured PAIR model with /, :, -, .
  vim.ui.select = function(items, _, on_choice)
    local chosen = nil
    for _, item in ipairs(items) do
      if item:find("dynamic/Cluster-Model-v1.5-Instruct:Q4_K_M", 1, true) then
        chosen = item
        break
      end
    end
    assert_true(chosen ~= nil, "switch_model lists dynamic cluster PAIR model")
    on_choice(chosen)
  end
  custom_ai.switch_model()
  assert_eq(custom_ai.current_model_id(), "dynamic/Cluster-Model-v1.5-Instruct:Q4_K_M", "dynamic model_id selected cleanly")

  local dyn_reply = nil
  custom_ai.send_prompt("test dynamic", function(resp) dyn_reply = resp end)
  assert_true(vim.wait(3000, function() return dyn_reply ~= nil end, 25), "dynamic model prompt succeeded")
  assert_eq(dyn_reply, "mock-chat:dynamic/Cluster-Model-v1.5-Instruct:Q4_K_M", "dynamic model prompt sent exact ID")

  -- 5. Completion routes to PAIR /v1/completions with active model_id
  local comp_text, comp_err = nil, nil
  completion.request_completion({ bufnr = vim.api.nvim_create_buf(false, true), cursor = { 1, 0 } }, function(text, err)
    comp_text = text or ""
    comp_err = err
  end)
  assert_true(vim.wait(3000, function() return comp_text ~= nil or comp_err ~= nil end, 25), "completion request settled")
  assert_eq(comp_err, nil, "completion had no error")
  assert_eq(comp_text, "mock-comp:dynamic/Cluster-Model-v1.5-Instruct:Q4_K_M", "completion routed to PAIR with exact model_id")

  -- 6. External model load detection: flip bartowski/Qwen2.5-Coder to loaded
  local sf = assert(io.open(state_file, "w"))
  sf:write(vim.json.encode({
    models = {
      {
        id = "bartowski/DeepSeek-Coder-V2-Lite-Instruct-GGUF:Q4_K_M",
        status = { value = "unloaded" },
        architecture = { input_modalities = { "text" } },
      },
      {
        id = "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M",
        status = { value = "loaded" },
        architecture = { input_modalities = { "text" } },
      },
      {
        id = "unsloth/Inkling-2-Mini-GGUF:Q4_K_M",
        status = { value = "unloaded" },
        architecture = { input_modalities = { "text", "image" } },
      },
    },
  }))
  sf:close()
  local ext_refreshed = custom_ai.refresh_model()
  assert_eq(ext_refreshed, "Qwen2.5-Coder PAIR Display Name", "refresh_model detects externally loaded PAIR model")
  assert_eq(custom_ai.current_model_id(), "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M", "current_model_id switched to externally loaded model")

  -- 7. Queued concurrent send_prompt sends both sequentially without dropping temperature or model_id
  local q1, q2 = nil, nil
  custom_ai.send_prompt("q1", function(r) q1 = r end)
  custom_ai.send_prompt("q2", function(r) q2 = r end)
  assert_true(vim.wait(4000, function() return q1 ~= nil and q2 ~= nil end, 25), "queued prompts both completed")
  assert_eq(q1, "mock-chat:bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M", "q1 ok")
  assert_eq(q2, "mock-chat:bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M", "q2 ok")

  -- 8. Verify logged payloads had exact model_ids and expected temperatures
  local rf = assert(io.open(req_log, "r"))
  local req_lines = {}
  for line in rf:lines() do
    table.insert(req_lines, vim.json.decode(line))
  end
  rf:close()
  assert_true(#req_lines >= 5, "mock server logged all chat/completion requests")
  assert_eq(req_lines[1].payload.model, "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M", "logged req1 model_id")
  assert_eq(req_lines[1].payload.temperature, 0.15, "logged req1 model_config temperature")
  assert_eq(req_lines[#req_lines].payload.temperature, 0.15, "logged queued req temperature preserved")

  -- 9. check_server_on_startup detects PAIR and avoids touching local startup scripts
  local orig_jobstart = vim.fn.jobstart
  local spawned = {}
  vim.fn.jobstart = function(cmd, opts)
    table.insert(spawned, cmd)
    return 999
  end
  custom_ai.check_server_on_startup()
  vim.wait(300, function() return false end, 50)
  assert_eq(custom_ai.current_model_id(), "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M", "check_server_on_startup kept loaded PAIR model")

  -- Switching between PAIR models never spawns bash startup script or blanket pkill
  vim.ui.select = function(items, _, on_choice)
    for _, item in ipairs(items) do
      if item:find("pair_inkling ", 1, true) then
        on_choice(item)
        return
      end
    end
  end
  custom_ai.switch_model()
  vim.wait(200, function() return false end, 50)
  assert_eq(#spawned, 0, "PAIR -> PAIR switch spawns zero local scripts or pkill commands")

  -- Stop local server option uses port-scoped pkill pattern (--port 19999), never blanket pkill llama-server
  vim.ui.select = function(items, _, on_choice)
    for _, item in ipairs(items) do
      if item:find("Stop local server", 1, true) then
        on_choice(item)
        return
      end
    end
  end
  custom_ai.switch_model()
  assert_true(#spawned == 1, "Stop local server triggers single kill_server command")
  local kill_cmd = table.concat(spawned[1], " ")
  assert_true(kill_cmd:find("19999", 1, true) ~= nil, "kill_server scopes pkill to configured local port")

  vim.fn.jobstart = orig_jobstart
  vim.ui.select = orig_select
end)

vim.fn.jobstop(server_job)
os.remove(mock_script)
os.remove(state_file)
os.remove(req_log)
os.remove(port_file)

if not ok_tests then
  io.stderr:write("TEST ERROR: " .. tostring(test_err) .. "\n")
  os.exit(1)
end

-- ============================================================================
-- Part 3: Read-only live PAIR verification (no cold-load inference triggered)
-- ============================================================================
local check_live = vim.system({ "curl", "-s", "-m", "1", "http://127.0.0.1:9932/v1/models" }, { text = true }):wait()
if check_live.code == 0 and check_live.stdout and check_live.stdout:find('"data"', 1, true) then
  local ex_cfg = dofile("custom_ai_config.example.lua")
  ex_cfg.completion = { enabled = false }
  -- Use a model verified present in the live PAIR cluster inventory (not removed cache entries)
  ex_cfg.default_model = "pair_qwen25_coder"
  custom_ai.setup(ex_cfg)
  local live_name = custom_ai.refresh_model()
  assert_eq(custom_ai.current_model_id(), "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF:Q4_K_M", "live PAIR detects pair_qwen25_coder")
  assert_eq(live_name, ex_cfg.models.pair_qwen25_coder, "live PAIR display name matches")

  local orig_select = vim.ui.select
  vim.ui.select = function(items, _, on_choice)
    for _, item in ipairs(items) do
      if item:find("pair_qwen3_8b ", 1, true) then
        on_choice(item)
        return
      end
    end
    error("pair_qwen3_8b not found in switch_model choices")
  end
  custom_ai.switch_model()
  vim.wait(300, function() return false end, 50)
  vim.ui.select = orig_select
  assert_eq(custom_ai.current_model_id(), "Qwen/Qwen3-8B-GGUF:Q4_K_M", "live PAIR switched to pair_qwen3_8b")
  print(string.format("LIVE_PAIR_VERIFIED=true (%d assertions passed)", passed))
else
  print(string.format("LIVE_PAIR_VERIFIED=skipped (%d assertions passed)", passed))
end
