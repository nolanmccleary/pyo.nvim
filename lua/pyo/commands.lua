-- Official user commands (:Jstart, :Jstop, :Jinterrupt, :Jrestart, :Jclear, :Jr, :Ja, :Jview, :Jsl, :Jsi, :Jf, :Jinstall).

local buffer = require("pyo.buffer")
local fonts = require("pyo.fonts")
local notebook = require("pyo.notebook")
local server = require("pyo.server")

local M = {}

local function collect_code_cells(nb)
  local map = {}
  for _, cell in ipairs(nb.cells or {}) do
    if cell.cell_type == "code" and cell.code_num then
      map[tostring(cell.code_num)] = cell.source or ""
    end
  end
  return map
end

local function current_target_path()
  local ok_nb, st_or_err = buffer.get_target_notebook()
  if ok_nb and type(st_or_err) == "table" and st_or_err.filepath then
    return st_or_err.filepath
  end
  return vim.fn.getcwd()
end

local function tokenize_args(arg_or_fargs)
  if type(arg_or_fargs) == "table" then
    return arg_or_fargs
  elseif type(arg_or_fargs) == "string" then
    return vim.split(vim.trim(arg_or_fargs), "%s+", { trimempty = true })
  end
  return {}
end

local function fail(msg, level)
  vim.notify(msg, level or vim.log.levels.ERROR)
  return false, msg
end

local function target_notebook()
  local bufnr, state_or_err = buffer.get_target_notebook()
  if not bufnr then
    vim.notify(state_or_err, vim.log.levels.ERROR)
    return nil, nil, state_or_err
  end
  return bufnr, state_or_err, nil
end

function M.start(opts)
  local merged = vim.tbl_extend("force", buffer.opts or {}, opts or {})
  if not merged.target_path then
    merged.target_path = current_target_path()
  end
  return server.start(merged)
end

function M.stop(opts)
  return server.stop(opts)
end

function M.clear_cache()
  local ok, msg = server.clear_cache(current_target_path(), buffer.opts or {})
  vim.notify(msg, ok and vim.log.levels.INFO or vim.log.levels.ERROR)
  return ok, msg
end

--- Interrupt the kernel bound to the current .ipynb notebook.
---@return boolean, string|nil
function M.interrupt()
  local bufnr, state, nerr = target_notebook()
  if not bufnr then
    return false, nerr
  end
  local ok, err = server.interrupt(state.filepath)
  return ok and true or fail(err), err
end

--- Restart the kernel bound to the current .ipynb notebook (preserves session venv).
---@return boolean, string|nil
function M.restart()
  local bufnr, state, nerr = target_notebook()
  if not bufnr then
    return false, nerr
  end
  local ok, err = server.restart(state.filepath)
  return ok and true or fail(err), err
end

local function ensure_server_running(target_path)
  if server.running then
    return true, nil
  end
  local opts = buffer.opts or {}
  if opts.auto_start == "on_command" then
    if server.start(vim.tbl_extend("force", opts, { target_path = target_path or current_target_path() })) then
      return true, nil
    end
    return false, "pyo: failed to auto-start Jupyter server"
  end
  return fail("pyo: Jupyter server not started — run :Jstart first")
end

local function parse_run_args(arg_or_fargs, want_range)
  local auto_install, pos = false, {}
  for _, raw in ipairs(tokenize_args(arg_or_fargs)) do
    local tok = tostring(raw or "")
    if tok == "-auto" or tok == "--auto" then
      auto_install = true
    elseif tok:sub(1, 1) == "-" then
      return nil, false, "pyo: unknown option: " .. tok
    elseif tok ~= "" then
      table.insert(pos, tok)
    end
  end
  if want_range then
    if #pos ~= 1 then
      return nil, auto_install, "pyo: usage: :Jr[!] [-auto] <cell|start-end>"
    end
    return pos[1], auto_install, nil
  end
  if #pos > 0 then
    return nil, auto_install, "pyo: :Ja only accepts optional '-auto' flag"
  end
  return nil, auto_install, nil
end

