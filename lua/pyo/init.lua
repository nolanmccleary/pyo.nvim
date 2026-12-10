-- pyo.nvim: Native .ipynb editing, session-bound Jupyter kernel execution,
-- and view-only rendered mode with Kitty figures & interactive ipywidgets.

local buffer = require("pyo.buffer")
local commands = require("pyo.commands")
local graphics = require("pyo.graphics")
local render = require("pyo.render")
local server = require("pyo.server")

local M = {}

local defaults = {
  python_path = nil,
  cell_width = 92,
  max_image_rows = 22,
  keymaps = {
    toggle_view = false,
  },
}

M.config = vim.deepcopy(defaults)
M._did_setup = false

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
  local cfg = M.config
  buffer.setup(cfg)

  if M._did_setup then
    return
  end
  M._did_setup = true

  render.setup_highlights()
  server.set_event_handler(buffer.on_server_event)
  commands.register(cfg)

  local aug = vim.api.nvim_create_augroup("PyoCore", { clear = true })

  vim.api.nvim_create_autocmd("ColorScheme", {
    group = aug,
    callback = render.setup_highlights,
  })

  vim.api.nvim_create_autocmd("BufEnter", {
    group = aug,
    callback = function(args)
      buffer.track_enter(args.buf)
    end,
  })

  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = aug,
    pattern = "*.ipynb",
    callback = function(args)
      local filepath = vim.fn.fnamemodify(args.match, ":p")
      buffer.on_buf_read(args.buf, filepath)
    end,
  })

  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = aug,
    pattern = "*.ipynb",
    callback = function(args)
      local filepath = vim.fn.fnamemodify(args.match, ":p")
      buffer.on_buf_write(args.buf, filepath)
    end,
  })

  vim.api.nvim_create_autocmd("BufUnload", {
    group = aug,
    pattern = "*.ipynb",
    callback = function(args)
      buffer.on_buf_unload(args.buf)
    end,
  })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = aug,
    callback = function()
      graphics.cleanup_all()
      server.stop({ silent = true, detach_cleanup = true })
    end,
  })
end

function M.start()
  return commands.start(buffer.opts)
end

function M.stop()
  return commands.stop({ silent = false })
end

function M.run_cells(arg, opts)
  return commands.run_range(arg, opts)
end

function M.run_all()
  return commands.run_all()
end

function M.toggle_view(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  return buffer.toggle_view(bufnr)
end

return M
