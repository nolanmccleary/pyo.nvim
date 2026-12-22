-- Session-bound Python Jupyter kernel server lifecycle and sequential cell queue.

local util = require("pyo.util")

local M = {}
local uv = vim.uv

M.job_id = nil
M.running = false
M.python_path = nil

local next_req_id = 0
local batch_queues = {} -- norm_path -> list of batch payloads
local batch_active = {} -- norm_path -> req_id
local active_venvs = {} -- canon_root -> { python, venv_dir, repo_root }
local event_handler = nil

function M.plugin_root()
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then
    src = src:sub(2)
  end
  -- .../local/pyo.nvim/lua/pyo/server.lua -> .../local/pyo.nvim
  return vim.fn.fnamemodify(src, ":p:h:h:h")
end

function M.set_event_handler(fn)
  event_handler = fn
end

function M._first_executable(first, ...)
  local list = (type(first) == "table") and first or { first, ... }
  for _, cand in ipairs(list) do
    if cand and cand ~= "" and vim.fn.executable(cand) == 1 then
      return cand
    end
  end
  return nil
end

function M.resolve_python(opts)
  opts = opts or {}
  local direct = M._first_executable(opts.python_path)
  if direct then
    return direct
  end

  local candidates = {}
  local function add_env(dir, include_root)
    if dir and dir ~= "" then
      table.insert(candidates, dir .. "/bin/python")
      if include_root then
        table.insert(candidates, dir .. "/python.exe")
      end
      table.insert(candidates, dir .. "/Scripts/python.exe")
    end
  end

  add_env(vim.fn.stdpath("data") .. "/pyo-venv", false)
  add_env(vim.env.VIRTUAL_ENV, false)
  add_env(vim.env.CONDA_PREFIX, true)

  local found = M._first_executable(candidates)
  if found then
    return found
  end
  local p3 = vim.fn.exepath("python3")
  if p3 and p3 ~= "" then
    return p3
  end
  local p = vim.fn.exepath("python")
  return (p and p ~= "") and p or ""
end

function M._send_json(jid, tbl)
  if not jid then
    return false
  end
  local ok, line = pcall(vim.json.encode, tbl)
  if not ok then
    return false
  end
  local sent_ok = pcall(vim.api.nvim_chan_send, jid, line .. "\n")
  return sent_ok
end

local function send_json(tbl)
  return M.running and M._send_json(M.job_id, tbl)
end

function M._make_line_reader(get_jid, is_active, on_line)
  local buf = ""
  local function on_data(jid, data, _)
    local cur_jid = get_jid()
    if not data or (cur_jid ~= nil and jid ~= cur_jid) then
      return
    end
    for i, chunk in ipairs(data) do
      if i == 1 then
        buf = buf .. chunk
      else
        local completed = buf
        buf = chunk
        if completed ~= "" then
          vim.schedule(function()
            if is_active(jid) then
              on_line(completed)
            end
          end)
        end
      end
    end
  end
  local function take_buf()
    local rem = buf
    buf = ""
    return rem
  end
  return on_data, take_buf
end

local function pump_batch(norm_path)
  if not M.running or batch_active[norm_path] ~= nil then
    return true
  end
  local bq = batch_queues[norm_path]
  if not bq or #bq == 0 then
    return true
  end
  local payload = table.remove(bq, 1)
  next_req_id = next_req_id + 1
  payload.id = next_req_id
  batch_active[norm_path] = payload.id
  if not send_json(payload) then
    batch_active[norm_path] = nil
    return false
  end
  return true
end

