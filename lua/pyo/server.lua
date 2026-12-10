-- Session-bound Python Jupyter kernel server lifecycle and sequential cell queue.

local M = {}

M.job_id = nil
M.running = false
M.python_path = nil

local next_req_id = 0
local stdout_buf = ""
local queues = {} -- norm_path -> list of { bufnr, cell_num, get_code, kernelspec }
local active = {} -- norm_path -> current item
local batch_queues = {} -- norm_path -> list of batch payloads
local batch_active = {} -- norm_path -> boolean
local event_handler = nil

local function plugin_root()
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then
    src = src:sub(2)
  end
  -- .../local/pyo.nvim/lua/pyo/server.lua -> .../local/pyo.nvim
  return vim.fn.fnamemodify(src, ":h:h:h")
end

function M.set_event_handler(fn)
  event_handler = fn
end

local function first_executable(candidates)
  for _, cand in ipairs(candidates) do
    if cand and cand ~= "" and vim.fn.executable(cand) == 1 then
      return cand
    end
  end
  return nil
end

function M.resolve_python(opts)
  opts = opts or {}
  if opts.python_path and opts.python_path ~= "" and vim.fn.executable(opts.python_path) == 1 then
    return opts.python_path
  end

  local data_venv = vim.fn.stdpath("data") .. "/pyo-venv"
  local candidates = {
    data_venv .. "/bin/python",
    data_venv .. "/Scripts/python.exe",
  }

  local venv_env = vim.env.VIRTUAL_ENV
  if venv_env and venv_env ~= "" then
    table.insert(candidates, venv_env .. "/bin/python")
    table.insert(candidates, venv_env .. "/Scripts/python.exe")
  end

  local conda_env = vim.env.CONDA_PREFIX
  if conda_env and conda_env ~= "" then
    table.insert(candidates, conda_env .. "/bin/python")
    table.insert(candidates, conda_env .. "/python.exe")
    table.insert(candidates, conda_env .. "/Scripts/python.exe")
  end

  local found = first_executable(candidates)
  if found then
    return found
  end

  local p3 = vim.fn.exepath("python3")
  if p3 and p3 ~= "" then
    return p3
  end
  local p = vim.fn.exepath("python")
  if p and p ~= "" then
    return p
  end
  return ""
end

local function send_json(tbl)
  if not M.running or not M.job_id then
    return false
  end
  local ok, line = pcall(vim.json.encode, tbl)
  if not ok then
    return false
  end
  vim.fn.chansend(M.job_id, line .. "\n")
  return true
end

local function pump_queue(norm_path)
  if not M.running then
    return
  end
  if active[norm_path] ~= nil then
    return
  end
  local q = queues[norm_path]
  if not q or #q == 0 then
    return
  end
  local item = table.remove(q, 1)
  active[norm_path] = item
  next_req_id = next_req_id + 1
  local code = item.get_code(item.cell_num) or ""
  send_json({
    id = next_req_id,
    cmd = "execute",
    notebook = norm_path,
    cell_num = item.cell_num,
    code = code,
    kernelspec = item.kernelspec,
  })
end

local function pump_batch(norm_path)
  if not M.running or batch_active[norm_path] then
    return
  end
  local bq = batch_queues[norm_path]
  if not bq or #bq == 0 then
    return
  end
  local payload = table.remove(bq, 1)
  batch_active[norm_path] = true
  next_req_id = next_req_id + 1
  payload.id = next_req_id
  send_json(payload)
end

local function handle_line(line)
  if not line or line == "" then
    return
  end
  local ok, ev = pcall(vim.json.decode, line)
  if not ok or type(ev) ~= "table" then
    return
  end

  if ev.event == "shutdown_ok" then
    M.running = false
    return
  end

  if ev.event == "server_error" and ev.error then
    vim.notify("pyo server: " .. tostring(ev.error), vim.log.levels.ERROR)
  elseif ev.event == "server_warn" and ev.message then
    vim.notify(tostring(ev.message), vim.log.levels.WARN)
  elseif ev.event == "status_info" and ev.message then
    vim.notify(tostring(ev.message), vim.log.levels.INFO)
  end

  if event_handler then
    event_handler(ev)
  end

  if ev.event == "batch_done" and ev.notebook then
    local norm = vim.fs.normalize(ev.notebook)
    batch_active[norm] = nil
    pump_batch(norm)
  elseif ev.event == "cell_status" and (ev.status == "ok" or ev.status == "error") and ev.notebook then
    local norm = vim.fs.normalize(ev.notebook)
    active[norm] = nil
    pump_queue(norm)
  end
end

