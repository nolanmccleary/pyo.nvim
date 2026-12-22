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
local util = require("pyo.util")

local M = {}

local defaults = {
  python_path = nil,
  uv_path = nil,
  auto_start = "manual",             -- "manual" | "on_open" | "on_command"
  requirements_file = "pyoreqs.txt", -- repo-root file auto-installed in session venv (false/"" to disable)
  cache = false,                     -- persist per-repo session venvs across Neovim sessions
  cache_dir = nil,                   -- optional custom cache dir (defaults to stdpath("cache")/pyo)
  dirty_on_execute = false,          -- mark .ipynb buffer modified when cell execution updates outputs/counts
  cell_width = nil,
  max_width = nil,
  max_image_rows = 22,                 -- max terminal rows per rendered image
  graphics = "auto", -- "auto" | "kitty" | "off"
  force_direct = false,
  tmux_auto_passthrough = true,
  lsp = {
    enabled = true,
    clients = nil,        -- optional string[] of LSP client names to force-bridge
    ignore_clients = nil, -- optional string[] of LSP client names to never bridge/detach
  },
  latex = {
    default_scale = 1.0,
    inline_default_scale = 1.0,
    min_scale = 0.5,
    max_scale = 3.0,
    base_factor = 1.46,
    inline_base_factor = 1.32,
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

--- Return a fresh deep copy of default plugin options.
---@return table
function M.defaults()
  return vim.deepcopy(defaults)
end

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
  commands.register()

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

  local function file_au(events, pattern, fn)
    vim.api.nvim_create_autocmd(events, {
      group = aug,
      pattern = pattern,
      callback = function(args)
        if not (type(args.match) == "string" and args.match:match("^[%w+.-]+://")) then
          fn(args.buf, vim.fn.fnamemodify(args.match, ":p"))
        end
      end,
    })
  end

  file_au({ "BufReadCmd", "BufNewFile" }, "*.ipynb", buffer.on_buf_read)
  file_au("BufWriteCmd", "*.ipynb", buffer.on_buf_write)
  file_au({ "FileWriteCmd", "FileAppendCmd" }, "*.ipynb", buffer.on_partial_write)
  file_au({ "BufReadPost", "BufNewFile" }, { "*.md", "*.markdown" }, buffer.attach_markdown)
  file_au("BufFilePost", "*", buffer.on_buf_rename)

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
      resize_timer = util.arm_timer(resize_timer, 50, vim.schedule_wrap(function()
        resize_timer = util.stop_timer(resize_timer)
        if vim.v.exiting == vim.NIL then
          buffer.reflow_visible()
        end
      end))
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

M.interrupt = commands.interrupt
M.restart = commands.restart
M.run_cells = commands.run_range
M.run_all = commands.run_all

function M.toggle_view(bufnr)
  return buffer.toggle_view(bufnr or vim.api.nvim_get_current_buf())
end

M.set_latex_scale = commands.set_latex_scale
M.set_inline_latex_scale = commands.set_inline_latex_scale
M.select_font = commands.select_font

function M.install(opts)
  return require("pyo.install").install(vim.tbl_extend("force", M.config or {}, opts or {}))
end

return M
