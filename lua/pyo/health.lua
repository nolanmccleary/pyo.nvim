-- :checkhealth pyo

local driver = require("pyo.driver")
local fonts = require("pyo.fonts")
local graphics = require("pyo.graphics")
local install = require("pyo.install")
local lsp_bridge = require("pyo.lsp")
local server = require("pyo.server")

local M = {}

function M.check()
  local health = vim.health

  health.start("pyo.nvim prerequisites")
  if vim.fn.has("nvim-0.10") == 1 then
    local v = vim.version()
    health.ok(string.format("Neovim %d.%d.%d (>= 0.10 required)", v.major, v.minor, v.patch))
  else
    health.error("Neovim >= 0.10 is required")
  end

  local cfg = (package.loaded["pyo"] and package.loaded["pyo"].config) or {}
  local py = server.resolve_python(cfg)
  if py and py ~= "" and vim.fn.executable(py) == 1 then
    local ver_out = vim.trim(vim.fn.system({
      py,
      "-c",
      "import sys; print('%d.%d.%d %d' % (sys.version_info[:3] + (1 if sys.version_info >= (3, 10) else 0,)))",
    }) or "")
    local py_exec_ok = (vim.v.shell_error == 0)
    local ver_str, py_ok = ver_out:match("^([^%s]+)%s+(%d+)$")
    if not py_exec_ok then
      health.error(string.format("Python runtime failed (%s): %s", py, ver_out ~= "" and ver_out or "exit non-zero"))
    elseif py_ok == "1" then
      health.ok(string.format("Python %s (>= 3.10 required): %s", ver_str, py))
    elseif ver_str then
      health.error(string.format("Python %s is too old (>= 3.10 required): %s", ver_str, py))
    else
      health.warn(string.format("Could not parse Python version for %s: %s", py, ver_out))
    end

    local reqs = {
      { mod = "jupyter_client", role = "required for :Jstart/:Jr/:Ja kernel execution" },
      { mod = "ipykernel", role = "required for :Jstart/:Jr/:Ja Python kernels" },
      { mod = "ipywidgets", role = "optional for interactive notebook sliders/widgets" },
      { mod = "matplotlib", role = "optional for Computer Modern fonts & LaTeX math" },
      { mod = "PIL", role = "optional for HiDPI headings, LaTeX matrices, and images" },
    }
    for _, item in ipairs(reqs) do
      local out = vim.fn.system({ py, "-c", "import " .. item.mod })
      if vim.v.shell_error == 0 then
        health.ok(string.format("Python package available: %s (%s)", item.mod, item.role))
      else
        health.warn(string.format(
          "Missing Python package '%s' (%s) — run :Jinstall or install requirements.txt (%s)",
          item.mod, item.role, vim.trim(out)
        ))
      end
    end
  else
    health.error("No Python runtime found for pyo.nvim — install Python >= 3.10 and run :Jinstall")
  end

  local uv = install.find_uv(cfg)
  if uv then
    health.ok("uv available for fast ephemeral venvs: " .. uv)
  else
    health.info("uv not found (optional; ephemeral venvs fall back to `python -m venv` + pip)")
  end

  health.start("pyo.nvim server, driver & fonts")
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

  local active_font = fonts.get_active()
  health.info(string.format(
    "Active renderer font: %s (math fontset: %s)",
    tostring(active_font.name or "Computer Modern"),
    tostring(active_font.mathtext_fontset or "cm")
  ))
  local ok_tel = pcall(require, "telescope.pickers")
  if ok_tel then
    health.ok("telescope.nvim available for :Jf font picker")
  else
    health.info("telescope.nvim not installed (:Jf uses built-in floating fuzzy picker)")
  end

  health.start("pyo.nvim graphics, tmux & treesitter")
  if graphics.is_supported({ readonly = true }) then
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
  if lsp_bridge.is_enabled() then
    health.ok("Virtual .py LSP bridge enabled for .ipynb buffers")
  else
    health.info("Virtual .py LSP bridge disabled via config (lsp.enabled = false)")
  end
end

return M