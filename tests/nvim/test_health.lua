return function(T)
  local h = T.helpers
  local driver = require("pyo.driver")
  local fonts = require("pyo.fonts")
  local graphics = require("pyo.graphics")
  local health = require("pyo.health")
  local install = require("pyo.install")
  local lsp_mod = require("pyo.lsp")
  local server = require("pyo.server")

  local function run_health_with(opts)
    local out = { start = {}, ok = {}, warn = {}, info = {}, error = {} }
    h.patch(vim, "health", {
      start = function(m) table.insert(out.start, m) end,
      ok = function(m) table.insert(out.ok, m) end,
      warn = function(m) table.insert(out.warn, m) end,
      info = function(m) table.insert(out.info, m) end,
      error = function(m) table.insert(out.error, m) end,
    })
    h.patch(server, "resolve_python", function() return opts.py or "" end)
    h.patch(install, "find_uv", function() return opts.uv end)
    h.patch(driver, "status", function() return opts.driver or { available = true, running = false, cache_size = 0 } end)
    h.patch(fonts, "get_active", function() return { name = "CM", mathtext_fontset = "cm" } end)
    h.patch(graphics, "is_supported", function() return opts.gfx_ok == true end)
    h.patch(graphics, "get_cell_size", function() return { cell_w = 10, cell_h = 20, detected = true } end)
    h.patch(graphics, "is_remote", function() return opts.remote == true end)
    h.patch(graphics, "tmux_passthrough_status", function() return opts.tmux_pt or "on" end)
    h.patch(lsp_mod, "is_enabled", function() return opts.lsp_ok ~= false end)
    h.patch(vim, "system", function()
      return { wait = function() return opts.proc or { code = 1, stdout = "", stderr = "fail" } end }
    end)
    health.check()
    return out
  end

  T.describe("health", function(it)
    it("reports healthy Python, uv, server, driver, tmux, and LSP statuses", function()
      local tmp = h.mk_tmp_dir("hlth_ok")
      local py = h.write_file(tmp .. "/python", "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(py, "rwxr-xr-x")
      h.set_env("TMUX", "/tmp/tmux-1000/default,123,0")
      h.patch(server, "running", true)
      h.patch(server, "job_id", 42)
      h.patch(vim.treesitter.language, "add", function() return true end)

      local out = run_health_with({
        py = py,
        uv = "/opt/homebrew/bin/uv",
        gfx_ok = true,
        tmux_pt = "on",
        proc = {
          code = 0,
          stderr = "",
          stdout = vim.json.encode({
            ver = "3.12.1",
            ok = true,
            pkgs = { jupyter_client = "", ipykernel = "", ipywidgets = "", matplotlib = "", PIL = "" },
          }),
        },
      })
      h.assert_eq(#out.start, 3)
      h.assert_eq(#out.error, 0)
      h.assert_true(vim.iter(out.ok):any(function(m) return m:find("Session Jupyter server is running", 1, true) ~= nil end))
      h.assert_true(vim.iter(out.ok):any(function(m) return m:find("tmux allow-passthrough is on", 1, true) ~= nil end))
      h.assert_true(vim.iter(out.ok):any(function(m) return m:find("Treesitter python parser available", 1, true) ~= nil end))
    end)

    it("surfaces missing python, old python, bad JSON, missing packages, and disabled branches", function()
      local tmp = h.mk_tmp_dir("hlth_warn")
      local py = h.write_file(tmp .. "/python", "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(py, "rwxr-xr-x")
      h.patch(vim.treesitter.language, "add", function() return nil, "No parser for language \"python\"" end)

      local out_nopy = run_health_with({ py = "", lsp_ok = false, remote = true })
      h.assert_true(vim.iter(out_nopy.error):any(function(m) return m:find("No Python runtime found", 1, true) ~= nil end))

      local out_badjson = run_health_with({ py = py, proc = { code = 0, stdout = "{bad", stderr = "" } })
      h.assert_true(vim.iter(out_badjson.warn):any(function(m) return m:find("Could not parse Python probe", 1, true) ~= nil end))

      h.set_env("TMUX", "/tmp/tmux-1000/default,123,0")
      local out_old = run_health_with({
        py = py,
        tmux_pt = "off",
        driver = { available = false, running = false, cache_size = 0 },
        proc = {
          code = 0,
          stderr = "",
          stdout = vim.json.encode({
            ver = "3.8.0",
            ok = false,
            pkgs = { jupyter_client = "No module" },
          }),
        },
      })
      h.assert_true(vim.iter(out_old.error):any(function(m) return m:find("too old", 1, true) ~= nil end))
      h.assert_true(vim.iter(out_old.warn):any(function(m) return m:find("Missing Python package 'jupyter_client'", 1, true) ~= nil end))
      h.assert_true(vim.iter(out_old.warn):any(function(m) return m:find("tmux allow-passthrough is 'off'", 1, true) ~= nil end))
      h.assert_true(vim.iter(out_old.warn):any(function(m) return m:find("Kitty render driver unavailable", 1, true) ~= nil end))
      h.assert_true(vim.iter(out_old.warn):any(function(m) return m:find("Treesitter python parser not installed", 1, true) ~= nil end))
    end)
  end)
end