function M.start(opts)
  if M.running and M.job_id then
    vim.notify("pyo: Jupyter server is already running", vim.log.levels.INFO)
    return true
  end

  local py = M.resolve_python(opts)
  if not py or py == "" or vim.fn.executable(py) ~= 1 then
    vim.notify("pyo: Python executable not found for pyo server", vim.log.levels.ERROR)
    return false
  end

  local server_py = plugin_root() .. "/python/pyo_server.py"
  if vim.fn.filereadable(server_py) ~= 1 then
    vim.notify("pyo: missing server script at " .. server_py, vim.log.levels.ERROR)
    return false
  end

  stdout_buf = ""
  M.python_path = py
  local job_opts = {
    detach = true,
    stdout_buffered = false,
    stderr_buffered = false,
    on_stdout = function(_, data, _)
      if not data then
        return
      end
      for i, chunk in ipairs(data) do
        if i == 1 then
          stdout_buf = stdout_buf .. chunk
        else
          local completed = stdout_buf
          stdout_buf = chunk
          if completed ~= "" then
            vim.schedule(function()
              handle_line(completed)
            end)
          end
        end
      end
    end,
    on_stderr = function(_, data, _)
      if not data then
        return
      end
      local msg = vim.trim(table.concat(data, "\n"))
      if msg ~= "" then
        vim.schedule(function()
          vim.notify("pyo server stderr: " .. msg, vim.log.levels.WARN)
        end)
      end
    end,
    on_exit = function(_, code, _)
      vim.schedule(function()
        local was_running = M.running
        M.running = false
        M.job_id = nil
        queues = {}
        active = {}
        batch_queues = {}
        batch_active = {}
        if event_handler then
          event_handler({ event = "server_exited", code = code })
        end
        if was_running and code ~= 0 then
          vim.notify("pyo: Jupyter server exited (code " .. tostring(code) .. ")", vim.log.levels.WARN)
        end
      end)
    end,
  }
  if opts and opts.uv_path and opts.uv_path ~= "" then
    job_opts.env = { PYO_UV_PATH = opts.uv_path }
  end
  local job = vim.fn.jobstart({ py, server_py }, job_opts)

  if job <= 0 then
    vim.notify("pyo: failed to start Jupyter server", vim.log.levels.ERROR)
    return false
  end

  M.job_id = job
  M.running = true
  vim.notify("pyo: Jupyter server started", vim.log.levels.INFO)
  return true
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
        return not M.running
      end, 20)
    end

    if M.job_id == jid then
      pcall(vim.fn.jobstop, jid)
    end
  end

  M.running = false
  M.job_id = nil
  queues = {}
  active = {}
  batch_queues = {}
  batch_active = {}
  if event_handler then
    event_handler({ event = "server_stopped" })
  end
  if not opts.silent then
    vim.notify("pyo: Jupyter server stopped", vim.log.levels.INFO)
  end
  return true
end

function M.enqueue_cells(bufnr, filepath, cell_nums, get_code_fn, kernelspec)
  if not M.running then
    return false, "pyo: Jupyter server not started — run :Jstart first"
  end
  local norm = vim.fs.normalize(filepath)
  queues[norm] = queues[norm] or {}
  for _, n in ipairs(cell_nums) do
    table.insert(queues[norm], {
      bufnr = bufnr,
      cell_num = n,
      get_code = get_code_fn,
      kernelspec = kernelspec,
    })
  end
  pump_queue(norm)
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
    kernelspec = opts.kernelspec,
  })
  pump_batch(norm)
  return true, nil
end

function M.interrupt(filepath)
  if not M.running then
    return false, "pyo: Jupyter server not started — run :Jstart first"
  end
  local norm = vim.fs.normalize(filepath)
  queues[norm] = {}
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

function M.restart(filepath, opts)
  if not M.running then
    return false, "pyo: Jupyter server not started — run :Jstart first"
  end
  opts = opts or {}
  local norm = vim.fs.normalize(filepath)
  queues[norm] = {}
  batch_queues[norm] = {}
  active[norm] = nil
  batch_active[norm] = nil
  local ok = send_json({
    cmd = "restart",
    notebook = norm,
    kernelspec = opts.kernelspec,
  })
  if not ok then
    return false, "pyo: failed to send restart command"
  end
  return true, nil
end

function M.send_comm_update(filepath, comm_id, state)
  if not M.running then
    return false
  end
  return send_json({
    cmd = "comm_update",
    notebook = vim.fs.normalize(filepath),
    comm_id = comm_id,
    state = state,
  })
end

function M.send_comm_custom(filepath, comm_id, content)
  if not M.running then
    return false
  end
  return send_json({
    cmd = "comm_custom",
    notebook = vim.fs.normalize(filepath),
    comm_id = comm_id,
    content = content,
  })
end

return M
