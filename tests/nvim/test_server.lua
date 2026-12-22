return function(T)
  local h = T.helpers
  local server = require("pyo.server")

  T.describe("server", function(it)
    it("resolves plugin_root, _first_executable, and resolve_python precedence", function()
      local root = server.plugin_root()
      h.assert_eq(vim.fn.filereadable(root .. "/python/pyo_server.py"), 1)

      local tmp = h.mk_tmp_dir("srv_py")
      local py_custom = tmp .. "/custom_py"
      local py_venv = tmp .. "/venv/bin/python"
      h.write_file(py_custom, "#!/bin/sh\nexit 0\n")
      h.write_file(py_venv, "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(py_custom, "rwxr-xr-x")
      vim.fn.setfperm(py_venv, "rwxr-xr-x")

      h.assert_eq(server._first_executable("", "/nonexistent/nope", py_custom), py_custom)
      h.assert_eq(server._first_executable({ "/nonexistent/nope", py_venv }), py_venv)
      h.assert_eq(server._first_executable("/nonexistent/a", "/nonexistent/b"), nil)

      h.assert_eq(server.resolve_python({ python_path = py_custom }), py_custom)

      -- Isolate VIRTUAL_ENV & stdpath("data") to verify VIRTUAL_ENV fallback
      h.patch(vim.fn, "stdpath", function(what)
        if what == "data" then return tmp .. "/empty_data" end
        if what == "cache" then return tmp .. "/empty_cache" end
        return tmp
      end)
      h.set_env("VIRTUAL_ENV", tmp .. "/venv")
      h.assert_eq(server.resolve_python({}), py_venv)

      -- Wait: without VIRTUAL_ENV/venv, falls back to system python3/python
      h.set_env("VIRTUAL_ENV", "")
      local sys_py = server.resolve_python({})
      h.assert_true(type(sys_py) == "string")
    end)

    it("encodes _send_json and buffers chunked stdout lines in _make_line_reader", function()
      local sent = {}
      h.patch(vim.api, "nvim_chan_send", function(jid, payload)
        table.insert(sent, { jid = jid, payload = payload })
        return #payload
      end)
      h.assert_false(server._send_json(nil, { cmd = "ping" }))
      h.assert_true(server._send_json(42, { cmd = "ping", x = 1 }))
      h.assert_eq(#sent, 1)
      h.assert_eq(sent[1].jid, 42)
      h.assert_match(sent[1].payload, '\n$')
      local dec = vim.json.decode(vim.trim(sent[1].payload))
      h.assert_eq(dec.cmd, "ping")
      h.assert_eq(dec.x, 1)

      local cur_jid = 10
      local lines = {}
      local reader, take_tail = server._make_line_reader(
        function() return cur_jid end,
        function(jid) return jid == cur_jid end,
        function(ln) table.insert(lines, ln) end
      )
      -- Stale job id dropped (jobstart chunks are newline-split arrays: empty string ends line)
      reader(99, { "ignored", "" }, "stdout")
      h.assert_eq(#lines, 0)
      -- Chunk split across callbacks + trailing partial
      reader(10, { '{"a":1}', '{"b":' }, "stdout")
      reader(10, { "2}", "partial" }, "stdout")
      h.wait_for(500, function() return #lines == 2 end, "_make_line_reader did not emit two complete lines")
      h.assert_tbl_eq(lines, { '{"a":1}', '{"b":2}' })
      h.assert_eq(take_tail(), "partial")
      h.assert_eq(take_tail(), "")
    end)

    it("computes cache_dir and find_repo_root from .git and directories", function()
      local tmp = h.mk_tmp_dir("srv_root")
      h.assert_eq(server.cache_dir({ cache_dir = tmp .. "/c///" }), vim.fn.fnamemodify(tmp .. "/c", ":p"):gsub("/+$", ""))

      local repo = tmp .. "/myrepo"
      vim.fn.mkdir(repo .. "/.git", "p")
      vim.fn.mkdir(repo .. "/sub/nested", "p")
      local nb = h.write_nb(repo .. "/sub/nested/a.ipynb", {})
      h.assert_eq(server.find_repo_root(nb), vim.uv.fs_realpath(repo) or repo)

      local bare = tmp .. "/bare_dir"
      vim.fn.mkdir(bare, "p")
      h.assert_eq(server.find_repo_root(bare), vim.uv.fs_realpath(bare) or bare)

      -- Non-git project with pyproject.toml resolves ancestor project root (parity with pyo_server.py)
      local pyproj = tmp .. "/pyproj_repo"
      vim.fn.mkdir(pyproj .. "/notebooks", "p")
      h.write_file(pyproj .. "/pyproject.toml", "[project]\nname='demo'\n")
      local sub_nb = h.write_nb(pyproj .. "/notebooks/sub.ipynb", {})
      h.assert_eq(server.find_repo_root(sub_nb), vim.uv.fs_realpath(pyproj) or pyproj)
      h.assert_eq(server.find_repo_root(pyproj .. "/notebooks"), vim.uv.fs_realpath(pyproj) or pyproj)
    end)

    it("manages start, stop, install_packages, batch queue, interrupt, restart, comm & input_reply", function()
      local tmp = h.mk_tmp_dir("srv_mock")
      local fake_py = h.write_file(tmp .. "/fake_py", "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(fake_py, "rwxr-xr-x")

      local sent = {}
      local job_cbs = nil
      local stopped_jids = {}
      local closed_chans = {}
      local events = {}
      local notices = {}

      h.patch(vim, "notify", function(msg, level)
        table.insert(notices, { msg = tostring(msg), level = level })
      end)
      h.patch(vim.fn, "jobstart", function(_cmd, opts)
        job_cbs = opts
        return 777
      end)
      h.patch(vim.fn, "jobstop", function(jid)
        table.insert(stopped_jids, jid)
        return 1
      end)
      h.patch(vim.fn, "chanclose", function(jid, stream)
        table.insert(closed_chans, { jid = jid, stream = stream })
        return 1
      end)
      h.patch(vim.api, "nvim_chan_send", function(jid, payload)
        local obj = vim.json.decode(vim.trim(payload))
        table.insert(sent, { jid = jid, obj = obj })
        return #payload
      end)

      server.set_event_handler(function(ev)
        table.insert(events, ev)
      end)

      -- Not running -> errors cleanly
      local ok_inst, err_inst = server.install_packages(tmp .. "/nb.ipynb", { "numpy" }, {})
      h.assert_false(ok_inst)
      h.assert_contains(err_inst, "not started")
      h.assert_false(server.interrupt(tmp .. "/nb.ipynb"))

      -- Start with cache = true -> sends prepare_root
      h.assert_true(server.start({
        python_path = fake_py,
        cache = true,
        cache_dir = tmp .. "/cache",
        target_path = tmp .. "/nb.ipynb",
        silent = true,
      }))
      h.assert_true(server.running)
      h.assert_eq(sent[1].obj.cmd, "prepare_root")

      -- Already running with cache=true sends another prepare_root
      h.assert_true(server.start({ cache = true, target_path = tmp .. "/other.ipynb", silent = true }))
      h.assert_eq(sent[2].obj.cmd, "prepare_root")

      -- Sequential execute_batch queue: 2nd batch waits until batch_done for 1st
      local nb_path = h.write_nb(tmp .. "/nb.ipynb", {})
      local bufnr = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_name(bufnr, nb_path)
      local c1 = { { num = 1, code = "x = 1" }, { num = 2, code = "print(x)" } }
      h.assert_true(server.execute_batch(bufnr, nb_path, { 1 }, c1, { python_path = fake_py, auto_install = true }))
      h.assert_true(server.execute_batch(bufnr, nb_path, { 2 }, c1, { python_path = fake_py }))

      local exec_cmds = vim.tbl_filter(function(s) return s.obj.cmd == "execute_batch" end, sent)
      h.assert_eq(#exec_cmds, 1)
      h.assert_eq(exec_cmds[1].obj.auto_install, true)
      local first_id = exec_cmds[1].obj.id

      -- Feed batch_done -> triggers 2nd queued execute_batch via vim.schedule
      local norm_nb = vim.fs.normalize(nb_path)
      job_cbs.on_stdout(777, { vim.json.encode({ event = "batch_done", id = first_id, notebook = norm_nb }), "" }, "stdout")
      h.wait_for(500, function()
        return #vim.tbl_filter(function(s) return s.obj.cmd == "execute_batch" end, sent) == 2
      end, "batch_done did not pump second queued batch")
      exec_cmds = vim.tbl_filter(function(s) return s.obj.cmd == "execute_batch" end, sent)

      -- server_error clears active batch so subsequent work isn't stalled
      job_cbs.on_stdout(777, { vim.json.encode({ event = "server_error", id = exec_cmds[2].obj.id, error = "boom" }), "" }, "stdout")
      h.wait_for(500, function()
        return vim.iter(events):any(function(e) return e.event == "server_error" end)
      end, "server_error event not delivered")

      -- Other commands: install_packages, interrupt, restart, comm_update, comm_custom, input_reply
      h.assert_true((server.install_packages(nb_path, { "scipy" }, { "pyoreqs.txt" })))
      h.assert_true(server.interrupt(nb_path))
      h.assert_true(server.restart(nb_path, { python_path = fake_py }))
      h.assert_true(server.send_comm_update(nb_path, "cid-1", { value = 5 }))
      h.assert_true(server.send_comm_custom(nb_path, "cid-1", { event = "click" }))
      h.assert_true(server.send_input_reply(nb_path, "inp-1", "hello"))

      local last_cmds = {}
      for i = #sent - 5, #sent do
        table.insert(last_cmds, sent[i].obj.cmd)
      end
      h.assert_tbl_eq(last_cmds, { "install_packages", "interrupt", "restart", "comm_update", "comm_custom", "input_reply" })

      -- Stop server cleanly with immediate = true
      h.assert_true(server.stop({ silent = true, immediate = true }))
      h.assert_false(server.running)
      h.assert_true(#closed_chans >= 1 and #stopped_jids >= 1)
      server.set_event_handler(nil)
    end)

    it("validates clear_cache disabled, missing, invalid, and valid cached entries", function()
      local tmp = h.mk_tmp_dir("srv_clear")
      local ok, msg = server.clear_cache(tmp, { cache = false })
      h.assert_false(ok)
      h.assert_contains(msg, "cache is disabled")

      local cdir = tmp .. "/cache"
      local opts = { cache = true, cache_dir = cdir }
      local proj = tmp .. "/proj"
      vim.fn.mkdir(proj, "p")

      local ok_m, msg_m = server.clear_cache(proj, opts)
      h.assert_false(ok_m)
      h.assert_contains(msg_m, "no valid cached environment")

      local venv_dir = cdir .. "/venvs/proj-abc"
      local py_bin = venv_dir .. "/bin/python"
      h.write_file(py_bin, "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(py_bin, "rwxr-xr-x")
      local canon_proj = server.find_repo_root(proj)
      h.write_file(cdir .. "/venv_cache.json", vim.json.encode({
        [canon_proj] = { venv_dir = venv_dir, python = py_bin },
      }))

      local ok_c, msg_c = server.clear_cache(proj, opts)
      h.assert_true(ok_c, msg_c)
      h.assert_contains(msg_c, "cleared cached venv")
      h.assert_eq(vim.fn.isdirectory(venv_dir), 0)
      local map_after = vim.json.decode(h.read_file(cdir .. "/venv_cache.json"))
      h.assert_eq(map_after[canon_proj], nil)

      -- get_venv_for_path reads persisted venv_cache.json when cache = true
      vim.fn.mkdir(venv_dir .. "/bin", "p")
      h.write_file(py_bin, "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(py_bin, "rwxr-xr-x")
      h.write_file(cdir .. "/venv_cache.json", vim.json.encode({
        [canon_proj] = { venv_dir = venv_dir, python = py_bin },
      }))
      local vinfo = server.get_venv_for_path(proj .. "/nb.ipynb", opts)
      h.assert_true(vinfo ~= nil and vinfo.python == py_bin and vinfo.repo_root == canon_proj)
      h.assert_eq(server.get_venv_for_path(proj .. "/nb.ipynb", { cache = false }), nil)
    end)
  end)
end
