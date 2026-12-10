-- :checkhealth pyo

local driver = require("pyo.driver")
local graphics = require("pyo.graphics")
local server = require("pyo.server")

local M = {}

function M.check()
  local health = vim.health

  health.start("pyo.nvim environment")
  local py = server.resolve_python()
  if py and py ~= "" and vim.fn.executable(py) == 1 then
    health.ok("Python runtime: " .. py)
    local mods = { "jupyter_client", "ipykernel", "ipywidgets", "matplotlib", "PIL" }
    for _, m in ipairs(mods) do
      local out = vim.fn.system({ py, "-c", "import " .. m })
      if vim.v.shell_error == 0 then
        health.ok("Python package available: " .. m)
      else
        health.warn("Missing Python package '" .. m .. "' in " .. py .. ": " .. vim.trim(out))
      end
    end
  else
    health.error("No Python runtime found for pyo.nvim")
  end

  health.start("pyo.nvim server & render driver")
  if server.running then
    health.ok("Session Jupyter server is running (job " .. tostring(server.job_id) .. ")")
  else
    health.info("Session Jupyter server is stopped (start with :Jstart)")
  end
  local ds = driver.status()
  if ds.available then
    health.ok(string.format(
      "Kitty render driver %s (cached blocks: %d)",
      ds.running and "running" or "ready (starts lazily on first preview)",
      ds.cache_size or 0
    ))
  else
    health.warn("Kitty render driver unavailable (headings and math will render as styled text)")
  end

  health.start("pyo.nvim graphics & treesitter")
  if graphics.is_supported() then
    health.ok("Kitty / terminal graphics available")
  else
    health.info("Kitty graphics inactive (headless or unsupported terminal; figures will render as stubs)")
  end
  local cs = graphics.get_cell_size()
  health.info(string.format(
    "Terminal cell size: %.1fx%.1f px (%s)",
    cs.cell_w,
    cs.cell_h,
    cs.detected and "detected via TIOCGWINSZ/tmux" or "fallback default"
  ))
  health.info("Graphics transport: " .. (graphics.is_remote() and "direct chunked (t=d, SSH-safe)" or "local temp file (t=f)"))
  if vim.env.TMUX and vim.env.TMUX ~= "" then
    local pt = graphics.tmux_passthrough_status()
    if pt == "on" or pt == "all" then
      health.ok("tmux allow-passthrough is " .. pt)
    else
      health.warn("tmux allow-passthrough is '" .. pt .. "' — add `set -gq allow-passthrough on` to ~/.tmux.conf or allow `tmux set -p allow-passthrough on`")
    end
  end
  local ok_ts = pcall(vim.treesitter.language.add, "python")
  if ok_ts then
    health.ok("Treesitter python parser available")
  else
    health.warn("Treesitter python parser not installed")
  end
end

return M