local function handle_line(line)
  if not line or line == "" then
    return
  end
  local ok, ev = pcall(vim.json.decode, line, { luanil = { object = true } })
  if not ok or type(ev) ~= "table" then
    return
  end

  if ev.event == "shutdown_ok" then
    M.running = false
    return
  end

  if ev.event == "server_error" and ev.error then
    vim.notify("pyo server: " .. tostring(ev.error), vim.log.levels.ERROR)
    if ev.id ~= nil then
      for norm, aid in pairs(batch_active) do
        if aid == ev.id then
          batch_active[norm] = nil
          pump_batch(norm)
          break
        end
      end
    end
  elseif ev.event == "server_warn" and ev.message then
    vim.notify(tostring(ev.message), vim.log.levels.WARN)
  elseif ev.event == "status_info" and ev.message then
    vim.notify(tostring(ev.message), vim.log.levels.INFO)
  elseif ev.event == "install_done" then
    if ev.ok and ev.message then
      vim.notify(tostring(ev.message), vim.log.levels.INFO)
    elseif not ev.ok then
      vim.notify(tostring(ev.error or ev.message or "pyo: package install failed"), vim.log.levels.ERROR)
    end
  elseif ev.event == "root_prepared" then
    if ev.ok == false and ev.error then
      vim.notify("pyo: cache setup failed: " .. tostring(ev.error), vim.log.levels.WARN)
    end
  end

  if ev.event == "ephemeral_venv_ready"
    and type(ev.repo_root) == "string" and ev.repo_root ~= ""
    and type(ev.python) == "string" and ev.python ~= "" then
    local real_root = uv.fs_realpath(ev.repo_root) or ev.repo_root
    local canon_root = vim.fs.normalize(real_root)
    active_venvs[canon_root] = {
      python = ev.python,
      venv_dir = ev.venv_dir,
      repo_root = canon_root,
    }
  end

  if event_handler then
    event_handler(ev)
  end

  if ev.event == "batch_done" and ev.notebook then
    local norm = vim.fs.normalize(ev.notebook)
    if batch_active[norm] == nil or ev.id == nil or batch_active[norm] == ev.id then
      batch_active[norm] = nil
      pump_batch(norm)
    end
  end
end

