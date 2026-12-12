-- Bootstrap / repair stdpath("data")/pyo-venv with python/requirements.txt.

local driver = require("pyo.driver")
local server = require("pyo.server")

local M = {}
local installing = false

--- Locate `uv` binary across PATH and standard user/system install locations.
---@param opts? table
---@return string|nil
function M.find_uv(opts)
  opts = opts or {}
  local exe = (vim.fn.has("win32") == 1) and "uv.exe" or "uv"
  return server._first_executable(
    opts.uv_path or "",
    vim.fn.exepath("uv") or "",
    vim.fn.expand("~/.local/bin/" .. exe),
    vim.fn.expand("~/.cargo/bin/" .. exe),
    "/opt/homebrew/bin/" .. exe,
    "/usr/local/bin/" .. exe
  )
end

local function find_base_python(opts, exclude_dir)
  opts = opts or {}
  local norm_excl = (exclude_dir and exclude_dir ~= "") and vim.fs.normalize(vim.fn.fnamemodify(exclude_dir, ":p")) or nil
  local cands = {}
  local function push(p)
    if not p or p == "" then
      return
    end
    if norm_excl then
      local norm_p = vim.fs.normalize(vim.fn.fnamemodify(p, ":p"))
      if norm_p == norm_excl or norm_p:sub(1, #norm_excl + 1) == (norm_excl .. "/") then
        return
      end
    end
    table.insert(cands, p)
  end
  push(opts.base_python)
  push(opts.python_path)
  push(vim.fn.exepath("python3"))
  push(vim.fn.exepath("python"))
  return server._first_executable(cands)
end

--- Build argument sequence for creating venv and installing requirements.txt.
---@param opts? table
---@return table[]|nil, string|nil, string|nil
function M.build_plan(opts)
  opts = opts or {}
  local req_file = opts.plugin_requirements_file or (server.plugin_root() .. "/python/requirements.txt")
  if vim.fn.filereadable(req_file) ~= 1 then
    return nil, nil, "pyo: missing requirements file at " .. req_file
  end
  local venv_dir = opts.venv_dir or (vim.fn.stdpath("data") .. "/pyo-venv")
  local base_py = find_base_python(opts, opts.force and venv_dir or nil)
  if not base_py then
    return nil, nil, "pyo: Python 3 executable not found (install Python >= 3.10)"
  end
  local venv_py = venv_dir .. (vim.fn.has("win32") == 1 and "/Scripts/python.exe" or "/bin/python")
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

local function finish(ok, msg, on_done)
  vim.notify(msg, ok and vim.log.levels.INFO or vim.log.levels.ERROR)
  if on_done then
    on_done(ok, msg)
  end
  return ok, msg
end

local function run_steps_sync(steps, venv_dir, on_done)
  for _, cmd in ipairs(steps) do
    local res = vim.system(cmd, { text = true }):wait()
    if res.code ~= 0 then
      local out = vim.trim((res.stderr or "") .. "\n" .. (res.stdout or ""))
      return finish(false, "pyo: :Jinstall failed: " .. out, on_done)
    end
  end
  driver.reset()
  return finish(true, "pyo: installed Python dependencies in " .. venv_dir, on_done)
end

local function run_steps_async(steps, idx, venv_dir, on_done)
  if idx > #steps then
    installing = false
    driver.reset()
    finish(true, "pyo: installed Python dependencies in " .. venv_dir, on_done)
    return
  end

  local ok_spawn = pcall(vim.system, steps[idx], { text = true }, vim.schedule_wrap(function(res)
    if not res or res.code ~= 0 then
      installing = false
      local out = vim.trim(((res and res.stderr) or "") .. "\n" .. ((res and res.stdout) or ""))
      finish(false, "pyo: :Jinstall failed (" .. table.concat(steps[idx], " ") .. "): " .. out, on_done)
      return
    end
    run_steps_async(steps, idx + 1, venv_dir, on_done)
  end))
  if not ok_spawn then
    installing = false
    finish(false, "pyo: failed to spawn installer step: " .. table.concat(steps[idx], " "), on_done)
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
    return finish(false, err, opts.on_done)
  end

  if opts.force and vim.fn.isdirectory(resolved_dir) == 1 then
    driver.stop()
    server.stop({ silent = true })
    if vim.fn.delete(resolved_dir, "rf") ~= 0 then
      return finish(false, "pyo: failed to remove existing environment directory: " .. resolved_dir, opts.on_done)
    end
  end

  vim.notify("pyo: installing Python dependencies into " .. resolved_dir .. "...", vim.log.levels.INFO)
  if opts.sync or (#vim.api.nvim_list_uis() == 0) then
    return run_steps_sync(steps, resolved_dir, opts.on_done)
  end

  installing = true
  run_steps_async(steps, 1, resolved_dir, opts.on_done)
  return true, nil
end

return M
