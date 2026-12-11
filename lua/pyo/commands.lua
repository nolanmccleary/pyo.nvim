-- Official user commands (:Jstart, :Jstop, :Jinterrupt, :Jrestart, :Jr, :Ja, :Jview, :Jsl, :Jf, :Jinstall).

local buffer = require("pyo.buffer")
local fonts = require("pyo.fonts")
local notebook = require("pyo.notebook")
local server = require("pyo.server")

local M = {}

local function get_kernelspec_name(nb)
  local ks = nb.metadata and nb.metadata.kernelspec
  if type(ks) == "table" and type(ks.name) == "string" and ks.name ~= "" then
    return ks.name
  end
  return nil
end

local function collect_code_cells(nb)
  local map = {}
  for _, cell in ipairs(nb.cells or {}) do
    if cell.cell_type == "code" and cell.code_num then
      map[tostring(cell.code_num)] = cell.source or ""
    end
  end
  return map
end

function M.start(opts)
  return server.start(opts)
end

function M.stop(opts)
  return server.stop(opts)
end

--- Interrupt the kernel bound to the current .ipynb notebook.
---@return boolean, string|nil
function M.interrupt()
  local bufnr, state_or_err = buffer.get_target_notebook()
  if not bufnr then
    vim.notify(state_or_err, vim.log.levels.ERROR)
    return false, state_or_err
  end
  local ok, err = server.interrupt(state_or_err.filepath)
  if not ok then
    vim.notify(err, vim.log.levels.ERROR)
    return false, err
  end
  return true, nil
end

--- Restart the kernel bound to the current .ipynb notebook (preserves session venv).
---@return boolean, string|nil
function M.restart()
  local bufnr, state_or_err = buffer.get_target_notebook()
  if not bufnr then
    vim.notify(state_or_err, vim.log.levels.ERROR)
    return false, state_or_err
  end
  local state = state_or_err
  local ok, err = server.restart(state.filepath, {
    kernelspec = get_kernelspec_name(state.nb),
  })
  if not ok then
    vim.notify(err, vim.log.levels.ERROR)
    return false, err
  end
  return true, nil
end

local function ensure_server_running()
  if server.running then
    return true, nil
  end
  local opts = buffer.opts or {}
  if opts.auto_start == "on_command" then
    local started = server.start(opts)
    if started then
      return true, nil
    end
    return false, "pyo: failed to auto-start Jupyter server"
  end
  local msg = "pyo: Jupyter server not started — run :Jstart first"
  vim.notify(msg, vim.log.levels.ERROR)
  return false, msg
end

