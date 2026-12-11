-- pyo.nvim: Native .ipynb editing, session-bound Jupyter kernel execution,
-- and live-synced VS Code-style view-only rendered mode for .ipynb & .md files.

local buffer = require("pyo.buffer")
local commands = require("pyo.commands")
local driver = require("pyo.driver")
local fonts = require("pyo.fonts")
local graphics = require("pyo.graphics")
local lsp_bridge = require("pyo.lsp")
local render = require("pyo.render")
local server = require("pyo.server")

local M = {}

local defaults = {
  python_path = nil,
  uv_path = nil,
  auto_start = "manual",             -- "manual" | "on_open" | "on_command"
  requirements_file = "pyoreqs.txt", -- repo-root file auto-installed in session venv (false/nil to disable)
  cache = false,                     -- persist per-repo session venvs across Neovim sessions
  cache_dir = nil,                   -- optional custom cache dir (defaults to stdpath("cache")/pyo)
  cell_width = nil,
  max_width = nil,
  max_image_rows = 22,
  graphics = "auto", -- "auto" | "kitty" | "off"
  tmux_auto_passthrough = true,
  lsp = {
    enabled = true,
    clients = nil,        -- optional string[] of LSP client names to force-bridge
    ignore_clients = nil, -- optional string[] of LSP client names to never bridge/detach
  },
  latex = {
    default_scale = 1.0,
    min_scale = 0.5,
    max_scale = 3.0,
    base_factor = 1.46,
    mathtext_fontset = "cm", -- "cm" | "stix" | "stixsans" | "dejavusans" | "dejavuserif"
  },
  driver = {
    enabled = true,
    headings = "auto", -- "auto" | "graphics" | "text"
    math = true,
    inline_math = true,
    disk_cache = true,
    font_family = "Computer Modern",
    font = nil,
    font_bold = nil,
  },
  keymaps = {
    toggle_view = false,
  },
}

M.config = vim.deepcopy(defaults)
M._did_setup = false

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
  local cfg = M.config
  graphics.setup(cfg)
  driver.setup(cfg)
  fonts.setup(cfg)
  lsp_bridge.setup(cfg)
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
    callback = function()
      render.setup_highlights()
      buffer.on_colorscheme()
    end,
  })

  vim.api.nvim_create_autocmd("BufEnter", {
    group = aug,
    callback = function(args)
      buffer.track_enter(args.buf)
    end,
  })

  vim.api.nvim_create_autocmd({ "BufReadCmd", "BufNewFile" }, {
    group = aug,
    pattern = "*.ipynb",
    callback = function(args)
      if type(args.match) == "string" and args.match:match("^[%w+.-]+://") then
        return
      end
      local filepath = vim.fn.fnamemodify(args.match, ":p")
      buffer.on_buf_read(args.buf, filepath)
    end,
  })

  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = aug,
    pattern = "*.ipynb",
    callback = function(args)
      if type(args.match) == "string" and args.match:match("^[%w+.-]+://") then
        return
      end
      local filepath = vim.fn.fnamemodify(args.match, ":p")
      buffer.on_buf_write(args.buf, filepath)
    end,
  })

  vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile" }, {
    group = aug,
    pattern = { "*.md", "*.markdown" },
    callback = function(args)
      if type(args.match) == "string" and args.match:match("^[%w+.-]+://") then
        return
      end
      local filepath = vim.fn.fnamemodify(args.match, ":p")
      buffer.attach_markdown(args.buf, filepath)
    end,
  })

  vim.api.nvim_create_autocmd("BufFilePost", {
    group = aug,
    pattern = "*",
    callback = function(args)
      if type(args.match) == "string" and args.match:match("^[%w+.-]+://") then
        return
      end
      local filepath = vim.fn.fnamemodify(args.match, ":p")
      buffer.on_buf_rename(args.buf, filepath)
    end,
  })

  vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
    group = aug,
    callback = function(args)
      buffer.on_buf_unload(args.buf)
    end,
  })

  local resize_timer = nil
  vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
    group = aug,
    callback = function()
      if resize_timer then
        resize_timer:stop()
        resize_timer:close()
        resize_timer = nil
      end
      local uv = vim.uv or vim.loop
      local timer = uv and uv.new_timer()
      if timer then
        resize_timer = timer
        timer:start(50, 0, vim.schedule_wrap(function()
          if resize_timer == timer then
            resize_timer:stop()
            resize_timer:close()
            resize_timer = nil
            buffer.reflow_visible()
          end
        end))
      end
    end,
  })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = aug,
    callback = function()
      buffer.stop_prewarm_timer()
      driver.mark_exiting()
      lsp_bridge.cleanup_all()
      driver.stop()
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

function M.interrupt()
  return commands.interrupt()
end

function M.restart()
  return commands.restart()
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

function M.set_latex_scale(args_str)
  return commands.set_latex_scale(args_str)
end

function M.select_font(arg)
  return commands.select_font(arg)
end

function M.install(opts)
  return require("pyo.install").install(vim.tbl_extend("force", M.config or {}, opts or {}))
end

return M