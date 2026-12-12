return function(T)
  local h = T.helpers
  local driver = require("pyo.driver")
  local install = require("pyo.install")
  local server = require("pyo.server")

  T.describe("install", function(it)
    it("builds uv and python -m venv fallback plans cleanly", function()
      local tmp = h.mk_tmp_dir("inst_plan")
      local venv_dir = tmp .. "/test-pyo-venv"
      local fake_py = h.write_file(tmp .. "/sys_py", "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(fake_py, "rwxr-xr-x")

      local fake_uv = h.write_file(tmp .. "/real_uv", "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(fake_uv, "rwxr-xr-x")
      h.assert_eq(install.find_uv({ uv_path = fake_uv }), fake_uv)

      h.patch(install, "find_uv", function() return nil end)
      local steps, resolved, err = install.build_plan({
        venv_dir = venv_dir,
        base_python = fake_py,
      })
      h.assert_eq(err, nil)
      h.assert_eq(resolved, venv_dir)
      h.assert_eq(#steps, 3)
      h.assert_contains(table.concat(steps[1], " "), "-m venv")

      -- Existing venv skips "-m venv" unless force=true
      local venv_py = venv_dir .. "/bin/python"
      h.write_file(venv_py, "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(venv_py, "rwxr-xr-x")
      local steps_existing = install.build_plan({ venv_dir = venv_dir, base_python = fake_py })
      h.assert_eq(#steps_existing, 2)
      local steps_forced = install.build_plan({ venv_dir = venv_dir, base_python = fake_py, force = true })
      h.assert_eq(#steps_forced, 3)

      -- With uv present -> 2 uv steps
      local fake_uv = h.write_file(tmp .. "/uv", "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(fake_uv, "rwxr-xr-x")
      h.patch(install, "find_uv", function() return fake_uv end)
      local uv_steps = install.build_plan({ venv_dir = venv_dir, base_python = fake_py, uv_path = fake_uv })
      h.assert_eq(#uv_steps, 2)
      h.assert_eq(uv_steps[1][2], "venv")
      h.assert_eq(uv_steps[2][2], "pip")

      -- Regression: merging pyo.defaults() (requirements_file="pyoreqs.txt") must NOT hijack plugin/requirements.txt
      local def_opts = vim.tbl_extend("force", require("pyo").defaults(), { venv_dir = venv_dir, base_python = fake_py })
      local def_steps, _, def_err = install.build_plan(def_opts)
      h.assert_eq(def_err, nil)
      h.assert_contains(table.concat(def_steps[#def_steps], " "), "python/requirements.txt")
    end)

    it("executes sync install, handles step failures, force wipe, and async re-entrancy lock", function()
      local tmp = h.mk_tmp_dir("inst_exec")
      local venv_dir = tmp .. "/venv"
      vim.fn.mkdir(venv_dir, "p")
      local fake_py = h.write_file(tmp .. "/base_py", "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(fake_py, "rwxr-xr-x")

      local ran = {}
      local reset_calls = 0
      h.patch(driver, "reset", function() reset_calls = reset_calls + 1 end)
      h.patch(driver, "stop", function() end)
      h.patch(server, "stop", function() end)
      h.patch(vim, "notify", function() end)
      local fake_uv = h.write_file(tmp .. "/real_uv", "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(fake_uv, "rwxr-xr-x")
      h.assert_eq(install.find_uv({ uv_path = fake_uv }), fake_uv)

      h.patch(install, "find_uv", function() return nil end)
      h.patch(vim, "system", function(cmd)
        table.insert(ran, cmd)
        return { wait = function() return { code = 0, stdout = "", stderr = "" } end }
      end)

      local done_ok, done_msg
      local ok, _ = install.install({
        sync = true,
        force = true,
        venv_dir = venv_dir,
        base_python = fake_py,
        on_done = function(s, m) done_ok, done_msg = s, m end,
      })
      h.assert_true(ok)
      h.assert_true(done_ok)
      h.assert_contains(done_msg, venv_dir)
      h.assert_eq(#ran, 3)
      h.assert_eq(reset_calls, 1)

      -- Step failure reports error cleanly
      h.patch(vim, "system", function()
        return { wait = function() return { code = 1, stdout = "", stderr = "pip boom" } end }
      end)
      local f_ok, f_msg = install.install({ sync = true, venv_dir = venv_dir, base_python = fake_py })
      h.assert_false(f_ok)
      h.assert_contains(f_msg, "pip boom")

      -- Async mode re-entrancy guard when UI list non-empty
      h.patch(vim.api, "nvim_list_uis", function() return { { width = 80, height = 24 } } end)
      local async_cbs = {}
      h.patch(vim, "system", function(_cmd, _opts, cb)
        table.insert(async_cbs, cb)
        return {}
      end)
      local a1 = install.install({ sync = false, venv_dir = venv_dir, base_python = fake_py })
      h.assert_true(a1)
      local a2, a2_msg = install.install({ sync = false, venv_dir = venv_dir, base_python = fake_py })
      h.assert_false(a2)
      h.assert_contains(a2_msg, "already in progress")
      -- Finish async step 1 with failure to clear `installing` flag cleanly
      async_cbs[1]({ code = 1, stdout = "", stderr = "abort" })
      vim.wait(100, function() return false end, 10)
    end)
  end)
end
