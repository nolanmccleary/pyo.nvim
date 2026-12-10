-- User commands (:Jstart, :Jstop, :Jr, :Ja) and lowercase cmdline abbreviations.

local buffer = require("pyo.buffer")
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

  if not server.running then
    local msg = "pyo: Jupyter server not started — run :jstart first"
    vim.notify(msg, vim.log.levels.ERROR)
    return false, msg
  end

  if state.mode == "plaintext" then
    buffer.sync_from_plaintext(bufnr)
  end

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

  if not server.running then
    local msg = "pyo: Jupyter server not started — run :jstart first"
    vim.notify(msg, vim.log.levels.ERROR)
    return false, msg
  end

  if state.mode == "plaintext" then
    buffer.sync_from_plaintext(bufnr)
  end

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
  local bufnr, err = buffer.get_target_notebook()
  if not bufnr then
    vim.notify(err, vim.log.levels.ERROR)
    return false, err
  end
  buffer.toggle_view(bufnr)
  return true, nil
end

function M.register(opts)
  vim.api.nvim_create_user_command("Jstart", function()
    M.start(opts)
  end, { desc = "Start session-bound Jupyter server" })

  vim.api.nvim_create_user_command("Jstop", function()
    M.stop({ silent = false })
  end, { desc = "Stop session-bound Jupyter server" })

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
  end, { desc = "Toggle plaintext/rendered view for current .ipynb notebook" })
end

return M
