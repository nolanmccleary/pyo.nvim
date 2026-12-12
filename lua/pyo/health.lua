-- :checkhealth pyo

local driver = require("pyo.driver")
local fonts = require("pyo.fonts")
local graphics = require("pyo.graphics")
local install = require("pyo.install")
local lsp_bridge = require("pyo.lsp")
local server = require("pyo.server")

local M = {}

local function check_python_env(health, cfg)
  health.start("pyo.nvim prerequisites")
  if vim.fn.has("nvim-0.10") == 1 then
    local v = vim.version()
    health.ok(string.format("Neovim %d.%d.%d (>= 0.10 required)", v.major, v.minor, v.patch))
  else
    health.error("Neovim >= 0.10 is required")
  end

  local py = server.resolve_python(cfg)
  if py and py ~= "" and vim.fn.executable(py) == 1 then
    local script = [[
import contextlib, io, json, sys
mods = ("jupyter_client", "ipykernel", "ipywidgets", "matplotlib", "PIL")
out = {"ver": "%d.%d.%d" % sys.version_info[:3], "ok": sys.version_info >= (3, 10), "pkgs": {}}
for m in mods:
    try:
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            __import__(m)
        out["pkgs"][m] = ""
    except BaseException as exc:
        out["pkgs"][m] = str(exc)
print(json.dumps(out))
]]
    local proc = vim.system({ py, "-c", script }, { text = true }):wait()
    local decoded = (proc.code == 0 and proc.stdout) and select(2, pcall(vim.json.decode, proc.stdout)) or nil
    if proc.code ~= 0 then
      local detail = vim.trim((proc.stderr or "") .. "\n" .. (proc.stdout or ""))
      health.error(string.format("Python runtime failed (%s): %s", py, detail ~= "" and detail or "exit non-zero"))
    elseif type(decoded) ~= "table" or not decoded.ver then
      health.warn(string.format("Could not parse Python probe for %s: %s", py, vim.trim(proc.stdout or "")))
    else
      if decoded.ok then
        health.ok(string.format("Python %s (>= 3.10 required): %s", decoded.ver, py))
      else
        health.error(string.format("Python %s is too old (>= 3.10 required): %s", decoded.ver, py))
      end
      local reqs = {
        { mod = "jupyter_client", role = "required for :Jstart/:Jr/:Ja kernel execution" },
        { mod = "ipykernel", role = "required for :Jstart/:Jr/:Ja Python kernels" },
        { mod = "ipywidgets", role = "optional for interactive notebook sliders/widgets" },
        { mod = "matplotlib", role = "optional for Computer Modern fonts & LaTeX math" },
        { mod = "PIL", role = "optional for HiDPI headings, LaTeX matrices, and images" },
      }
      local pkgs = decoded.pkgs or {}
      for _, item in ipairs(reqs) do
        local err_msg = pkgs[item.mod]
        if err_msg == "" then
          health.ok(string.format("Python package available: %s (%s)", item.mod, item.role))
        else
          health.warn(string.format(
            "Missing Python package '%s' (%s) — run :Jinstall or install requirements.txt (%s)",
            item.mod, item.role, tostring(err_msg or "import failed")
          ))
        end
      end
    end
  else
    health.error("No Python runtime found for pyo.nvim — install Python >= 3.10 and run :Jinstall")
  end

  local uv_bin = install.find_uv(cfg)
  if uv_bin then
    health.ok("uv available for fast ephemeral venvs: " .. uv_bin)
  else
    health.info("uv not found (optional; ephemeral venvs fall back to `python -m venv` + pip)")
  end
end

local function check_runtime_services(health)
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
  if pcall(require, "telescope.pickers") then
    health.ok("telescope.nvim available for :Jf font picker")
  else
    health.info("telescope.nvim not installed (:Jf uses built-in floating fuzzy picker)")
  end
end

local function check_graphics_and_integrations(health)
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
  local ok_ts, ts_added = pcall(vim.treesitter.language.add, "python")
  if ok_ts and ts_added then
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

function M.check()
  local health = vim.health
  local cfg = (package.loaded["pyo"] and package.loaded["pyo"].config) or {}
  check_python_env(health, cfg)
  check_runtime_services(health)
  check_graphics_and_integrations(health)
end

return M