--- Run a single code cell or range (e.g. "1", "1-3", "3-1") on target .ipynb.
--- Resolves unexecuted/edited prerequisite cells unless opts.bang or explicit reverse range.
---@param arg string
---@param opts? table { bang?: boolean }
---@return boolean, string|nil
function M.run_range(arg, opts)
  opts = opts or {}
  local bufnr, state_or_err = buffer.get_target_notebook()
  if not bufnr then
    vim.notify(state_or_err, vim.log.levels.ERROR)
    return false, state_or_err
  end
  local state = state_or_err

  local srv_ok, srv_err = ensure_server_running()
  if not srv_ok then
    return false, srv_err
  end

  buffer.sync_from_plaintext(bufnr)

  local count = notebook.code_cell_count(state.nb)
  local cell_nums, perr = notebook.parse_range(arg, count)
  if not cell_nums then
    vim.notify(perr, vim.log.levels.ERROR)
    return false, perr
  end

  local is_reverse = (#cell_nums > 1 and cell_nums[1] > cell_nums[#cell_nums])
  local resolve_deps = (not opts.bang) and (not is_reverse)

  local ok, err = server.execute_batch(
    bufnr,
    state.filepath,
    cell_nums,
    collect_code_cells(state.nb),
    {
      resolve_deps = resolve_deps,
      stop_on_error = true,
      kernelspec = get_kernelspec_name(state.nb),
    }
  )
  if not ok then
    vim.notify(err, vim.log.levels.ERROR)
    return false, err
  end
  return true, nil
end

--- Run all code cells in target .ipynb in order 1..N.
---@return boolean, string|nil
function M.run_all()
  local bufnr, state_or_err = buffer.get_target_notebook()
  if not bufnr then
    vim.notify(state_or_err, vim.log.levels.ERROR)
    return false, state_or_err
  end
  local state = state_or_err

  local srv_ok, srv_err = ensure_server_running()
  if not srv_ok then
    return false, srv_err
  end

  buffer.sync_from_plaintext(bufnr)

  local count = notebook.code_cell_count(state.nb)
  if count <= 0 then
    local msg = "pyo: notebook has no code cells"
    vim.notify(msg, vim.log.levels.WARN)
    return false, msg
  end

  local cell_nums = {}
  for i = 1, count do
    cell_nums[i] = i
  end

  local ok, err = server.execute_batch(
    bufnr,
    state.filepath,
    cell_nums,
    collect_code_cells(state.nb),
    {
      resolve_deps = false,
      stop_on_error = false,
      kernelspec = get_kernelspec_name(state.nb),
    }
  )
  if not ok then
    vim.notify(err, vim.log.levels.ERROR)
    return false, err
  end
  return true, nil
end

function M.toggle_view()
  local bufnr, err = buffer.get_target_viewable()
  if not bufnr then
    vim.notify(err, vim.log.levels.ERROR)
    return false, err
  end
  buffer.toggle_view(bufnr)
  return true, nil
end

local function fmt_bounds()
  local min_s, max_s = buffer.get_latex_bounds()
  return string.format("%.2g-%.2g", min_s, max_s)
end

local function parse_latex_scale(raw)
  local val = tonumber(raw)
  local min_s, max_s = buffer.get_latex_bounds()
  if not val or val ~= val or val < min_s or val > max_s then
    return nil
  end
  return val
end

--- Set session default LaTeX scale (:Jsl <size>) or per-block override (:Jsl <index> <size>).
---@param args_str string|nil
---@return boolean, string|nil
function M.set_latex_scale(args_str)
  local trimmed = vim.trim(tostring(args_str or ""))
  local bounds = fmt_bounds()
  if trimmed == "" then
    vim.notify(
      string.format("pyo: LaTeX default scale = %.2f (range %s)", buffer.get_latex_scale(), bounds),
      vim.log.levels.INFO
    )
    return true, nil
  end

  local parts = vim.split(trimmed, "%s+", { trimempty = true })
  if #parts == 1 then
    local size = parse_latex_scale(parts[1])
    if not size then
      local msg = string.format("pyo: invalid LaTeX size '%s' (must be %s)", parts[1], bounds)
      vim.notify(msg, vim.log.levels.ERROR)
      return false, msg
    end
    buffer.set_latex_scale(size)
    vim.notify(string.format("pyo: LaTeX default scale set to %.2f", size), vim.log.levels.INFO)
    return true, nil
  elseif #parts == 2 then
    if not parts[1]:match("^%d+$") then
      local msg = "pyo: invalid LaTeX index '" .. parts[1] .. "' (expected positive integer)"
      vim.notify(msg, vim.log.levels.ERROR)
      return false, msg
    end
    local idx = tonumber(parts[1])
    local size = parse_latex_scale(parts[2])
    if not size then
      local msg = string.format("pyo: invalid LaTeX size '%s' (must be %s)", parts[2], bounds)
      vim.notify(msg, vim.log.levels.ERROR)
      return false, msg
    end
    local bufnr, err = buffer.get_target_viewable()
    if not bufnr then
      vim.notify(err, vim.log.levels.ERROR)
      return false, err
    end
    local ok, berr = buffer.set_latex_block_scale(bufnr, idx, size)
    if not ok then
      vim.notify(berr, vim.log.levels.ERROR)
      return false, berr
    end
    vim.notify(string.format("pyo: LaTeX [%d] scale set to %.2f", idx, size), vim.log.levels.INFO)
    return true, nil
  end

  local msg = string.format("pyo: usage: :Jsl <size> | :Jsl <index> <size> (size in %s)", bounds)
  vim.notify(msg, vim.log.levels.ERROR)
  return false, msg
end

--- Open interactive font picker (:Jf) or select a font directly (:Jf <name|reset>).
---@param args_str? string
---@param on_done? function(ok: boolean, res_or_err: table|string)
function M.select_font(args_str, on_done)
  local trimmed = vim.trim(args_str or "")
  if trimmed == "" then
    fonts.open_picker(function(active)
      buffer.rerender_visible()
      vim.notify("pyo: renderer font set to " .. tostring(active.name), vim.log.levels.INFO)
      if on_done then
        on_done(true, active)
      end
    end)
    return true, nil
  end

  fonts.select_by_name(trimmed, function(ok, res_or_err)
    if not ok then
      vim.notify(tostring(res_or_err), vim.log.levels.ERROR)
      if on_done then
        on_done(false, res_or_err)
      end
      return
    end
    buffer.rerender_visible()
    vim.notify("pyo: renderer font set to " .. tostring(res_or_err.name), vim.log.levels.INFO)
    if on_done then
      on_done(true, res_or_err)
    end
  end)
  return true, nil
end

--- Handle :Jinstall [packages... | -<requirements.txt>] or bare :Jinstall[!].
---@param fargs_or_str string[]|string|nil
---@param opts? table { bang?: boolean }
---@return boolean, string|nil
function M.install_args(fargs_or_str, opts)
  opts = opts or {}
  local args
  if type(fargs_or_str) == "table" then
    args = fargs_or_str
  elseif type(fargs_or_str) == "string" then
    args = vim.split(vim.trim(fargs_or_str), "%s+", { trimempty = true })
  else
    args = {}
  end

  if #args == 0 or (#args == 1 and args[1] == "--sync") then
    local install = require("pyo.install")
    return install.install(vim.tbl_extend("force", buffer.opts or {}, {
      force = opts.bang == true,
      sync = (args[1] == "--sync"),
    }))
  end

  local ok_nb, nb_state = buffer.get_target_notebook()
  local target_nb = (ok_nb and type(nb_state) == "table") and nb_state or nil
  local base_dir = (target_nb and target_nb.filepath)
    and vim.fn.fnamemodify(target_nb.filepath, ":p:h")
    or vim.fn.getcwd()
  local uv = vim.uv or vim.loop

  local function resolve_req_file(raw_req)
    local expanded = vim.fn.expand(raw_req)
    local is_abs = expanded:sub(1, 1) == "/" or expanded:match("^%a:[/\\]") ~= nil
    local abs_req = vim.fn.fnamemodify(is_abs and expanded or (base_dir .. "/" .. expanded), ":p")
    local st_fs = (uv and uv.fs_stat) and uv.fs_stat(abs_req) or nil
    if not st_fs or st_fs.type == "directory" then
      local msg = "pyo: requirements file not found: " .. abs_req
      vim.notify(msg, vim.log.levels.ERROR)
      return nil, msg
    end
    return abs_req, nil
  end

  local packages = {}
  local req_files = {}
  local i = 1
  while i <= #args do
    local tok = tostring(args[i] or "")
    if tok == "--sync" or tok:sub(1, 2) == "--" then
      local msg = "pyo: unknown :Jinstall option: " .. tok
      vim.notify(msg, vim.log.levels.ERROR)
      return false, msg
    elseif tok == "-" or tok == "-r" then
      local raw_req = (tok == "-r") and args[i + 1] or nil
      if tok == "-r" and raw_req and raw_req ~= "" then
        i = i + 1
      else
        local msg = "pyo: :Jinstall expected a requirements file path after '" .. tok .. "'"
        vim.notify(msg, vim.log.levels.ERROR)
        return false, msg
      end
      local abs_req, rerr = resolve_req_file(raw_req)
      if not abs_req then
        return false, rerr
      end
      table.insert(req_files, abs_req)
    elseif tok:sub(1, 1) == "-" then
      local abs_req, rerr = resolve_req_file(tok:sub(2))
      if not abs_req then
        return false, rerr
      end
      table.insert(req_files, abs_req)
    elseif tok ~= "" then
      table.insert(packages, tok)
    end
    i = i + 1
  end

  local srv_ok, srv_err = ensure_server_running()
  if not srv_ok then
    return false, srv_err
  end

  local target_path = (target_nb and target_nb.filepath) or vim.fn.getcwd()
  local ok, err = server.install_packages(target_path, packages, req_files)
  if not ok then
    vim.notify(err, vim.log.levels.ERROR)
    return false, err
  end
  return true, nil
end

function M.register()
  vim.api.nvim_create_user_command("Jstart", function()
    M.start(buffer.opts)
  end, { desc = "Start session-bound Jupyter server" })

  vim.api.nvim_create_user_command("Jstop", function()
    M.stop({ silent = false })
  end, { desc = "Stop session-bound Jupyter server" })

  vim.api.nvim_create_user_command("Jinterrupt", function()
    M.interrupt()
  end, { desc = "Interrupt running kernel for current .ipynb notebook" })

  vim.api.nvim_create_user_command("Jrestart", function()
    M.restart()
  end, { desc = "Restart kernel for current .ipynb notebook (keeps session venv)" })

  vim.api.nvim_create_user_command("Jr", function(cmd_opts)
    M.run_range(cmd_opts.args, { bang = cmd_opts.bang })
  end, {
    nargs = 1,
    bang = true,
    desc = "Run code cell or range (e.g. :Jr 1, :Jr 1-3, :Jr 3-1; :Jr! skips dep resolution)",
  })

  vim.api.nvim_create_user_command("Ja", function()
    M.run_all()
  end, { desc = "Run all code cells in current .ipynb notebook" })

  vim.api.nvim_create_user_command("Jview", function()
    M.toggle_view()
  end, { desc = "Toggle plaintext/rendered view for current .ipynb or markdown file" })

  vim.api.nvim_create_user_command("Jsl", function(cmd_opts)
    M.set_latex_scale(cmd_opts.args)
  end, {
    nargs = "*",
    desc = "Set default or per-block LaTeX scale: :Jsl <size> | :Jsl <index> <size>",
  })

  vim.api.nvim_create_user_command("Jf", function(cmd_opts)
    M.select_font(cmd_opts.args)
  end, {
    nargs = "?",
    desc = "Select renderer font (opens fuzzy picker, or pass font name / 'reset')",
  })

  vim.api.nvim_create_user_command("Jinstall", function(cmd_opts)
    M.install_args(cmd_opts.fargs, { bang = cmd_opts.bang })
  end, {
    bang = true,
    nargs = "*",
    desc = "Bootstrap pyo-venv (:Jinstall[!]) or install packages/files into session venv (:Jinstall scipy -pyoreqs.txt)",
  })
end

return M
