-- Bootstrap / repair stdpath("data")/pyo-venv with python/requirements.txt.

local driver = require("pyo.driver")
local server = require("pyo.server")

local M = {}
local installing = false

local function venv_python(venv_dir)
  if vim.fn.has("win32") == 1 then
    return venv_dir .. "/Scripts/python.exe"
  end
  return venv_dir .. "/bin/python"
end

--- Locate `uv` binary across PATH and standard user/system install locations.
---@param opts? table
---@return string|nil
function M.find_uv(opts)
  opts = opts or {}
  local candidates = {}
  if opts.uv_path and opts.uv_path ~= "" then
    table.insert(candidates, opts.uv_path)
  end
  local p = vim.fn.exepath("uv")
  if p and p ~= "" then
    table.insert(candidates, p)
  end
  local exe = (vim.fn.has("win32") == 1) and "uv.exe" or "uv"
  table.insert(candidates, vim.fn.expand("~/.local/bin/" .. exe))
  table.insert(candidates, vim.fn.expand("~/.cargo/bin/" .. exe))
  table.insert(candidates, "/opt/homebrew/bin/" .. exe)
  table.insert(candidates, "/usr/local/bin/" .. exe)

  for _, cand in ipairs(candidates) do
    if cand and cand ~= "" and vim.fn.executable(cand) == 1 then
      return cand
    end
  end
  return nil
end

local function find_base_python(opts, exclude_dir)
  opts = opts or {}
  local norm_excl = (exclude_dir and exclude_dir ~= "") and vim.fs.normalize(vim.fn.fnamemodify(exclude_dir, ":p")) or nil
  local function allowed(p)
    if not p or p == "" or vim.fn.executable(p) ~= 1 then
      return false
    end
    if norm_excl then
      local norm_p = vim.fs.normalize(vim.fn.fnamemodify(p, ":p"))
      if norm_p == norm_excl or norm_p:sub(1, #norm_excl + 1) == (norm_excl .. "/") then
        return false
      end
    end
    return true
  end

  if allowed(opts.base_python) then
    return opts.base_python
  end
  if allowed(opts.python_path) then
    return opts.python_path
  end
  for _, name in ipairs({ "python3", "python" }) do
    local p = vim.fn.exepath(name)
    if allowed(p) then
      return p
    end
  end
  return nil
end

--- Build argument sequence for creating venv and installing requirements.txt.
---@param opts? table
---@return table[]|nil, string|nil, string|nil
function M.build_plan(opts)
  opts = opts or {}
  local req_file = opts.requirements_file or (server.plugin_root() .. "/python/requirements.txt")
  if vim.fn.filereadable(req_file) ~= 1 then
    return nil, nil, "pyo: missing requirements file at " .. req_file
  end
  local venv_dir = opts.venv_dir or (vim.fn.stdpath("data") .. "/pyo-venv")
  local base_py = find_base_python(opts, opts.force and venv_dir or nil)
  if not base_py then
    return nil, nil, "pyo: Python 3 executable not found (install Python >= 3.10)"
  end
  local venv_py = venv_python(venv_dir)
  local uv = M.find_uv(opts)

  local steps = {}
  if uv then
    table.insert(steps, { uv, "venv", "--seed", "--python", base_py, "--allow-existing", venv_dir })
    table.insert(steps, { uv, "pip", "install", "--python", venv_py, "-r", req_file })
  else
    if opts.force or vim.fn.executable(venv_py) ~= 1 then
      table.insert(steps, { base_py, "-m", "venv", venv_dir })
    end
    table.insert(steps, { venv_py, "-m", "pip", "install", "--upgrade", "pip" })
    table.insert(steps, { venv_py, "-m", "pip", "install", "-r", req_file })
  end
  return steps, venv_dir, nil
end

local function run_steps_sync(steps, venv_dir, on_done)
  for _, cmd in ipairs(steps) do
    local out = vim.fn.system(cmd)
    if vim.v.shell_error ~= 0 then
      local msg = "pyo: :Jinstall failed: " .. vim.trim(out or "")
      vim.notify(msg, vim.log.levels.ERROR)
      if on_done then
        on_done(false, msg)
      end
      return false, msg
    end
  end
  driver.reset()
  local ok_msg = "pyo: installed Python dependencies in " .. venv_dir
  vim.notify(ok_msg, vim.log.levels.INFO)
  if on_done then
    on_done(true, ok_msg)
  end
  return true, ok_msg
end

local function run_steps_async(steps, idx, venv_dir, on_done)
  if idx > #steps then
    installing = false
    driver.reset()
    local ok_msg = "pyo: installed Python dependencies in " .. venv_dir
    vim.notify(ok_msg, vim.log.levels.INFO)
    if on_done then
      on_done(true, ok_msg)
    end
    return
  end

  local out_lines = {}
  local function append_lines(_, data)
    if data then
      for _, line in ipairs(data) do
        if line ~= "" then
          table.insert(out_lines, line)
        end
      end
    end
  end

  local jid = vim.fn.jobstart(steps[idx], {
    stdout_buffered = false,
    stderr_buffered = false,
    on_stdout = append_lines,
    on_stderr = append_lines,
    on_exit = function(_, code)
      vim.schedule(function()
        if code ~= 0 then
          installing = false
          local msg = "pyo: :Jinstall failed (" .. table.concat(steps[idx], " ") .. "): "
            .. table.concat(out_lines, "\n")
          vim.notify(msg, vim.log.levels.ERROR)
          if on_done then
            on_done(false, msg)
          end
          return
        end
        run_steps_async(steps, idx + 1, venv_dir, on_done)
      end)
    end,
  })
  if jid <= 0 then
    installing = false
    local msg = "pyo: failed to spawn installer step: " .. table.concat(steps[idx], " ")
    vim.notify(msg, vim.log.levels.ERROR)
    if on_done then
      on_done(false, msg)
    end
  end
end

--- Create or update stdpath("data")/pyo-venv with python/requirements.txt.
---@param opts? table { force?: boolean, sync?: boolean, uv_path?: string, base_python?: string, venv_dir?: string, on_done?: function }
---@return boolean, string|nil
function M.install(opts)
  opts = opts or {}
  if installing then
    local msg = "pyo: :Jinstall is already in progress"
    vim.notify(msg, vim.log.levels.WARN)
    return false, msg
  end

  local steps, resolved_dir, err = M.build_plan(opts)
  if not steps then
    vim.notify(err, vim.log.levels.ERROR)
    if opts.on_done then
      opts.on_done(false, err)
    end
    return false, err
  end

  if opts.force and vim.fn.isdirectory(resolved_dir) == 1 then
    driver.stop()
    server.stop({ silent = true })
    if vim.fn.delete(resolved_dir, "rf") ~= 0 then
      local msg = "pyo: failed to remove existing environment directory: " .. resolved_dir
      vim.notify(msg, vim.log.levels.ERROR)
      if opts.on_done then
        opts.on_done(false, msg)
      end
      return false, msg
    end
  end

  local headless = (#vim.api.nvim_list_uis() == 0)
  vim.notify("pyo: installing Python dependencies into " .. resolved_dir .. "...", vim.log.levels.INFO)
  if opts.sync or headless then
    return run_steps_sync(steps, resolved_dir, opts.on_done)
  end

  installing = true
  run_steps_async(steps, 1, resolved_dir, opts.on_done)
  return true, nil
end

return M