local function run_batch(arg, want_range, stop_on_error, opts)
  local range_arg, auto_install, arg_err = parse_run_args(arg, want_range)
  if arg_err then
    return fail(arg_err)
  end
  local bufnr, state, nerr = target_notebook()
  if not bufnr then
    return false, nerr
  end
  local srv_ok, srv_err = ensure_server_running(state.filepath)
  if not srv_ok then
    return false, srv_err
  end

  buffer.sync_from_plaintext(bufnr)
  local count = notebook.code_cell_count(state.nb)
  local cell_nums, resolve_deps
  if want_range then
    local perr
    cell_nums, perr = notebook.parse_range(range_arg, count)
    if not cell_nums then
      return fail(perr)
    end
    local is_reverse = (#cell_nums > 1 and cell_nums[1] > cell_nums[#cell_nums])
    resolve_deps = not (opts and opts.bang) and not is_reverse
  else
    if count <= 0 then
      return fail("pyo: notebook has no code cells", vim.log.levels.WARN)
    end
    cell_nums, resolve_deps = {}, false
    for i = 1, count do
      cell_nums[i] = i
    end
  end

  local ok, err = server.execute_batch(bufnr, state.filepath, cell_nums, collect_code_cells(state.nb), {
    resolve_deps = resolve_deps,
    stop_on_error = stop_on_error,
    auto_install = auto_install,
  })
  if not ok then
    return fail(err), err
  end
  buffer.mark_cells_queued(bufnr, cell_nums)
  if #cell_nums > 1 then
    vim.notify(string.format("pyo: running %d cells...", #cell_nums), vim.log.levels.INFO)
  end
  return true, nil
end

--- Run a single code cell or range (e.g. "1", "1-3", "3-1") on target .ipynb.
--- Resolves unexecuted/edited prerequisite cells unless opts.bang or explicit reverse range.
---@param arg string|string[]
---@param opts? table { bang?: boolean }
---@return boolean, string|nil
function M.run_range(arg, opts)
  return run_batch(arg, true, true, opts)
end

--- Run all code cells in target .ipynb in order 1..N.
---@param arg? string|string[]
---@return boolean, string|nil
function M.run_all(arg)
  return run_batch(arg, false, false, nil)
end

function M.toggle_view()
  local bufnr, err = buffer.get_target_viewable()
  if not bufnr then
    return fail(err)
  end
  buffer.toggle_view(bufnr)
  return true, nil
end

local function fmt_bounds()
  local min_s, max_s = buffer.get_latex_bounds()
  return string.format("%.2g-%.2g", min_s, max_s)
end

local function parse_latex_scale(raw)
  local val = require("pyo.util").finite_num(tonumber(raw))
  local min_s, max_s = buffer.get_latex_bounds()
  return (val and val >= min_s and val <= max_s) and val or nil
end

local function apply_session_latex_scale(raw_size, setter, invalid_label, set_label, bounds)
  local size = parse_latex_scale(raw_size)
  if not size then
    return fail(string.format("pyo: invalid %s '%s' (must be %s)", invalid_label, raw_size, bounds))
  end
  setter(size)
  vim.notify(string.format("pyo: %s set to %.2f", set_label, size), vim.log.levels.INFO)
  return true, nil
end

--- Set session default LaTeX scale (:Jsl <size>) or per-block override (:Jsl <index> <size>).
---@param args_str string|nil
---@return boolean, string|nil
function M.set_latex_scale(args_str)
  local trimmed = vim.trim(tostring(args_str or ""))
  local bounds = fmt_bounds()
  if trimmed == "" then
    vim.notify(string.format("pyo: LaTeX default scale = %.2f (range %s)", buffer.get_latex_scale(), bounds), vim.log.levels.INFO)
    return true, nil
  end
  local parts = vim.split(trimmed, "%s+", { trimempty = true })
  if #parts == 1 then
    return apply_session_latex_scale(parts[1], buffer.set_latex_scale, "LaTeX size", "LaTeX default scale", bounds)
  elseif #parts == 2 then
    if not parts[1]:match("^%d+$") then
      return fail("pyo: invalid LaTeX index '" .. parts[1] .. "' (expected positive integer)")
    end
    local idx, size = tonumber(parts[1]), parse_latex_scale(parts[2])
    if not size then
      return fail(string.format("pyo: invalid LaTeX size '%s' (must be %s)", parts[2], bounds))
    end
    local bufnr, err = buffer.get_target_viewable()
    if not bufnr then
      return fail(err)
    end
    local ok, berr = buffer.set_latex_block_scale(bufnr, idx, size)
    if not ok then
      return fail(berr)
    end
    vim.notify(string.format("pyo: LaTeX [%d] scale set to %.2f", idx, size), vim.log.levels.INFO)
    return true, nil
  end
  return fail(string.format("pyo: usage: :Jsl <size> | :Jsl <index> <size> (size in %s)", bounds))
end

--- Set session inline ($...$) LaTeX scale (:Jsi [size]).
---@param args_str string|nil
---@return boolean, string|nil
function M.set_inline_latex_scale(args_str)
  local trimmed = vim.trim(tostring(args_str or ""))
  local bounds = fmt_bounds()
  if trimmed == "" then
    vim.notify(string.format("pyo: inline LaTeX scale = %.2f (range %s)", buffer.get_inline_latex_scale(), bounds), vim.log.levels.INFO)
    return true, nil
  end
  local parts = vim.split(trimmed, "%s+", { trimempty = true })
  if #parts == 1 then
    return apply_session_latex_scale(parts[1], buffer.set_inline_latex_scale, "inline LaTeX size", "inline LaTeX scale", bounds)
  end
  return fail(string.format("pyo: usage: :Jsi <size> (size in %s)", bounds))
end

--- Open interactive font picker (:Jf) or select a font directly (:Jf <name|reset>).
---@param args_str? string
---@param on_done? function(ok: boolean, res_or_err: table|string)
function M.select_font(args_str, on_done)
  local function apply_done(active)
    buffer.rerender_visible()
    vim.notify("pyo: renderer font set to " .. tostring(active.name), vim.log.levels.INFO)
    if on_done then
      on_done(true, active)
    end
  end
  local trimmed = vim.trim(args_str or "")
  if trimmed == "" then
    fonts.open_picker(apply_done)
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
    apply_done(res_or_err)
  end)
  return true, nil
end

--- Handle :Jinstall [packages... | -<requirements.txt>] or bare :Jinstall[!].
---@param fargs_or_str string[]|string|nil
---@param opts? table { bang?: boolean }
---@return boolean, string|nil
function M.install_args(fargs_or_str, opts)
  opts = opts or {}
  local args = tokenize_args(fargs_or_str)
  if #args == 0 or (#args == 1 and args[1] == "--sync") then
    return require("pyo.install").install(vim.tbl_extend("force", buffer.opts or {}, {
      force = opts.bang == true,
      sync = (args[1] == "--sync"),
    }))
  end

  local ok_nb, nb_state = buffer.get_target_notebook()
  local target_nb = (ok_nb and type(nb_state) == "table") and nb_state or nil
  local base_dir = (target_nb and target_nb.filepath)
    and vim.fn.fnamemodify(target_nb.filepath, ":p:h")
    or vim.fn.getcwd()
  local util = require("pyo.util")

  local function resolve_req_file(raw_req)
    local abs_req = vim.fn.fnamemodify(util.resolve_rel_path(base_dir, vim.fn.expand(raw_req)), ":p")
    local st_fs = vim.uv.fs_stat(abs_req)
    if not st_fs or st_fs.type == "directory" then
      return nil, select(2, fail("pyo: requirements file not found: " .. abs_req))
    end
    return abs_req, nil
  end

  local packages, req_files, i = {}, {}, 1
  while i <= #args do
    local tok = tostring(args[i] or "")
    if tok == "--sync" or tok:sub(1, 2) == "--" then
      return fail("pyo: unknown :Jinstall option: " .. tok)
    elseif tok == "-" or tok == "-r" then
      local raw_req = (tok == "-r") and args[i + 1] or nil
      if not (tok == "-r" and raw_req and raw_req ~= "") then
        return fail("pyo: :Jinstall expected a requirements file path after '" .. tok .. "'")
      end
      i = i + 1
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
  local ok, err = server.install_packages((target_nb and target_nb.filepath) or vim.fn.getcwd(), packages, req_files)
  return ok and true or fail(err), err
end

function M.register()
  local cmd = vim.api.nvim_create_user_command
  cmd("Jstart", function() M.start(buffer.opts) end, { desc = "Start session-bound Jupyter server" })
  cmd("Jstop", function() M.stop({ silent = false }) end, { desc = "Stop session-bound Jupyter server" })
  cmd("Jclear", function() M.clear_cache() end, { desc = "Stop Jupyter server and wipe cached venv for current root (requires cache = true)" })
  cmd("Jinterrupt", function() M.interrupt() end, { desc = "Interrupt running kernel for current .ipynb notebook" })
  cmd("Jrestart", function() M.restart() end, { desc = "Restart kernel for current .ipynb notebook (keeps session venv)" })
  cmd("Jr", function(o) M.run_range(o.fargs, { bang = o.bang }) end, { nargs = "+", bang = true, desc = "Run code cell or range (e.g. :Jr 1, :Jr -auto 1-3, :Jr 3-1; :Jr! skips dep resolution)" })
  cmd("Ja", function(o) M.run_all(o.fargs) end, { nargs = "*", desc = "Run all code cells in current .ipynb notebook (:Ja -auto installs missing packages)" })
  cmd("Jview", function() M.toggle_view() end, { desc = "Toggle plaintext/rendered view for current .ipynb or markdown file" })
  cmd("Jsl", function(o) M.set_latex_scale(o.args) end, { nargs = "*", desc = "Set default or per-block LaTeX scale: :Jsl <size> | :Jsl <index> <size>" })
  cmd("Jsi", function(o) M.set_inline_latex_scale(o.args) end, { nargs = "*", desc = "Set session inline $...$ LaTeX scale: :Jsi [size]" })
  cmd("Jf", function(o) M.select_font(o.args) end, { nargs = "?", desc = "Select renderer font (opens fuzzy picker, or pass font name / 'reset')" })
  cmd("Jinstall", function(o) M.install_args(o.fargs, { bang = o.bang }) end, { bang = true, nargs = "*", desc = "Bootstrap pyo-venv (:Jinstall[!]) or install packages/files into session venv (:Jinstall scipy -pyoreqs.txt)" })
end

return M