function M.cache_dir(opts)
  if opts and type(opts.cache_dir) == "string" and opts.cache_dir ~= "" then
    local p = vim.fn.fnamemodify(vim.fn.expand(opts.cache_dir), ":p")
    return (#p > 1) and p:gsub("/+$", "") or p
  end
  return vim.fn.stdpath("cache") .. "/pyo"
end

function M.find_repo_root(path)
  local abs = vim.fn.fnamemodify((path and path ~= "") and path or vim.fn.getcwd(), ":p")
  abs = (#abs > 1) and abs:gsub("/+$", "") or abs
  local st = uv.fs_stat(abs)
  local start_dir = (st and st.type == "directory") and abs or vim.fn.fnamemodify(abs, ":h")
  start_dir = (#start_dir > 1) and start_dir:gsub("/+$", "") or start_dir
  local root = vim.fs.root(start_dir, ".git")
    or vim.fs.root(start_dir, { "requirements.txt", "pyproject.toml" })
    or start_dir
  local real = uv.fs_realpath(root) or root
  return vim.fs.normalize(real)
end

local function read_venv_cache_map(opts)
  local f = io.open(M.cache_dir(opts) .. "/venv_cache.json", "rb")
  if not f then
    return nil
  end
  local raw = f:read("*a") or ""
  f:close()
  local ok_json, cache_map = pcall(vim.json.decode, raw)
  return (ok_json and type(cache_map) == "table") and cache_map or nil
end

local function valid_cached_entry(entry)
  return type(entry) == "table"
    and type(entry.venv_dir) == "string" and entry.venv_dir ~= ""
    and type(entry.python) == "string" and entry.python ~= ""
    and vim.fn.isdirectory(entry.venv_dir) == 1
    and vim.fn.executable(entry.python) == 1
end

--- Return active or persisted session venv metadata ({ python, venv_dir, repo_root }) for target_path.
---@param target_path? string
---@param opts? table { cache?: boolean, cache_dir?: string }
---@return table|nil
function M.get_venv_for_path(target_path, opts)
  local canon_root = M.find_repo_root(target_path)
  local act = active_venvs[canon_root]
  if act and type(act.python) == "string" and act.python ~= "" and vim.fn.executable(act.python) == 1 then
    return { python = act.python, venv_dir = act.venv_dir, repo_root = canon_root }
  end
  if opts and opts.cache == true then
    local cache_map = read_venv_cache_map(opts)
    local entry = cache_map and cache_map[canon_root] or nil
    if valid_cached_entry(entry) then
      return { python = entry.python, venv_dir = entry.venv_dir, repo_root = canon_root }
    end
  end
  return nil
end

function M.start(opts)
  if M.running and M.job_id then
    if opts and opts.cache == true and opts.target_path then
      send_json({
        cmd = "prepare_root",
        notebook = vim.fs.normalize(opts.target_path),
      })
    end
    if not (opts and opts.silent) then
      vim.notify("pyo: Jupyter server is already running", vim.log.levels.INFO)
    end
    return true
  end

  local py = M.resolve_python(opts)
  if not py or py == "" or vim.fn.executable(py) ~= 1 then
    vim.notify("pyo: Python executable not found for pyo server", vim.log.levels.ERROR)
    return false
  end

  local server_py = M.plugin_root() .. "/python/pyo_server.py"
  if vim.fn.filereadable(server_py) ~= 1 then
    vim.notify("pyo: missing server script at " .. server_py, vim.log.levels.ERROR)
    return false
  end

  M.python_path = py
  local is_active = function(jid)
    return M.running and M.job_id == jid
  end
  local on_stdout = M._make_line_reader(function() return M.job_id end, is_active, handle_line)
  local on_stderr, take_err = M._make_line_reader(function() return M.job_id end, is_active, function(line)
    local msg = vim.trim(line)
    if msg ~= "" then
      vim.notify("pyo server stderr: " .. msg, vim.log.levels.WARN)
    end
  end)
  local job_opts = {
    detach = true,
    stdout_buffered = false,
    stderr_buffered = false,
    on_stdout = on_stdout,
    on_stderr = on_stderr,
    on_exit = function(jid, code, _)
      vim.schedule(function()
        if M.job_id ~= jid then
          return
        end
        local trailing_err = vim.trim(take_err())
        if M.running and trailing_err ~= "" then
          vim.notify("pyo server stderr: " .. trailing_err, vim.log.levels.WARN)
        end
        local was_running = M.running
        M.running = false
        M.job_id = nil
        batch_queues = {}
        batch_active = {}
        active_venvs = {}
        if event_handler then
          event_handler({ event = "server_exited", code = code })
        end
        if was_running and code ~= 0 then
          vim.notify("pyo: Jupyter server exited (code " .. tostring(code) .. ")", vim.log.levels.WARN)
        end
      end)
    end,
  }
  local job_env = {
    PYO_CACHE_ENABLED = (opts and opts.cache == true) and "1" or "0",
    PYO_CACHE_DIR = M.cache_dir(opts),
  }
  if opts and opts.uv_path and opts.uv_path ~= "" then
    job_env.PYO_UV_PATH = opts.uv_path
  end
  if opts and (opts.requirements_file == false or opts.requirements_file == "") then
    job_env.PYO_REQUIREMENTS_FILE = ""
  elseif opts and type(opts.requirements_file) == "string" then
    job_env.PYO_REQUIREMENTS_FILE = opts.requirements_file
  end
  job_opts.env = job_env
  local spawned_job = vim.fn.jobstart({ py, server_py }, job_opts)

  if spawned_job <= 0 then
    vim.notify("pyo: failed to start Jupyter server", vim.log.levels.ERROR)
    return false
  end

  M.job_id = spawned_job
  M.running = true
  if opts and opts.cache == true then
    local target = (opts.target_path and opts.target_path ~= "") and opts.target_path or vim.fn.getcwd()
    send_json({
      cmd = "prepare_root",
      notebook = vim.fs.normalize(target),
    })
  end
  if not (opts and opts.silent) then
    vim.notify("pyo: Jupyter server started", vim.log.levels.INFO)
  end
  return true
end

function M.clear_cache(target_path, opts)
  if not (opts and opts.cache == true) then
    return false, "pyo: cache is disabled (set cache = true to use :Jclear)"
  end
  local canon_root = M.find_repo_root(target_path)
  local cdir = M.cache_dir(opts)
  local map_path = cdir .. "/venv_cache.json"
  local venvs_dir = vim.fs.normalize(cdir .. "/venvs")

  local cache_map = read_venv_cache_map(opts)
  if not cache_map then
    return false, "pyo: no valid cached environment for " .. canon_root
  end

  local entry = cache_map[canon_root]
  if not valid_cached_entry(entry) then
    return false, "pyo: no valid cached environment for " .. canon_root
  end

  if M.running then
    M.stop({ silent = true })
  end

  local real_venvs = uv.fs_realpath(venvs_dir) or venvs_dir
  local real_entry = uv.fs_realpath(entry.venv_dir) or entry.venv_dir
  if real_entry:sub(1, #real_venvs + 1) == (real_venvs .. "/") then
    vim.fn.delete(entry.venv_dir, "rf")
  end

  cache_map[canon_root] = nil
  local payload = (next(cache_map) == nil) and vim.empty_dict() or cache_map
  local ok_enc, encoded = pcall(vim.json.encode, payload)
  if ok_enc then
    local ok_w, werr = util.atomic_write(map_path, encoded .. "\n")
    if not ok_w then
      return false, "pyo: failed updating cache map: " .. tostring(werr)
    end
  end

  return true, "pyo: stopped server and cleared cached venv for " .. canon_root
end

function M.stop(opts)
  opts = opts or {}
  if not M.running or not M.job_id then
    if not opts.silent then
      vim.notify("pyo: Jupyter server is not running", vim.log.levels.INFO)
    end
    return false
  end

  local jid = M.job_id
  send_json({ cmd = "shutdown" })
  pcall(vim.fn.chanclose, jid, "stdin")

  if not opts.detach_cleanup then
    if not opts.immediate then
      vim.wait(3000, function()
        return M.job_id ~= jid
      end, 20)
    end

    if M.job_id == jid then
      pcall(vim.fn.jobstop, jid)
    end
  end

  if M.job_id == jid or M.job_id == nil then
    M.running = false
    M.job_id = nil
    batch_queues = {}
    batch_active = {}
    active_venvs = {}
  end
  if event_handler then
    event_handler({ event = "server_stopped" })
  end
  if not opts.silent then
    vim.notify("pyo: Jupyter server stopped", vim.log.levels.INFO)
  end
  return true
end

function M.install_packages(target_path, packages, req_files)
  if not M.running then
    return false, "pyo: Jupyter server not started — run :Jstart first"
  end
  next_req_id = next_req_id + 1
  local norm = vim.fs.normalize(target_path or vim.fn.getcwd())
  local ok = send_json({
    id = next_req_id,
    cmd = "install_packages",
    notebook = norm,
    packages = packages or {},
    req_files = req_files or {},
  })
  if not ok then
    return false, "pyo: failed to send install command to Jupyter server"
  end
  return true, nil
end

function M.execute_batch(_bufnr, filepath, targets, all_cells, opts)
  if not M.running then
    return false, "pyo: Jupyter server not started — run :Jstart first"
  end
  opts = opts or {}
  local norm = vim.fs.normalize(filepath)
  batch_queues[norm] = batch_queues[norm] or {}
  table.insert(batch_queues[norm], {
    cmd = "execute_batch",
    notebook = norm,
    targets = targets,
    all_cells = all_cells,
    resolve_deps = opts.resolve_deps ~= false,
    stop_on_error = opts.stop_on_error ~= false,
    auto_install = opts.auto_install == true,
  })
  if not pump_batch(norm) then
    return false, "pyo: failed to send batch to Jupyter server"
  end
  return true, nil
end

function M.interrupt(filepath)
  if not M.running then
    return false, "pyo: Jupyter server not started — run :Jstart first"
  end
  local norm = vim.fs.normalize(filepath)
  batch_queues[norm] = {}
  local ok = send_json({
    cmd = "interrupt",
    notebook = norm,
  })
  if not ok then
    return false, "pyo: failed to send interrupt command"
  end
  return true, nil
end

function M.restart(filepath)
  if not M.running then
    return false, "pyo: Jupyter server not started — run :Jstart first"
  end
  local norm = vim.fs.normalize(filepath)
  batch_queues[norm] = {}
  batch_active[norm] = nil
  local ok = send_json({
    cmd = "restart",
    notebook = norm,
  })
  if not ok then
    return false, "pyo: failed to send restart command"
  end
  return true, nil
end

local function send_comm(filepath, cmd, comm_id, extra_key, extra_val)
  return M.running and send_json({
    cmd = cmd,
    notebook = vim.fs.normalize(filepath),
    comm_id = comm_id,
    [extra_key] = extra_val,
  })
end

function M.send_comm_update(filepath, comm_id, state)
  return send_comm(filepath, "comm_update", comm_id, "state", state)
end

function M.send_comm_custom(filepath, comm_id, content)
  return send_comm(filepath, "comm_custom", comm_id, "content", content)
end

function M.send_input_reply(filepath, input_id, value)
  if not M.running or type(filepath) ~= "string" or filepath == "" then
    return false
  end
  return send_json({
    cmd = "input_reply",
    notebook = vim.fs.normalize(filepath),
    input_id = tostring(input_id or ""),
    value = tostring(value or ""),
  })
end

return M
