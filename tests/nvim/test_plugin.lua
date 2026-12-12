return function(T)
  local h = T.helpers
  local pyo = require("pyo")

  T.describe("plugin", function(it)
    it("meets Neovim >= 0.10 floor and has official :J* command surface with :Jclear", function()
      h.assert_eq(vim.fn.has("nvim-0.10"), 1)
      local cmds = vim.api.nvim_get_commands({})
      local expected = {
        "Jstart", "Jstop", "Jclear", "Jinterrupt", "Jrestart",
        "Jr", "Ja", "Jview", "Jsl", "Jsi", "Jf", "Jinstall",
      }
      for _, name in ipairs(expected) do
        h.assert_true(cmds[name] ~= nil, "Missing official command :" .. name)
        h.assert_true(cmds[name:lower()] == nil, "Lowercase command leaked: :" .. name:lower())
      end
    end)

    it("sources plugin/pyo.lua bootstrap cleanly and sets loaded_pyo_nvim guard", function()
      local root = vim.fn.fnamemodify(vim.fn.getcwd(), ":p"):gsub("/+$", "")
      local lazy_spec = dofile(root .. "/lazy.lua")
      h.assert_eq(lazy_spec[1], "nolanmccleary/pyo.nvim")
      h.assert_eq(lazy_spec.build, ":Jinstall")

      -- Simulate sourcing plugin/pyo.lua under fresh globals
      h.patch(vim.g, "loaded_pyo_nvim", nil)
      local plugin_chunk = assert(loadfile(root .. "/plugin/pyo.lua"))
      plugin_chunk()
      h.assert_eq(vim.g.loaded_pyo_nvim, 1)
      -- Second load exits via loaded_pyo_nvim guard without re-running setup
      local calls = 0
      h.patch(pyo, "_did_setup", false)
      h.patch(pyo, "setup", function() calls = calls + 1 end)
      plugin_chunk()
      h.assert_eq(calls, 0, "loaded_pyo_nvim guard must short-circuit second load")
    end)

    it("exposes pyo.defaults() deep copy and errors cleanly on non-ipynb interrupt/restart", function()
      local d = pyo.defaults()
      h.assert_eq(d.force_direct, false)
      h.assert_eq(d.dirty_on_execute, false)
      d.latex.max_scale = 99
      h.assert_eq(pyo.defaults().latex.max_scale, 3.0)

      vim.cmd("enew!")
      local ok_i, err_i = pyo.interrupt()
      h.assert_false(ok_i)
      h.assert_true(type(err_i) == "string" and err_i ~= "")
      local ok_r, err_r = pyo.restart()
      h.assert_false(ok_r)
      h.assert_true(type(err_r) == "string" and err_r ~= "")
    end)

    it("exercises top-level pyo.* facade helpers and commands.register", function()
      local tmp = h.mk_tmp_dir("facade")
      local server = require("pyo.server")
      local driver = require("pyo.driver")
      local commands = require("pyo.commands")

      commands.register()
      h.patch(vim, "notify", function() end)
      h.patch(server, "start", function() return true end)
      h.patch(server, "stop", function() return true end)
      h.patch(driver, "list_fonts", function(cb) cb({ { name = "Computer Modern", source = "bundled", mathtext_fontset = "cm" } }) end)

      h.assert_true(pyo.start())
      h.assert_true(pyo.stop())
      h.assert_true(pyo.set_latex_scale("1.5"))
      h.assert_true(pyo.set_inline_latex_scale("1.2"))
      h.assert_true(pyo.select_font("Computer Modern"))
      h.assert_true(commands.select_font("Computer Modern"))

      local nb = h.write_nb(tmp .. "/f.ipynb", {
        { cell_type = "code", id = "c1", execution_count = nil, metadata = {}, outputs = {}, source = "x = 1" },
      })
      vim.cmd("edit " .. vim.fn.fnameescape(nb))
      local sbuf = vim.api.nvim_get_current_buf()
      pyo.toggle_view(sbuf)
      h.assert_contains(vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf()), "pyo://preview/")
      pyo.toggle_view()

      h.patch(server, "running", true)
      h.patch(server, "execute_batch", function() return true end)
      h.assert_true(pyo.run_cells({ "1" }))
      h.assert_true(pyo.run_all({}))

      local inst = require("pyo.install")
      h.patch(inst, "find_uv", function() return nil end)
      h.patch(vim, "system", function()
        return { wait = function() return { code = 0, stdout = "", stderr = "" } end }
      end)
      local fake_py = h.write_file(tmp .. "/py", "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(fake_py, "rwxr-xr-x")
      local iok = pyo.install({
        sync = true,
        venv_dir = tmp .. "/v",
        base_python = fake_py,
      })
      h.assert_true(iok)
    end)
  end)
end
