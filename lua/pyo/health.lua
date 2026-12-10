-- :checkhealth pyo

local graphics = require("pyo.graphics")
local server = require("pyo.server")

local M = {}

function M.check()
  local health = vim.health

  health.start("pyo.nvim environment")
  local py = server.resolve_python()
  if py and py ~= "" and vim.fn.executable(py) == 1 then
    health.ok("Python runtime: " .. py)
    local mods = { "jupyter_client", "ipykernel", "ipywidgets", "matplotlib" }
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

  health.start("pyo.nvim server")
  if server.running then
    health.ok("Session Jupyter server is running (job " .. tostring(server.job_id) .. ")")
  else
    health.info("Session Jupyter server is stopped (start with :jstart)")
  end

  health.start("pyo.nvim graphics & treesitter")
  if graphics.is_supported() then
    health.ok("Kitty / terminal graphics available")
  else
    health.info("Kitty graphics inactive (headless or unsupported terminal; figures will render as stubs)")
  end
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
