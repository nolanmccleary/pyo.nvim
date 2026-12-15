return function(T)
  local h = T.helpers
  local buffer = require("pyo.buffer")
  local cmd = require("pyo.commands")
  local markdown = require("pyo.markdown")
  local pyo = require("pyo")
  local server = require("pyo.server")

  T.describe("commands", function(it)
    it("enforces bounds and validates :Jsl (including per-block) and :Jsi", function()
      local min_s, max_s = buffer.get_latex_bounds()
      h.assert_eq(min_s, 0.5)
      h.assert_eq(max_s, 3.0)

      local notes = {}
      h.patch(vim, "notify", function(m) table.insert(notes, m) end)

      -- Query & set default :Jsl
      h.assert_true(cmd.set_latex_scale(""))
      h.assert_true(cmd.set_latex_scale("1.5"))
      h.assert_eq(buffer.get_latex_scale(), 1.5)
      h.assert_false(cmd.set_latex_scale("nan"))
      h.assert_eq(buffer.get_latex_scale(), 1.5)
      h.assert_false(cmd.set_latex_scale("1 2 3"))

      -- Per-block :Jsl <index> <size> followed by indexless :Jsl <size> resets overrides
      local tmp = h.mk_tmp_dir("jsl")
      local nb_p = h.write_nb(tmp .. "/math.ipynb", {
        { cell_type = "markdown", id = "m1", metadata = {}, source = { "$$a = b$$\n", "\n", "$$c = d$$\n" } },
      })
      vim.cmd("edit " .. vim.fn.fnameescape(nb_p))
      local cur_st = buffer.get_state(vim.api.nvim_get_current_buf())
      h.assert_true(cmd.set_latex_scale("1 2.0"))
      h.assert_eq(cur_st.latex_sizes[1], 2.0)
      h.assert_false(cmd.set_latex_scale("abc 2.0"))
      h.assert_false(cmd.set_latex_scale("99 2.0"))

      h.assert_true(cmd.set_latex_scale("1.2"))
      h.assert_eq(buffer.get_latex_scale(), 1.2)
      h.assert_eq(cur_st.latex_sizes[1], nil)
      local d_pending = {}
      markdown.render({ "$$a = b$$", "", "$$c = d$$" }, h.md_ctx({
        use_driver_math = true,
        latex_default_scale = buffer.get_latex_scale(),
        latex_overrides = cur_st.latex_sizes,
        pending_driver_blocks = d_pending,
      }))
      h.assert_eq(#d_pending, 2)
      h.assert_eq(d_pending[1].scale, 1.2)
      h.assert_eq(d_pending[2].scale, 1.2)

      -- :Jsi validation + markdown spec plumbing
      h.assert_eq(pyo.config.latex.inline_default_scale, 1.0)
      h.assert_eq(pyo.config.latex.inline_base_factor, 1.32)
      h.assert_true(cmd.set_inline_latex_scale(""))
      vim.cmd("Jsi 1.5")
      h.assert_eq(buffer.get_inline_latex_scale(), 1.5)
      h.assert_false(pyo.set_inline_latex_scale("nan"))
      h.assert_false(pyo.set_inline_latex_scale("99"))
      h.assert_false(pyo.set_inline_latex_scale("1 2"))
      h.assert_eq(buffer.get_inline_latex_scale(), 1.5)

      local pending = {}
      markdown.render({ "Inline $x$." }, h.md_ctx({
        use_driver_inline_math = true,
        latex_inline_scale = buffer.get_inline_latex_scale(),
        latex_inline_base_factor = pyo.config.latex.inline_base_factor,
        pending_driver_blocks = pending,
      }))
      h.assert_eq(#pending, 1)
      h.assert_eq(pending[1].scale, 1.5)
      h.assert_eq(pending[1].base_factor, 1.32)

      h.assert_true(cmd.set_latex_scale("1.0"))
      vim.cmd("Jsi 1.0")
      h.assert_eq(buffer.get_inline_latex_scale(), 1.0)
    end)

    it("handles :Jstart, :Jstop, :Jinterrupt, :Jrestart, :Jr/-auto, :Ja/-auto, and :Jclear", function()
      local batches, stops, ints, rsts = {}, 0, 0, 0
      h.patch(server, "start", function() server.running = true; return true end)
      h.patch(server, "stop", function() stops = stops + 1; server.running = false; return true end)
      h.patch(server, "execute_batch", function(_b, fp, tgts, _cells, eopts)
        table.insert(batches, { fp = fp, tgts = tgts, opts = eopts })
        return true, nil
      end)
      h.patch(server, "interrupt", function() ints = ints + 1; return true, nil end)
      h.patch(server, "restart", function() rsts = rsts + 1; return true, nil end)
      h.patch(vim, "notify", function() end)

      local tmp = h.mk_tmp_dir("cmds")
      vim.fn.mkdir(tmp .. "/.git", "p")
      local nb_p = h.write_nb(tmp .. "/c.ipynb", {
        { cell_type = "code", id = "k1", metadata = {}, execution_count = nil, outputs = {}, source = { "x = 1\n" } },
        { cell_type = "code", id = "k2", metadata = {}, execution_count = nil, outputs = {}, source = { "y = 2\n" } },
      })
      vim.cmd("edit " .. vim.fn.fnameescape(nb_p))

      server.running = false
      h.assert_true(cmd.start())
      h.assert_true(server.running)
      h.assert_true(cmd.interrupt())
      h.assert_true(cmd.restart())
      h.assert_eq(ints, 1)
      h.assert_eq(rsts, 1)

      h.assert_true(cmd.run_all({ "-auto" }))
      h.assert_eq(batches[#batches].opts.auto_install, true)
      h.assert_true(cmd.run_all({ "--auto" }))
      h.assert_eq(batches[#batches].opts.auto_install, true)
      h.assert_true(cmd.run_all({}))
      h.assert_eq(batches[#batches].opts.auto_install, false)
      h.assert_false(cmd.run_all({ "--bogus" }))

      h.assert_true(cmd.run_range({ "-auto", "1-2" }, { bang = false }))
      h.assert_eq(#batches[#batches].tgts, 2)
      h.assert_true(cmd.run_range({ "2", "-auto" }, { bang = true }))
      h.assert_eq(batches[#batches].opts.resolve_deps, false)
      h.assert_true(cmd.run_range({ "2-1" }, {}))
      h.assert_eq(batches[#batches].opts.resolve_deps, false)
      h.assert_false(cmd.run_range({ "-bogus", "1" }, {}))

      -- :Jclear disabled / missing / valid wipe
      h.patch(buffer, "opts", vim.tbl_deep_extend("force", vim.deepcopy(buffer.opts), { cache = false }))
      local ok_dis, err_dis = cmd.clear_cache()
      h.assert_false(ok_dis)
      h.assert_contains(err_dis, "disabled")

      local cdir = tmp .. "/pyo_test_cache"
      vim.fn.mkdir(cdir .. "/venvs", "p")
      h.patch(buffer, "opts", vim.tbl_deep_extend("force", vim.deepcopy(buffer.opts), { cache = true, cache_dir = cdir }))
      local ok_miss = cmd.clear_cache()
      h.assert_false(ok_miss)

      local canon_root = server.find_repo_root(nb_p)
      local fake_venv = cdir .. "/venvs/repo-1234"
      local fake_py = fake_venv .. "/bin/python"
      h.write_file(fake_py, "#!/bin/sh\nexit 0\n")
      if vim.fn.has("win32") ~= 1 then vim.fn.setfperm(fake_py, "rwxr-xr-x") end
      h.write_file(cdir .. "/venv_cache.json", vim.json.encode({ [canon_root] = { venv_dir = fake_venv, python = fake_py, created_at = 1 } }))

      h.assert_true(cmd.clear_cache())
      h.assert_eq(stops, 1)
      h.assert_eq(vim.fn.isdirectory(fake_venv), 0)
      local map_after = vim.json.decode(h.read_file(cdir .. "/venv_cache.json"))
      h.assert_eq(map_after[canon_root], nil)
      h.assert_false(cmd.clear_cache())

      h.assert_true(cmd.stop())
      h.assert_eq(stops, 2)
    end)

    it("parses :Jinstall flags, -r/-<file>, --sync, and auto_start modes", function()
      local start_calls, inst_calls, bootstrap_opts = 0, {}, nil
      h.patch(server, "start", function() start_calls = start_calls + 1; server.running = true; return true end)
      h.patch(server, "install_packages", function(tp, pkgs, rf) table.insert(inst_calls, { t = tp, p = pkgs, r = rf }); return true, nil end)
      h.patch(server, "running", false)
      h.patch(require("pyo.install"), "install", function(o) bootstrap_opts = o; return true, nil end)
      h.patch(vim, "notify", function() end)

      -- Bare :Jinstall[!], :Jinstall --sync
      cmd.install_args({}, { bang = true })
      h.assert_eq(bootstrap_opts.force, true)
      h.assert_eq(bootstrap_opts.sync, false)
      cmd.install_args({ "--sync" }, {})
      h.assert_eq(bootstrap_opts.sync, true)

      -- Invalid flags & stopped manual mode
      h.patch(buffer, "opts", vim.tbl_deep_extend("force", vim.deepcopy(buffer.opts), { auto_start = "manual" }))
      h.assert_false(cmd.install_args({ "scipy" }))
      h.assert_false(cmd.install_args({ "-" }))
      h.assert_false(cmd.install_args({ "-r" }))
      h.assert_false(cmd.install_args({ "--unknown" }))
      h.assert_false(cmd.install_args({ "-" .. h.mk_tmp_dir("miss") .. "/no_such.txt" }))

      local tmp = h.mk_tmp_dir("inst")
      local req1 = h.write_file(tmp .. "/my_reqs.txt", "numpy\n")
      local req2 = h.write_file(tmp .. "/extra.txt", "sympy\n")
      local nb_p = h.write_nb(tmp .. "/a.ipynb", { { cell_type = "code", id = "c1", metadata = {}, execution_count = nil, outputs = {}, source = { "x=1" } } })
      vim.cmd("edit " .. vim.fn.fnameescape(nb_p))

      h.patch(buffer, "opts", vim.tbl_deep_extend("force", vim.deepcopy(buffer.opts), { auto_start = "on_command" }))
      server.running = false
      h.assert_true(cmd.install_args({ "-my_reqs.txt", "-r", "extra.txt", "scipy", "matplotlib" }))
      h.assert_eq(start_calls, 1)
      h.assert_eq(#inst_calls, 1)
      h.assert_eq(#inst_calls[1].r, 2)
      h.assert_eq(vim.uv.fs_realpath(inst_calls[1].r[1]), vim.uv.fs_realpath(req1))
      h.assert_eq(vim.uv.fs_realpath(inst_calls[1].r[2]), vim.uv.fs_realpath(req2))
      h.assert_tbl_eq(inst_calls[1].p, { "scipy", "matplotlib" })

      -- on_open auto-start on edit
      server.running = false
      h.patch(buffer, "opts", vim.tbl_deep_extend("force", vim.deepcopy(buffer.opts), { auto_start = "on_open" }))
      local nb_p2 = h.write_nb(tmp .. "/b.ipynb", { { cell_type = "code", id = "c1", metadata = {}, execution_count = nil, outputs = {}, source = { "x=1" } } })
      vim.cmd("edit " .. vim.fn.fnameescape(nb_p2))
      h.assert_eq(start_calls, 2)
    end)
  end)
end
