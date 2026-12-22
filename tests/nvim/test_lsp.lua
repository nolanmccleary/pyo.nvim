return function(T)
  local h = T.helpers
  local lsp_bridge = require("pyo.lsp")

  T.describe("lsp", function(it)
    it("masks non-code cells, magics, and multiline strings while preserving exact line count", function()
      h.assert_true(lsp_bridge.is_enabled())
      local pt_in = {
        "# %% [markdown]", '"""', "# %%", "not python", '"""',
        "# %% [1]", "x = 1", "  %time y = x + 1", 's = """', "%not_a_magic", '"""',
        "# %% [2]", "%%bash", "echo hi", "# %% [3]", "%%time", "z = 2",
        "msg = (", '  "hi %s"', "  % name", ")", "ok = (a", "  != b)",
      }
      local py_out, mask = lsp_bridge.plaintext_to_python(pt_in)
      h.assert_eq(#py_out, #pt_in)
      h.assert_eq(#mask, #pt_in)
      for _, idx in ipairs({ 1, 2, 3, 4, 5, 6, 8, 12, 13, 14, 15, 16 }) do
        h.assert_eq(mask[idx], false)
      end
      for _, idx in ipairs({ 7, 9, 10, 11, 17, 20, 23 }) do
        h.assert_eq(mask[idx], true)
      end
      h.assert_eq(py_out[8], "  pass  # pyo:magic")
      h.assert_eq(py_out[10], "%not_a_magic")
      h.assert_eq(py_out[14], "")
      h.assert_eq(py_out[17], "z = 2")
      h.assert_eq(py_out[20], "  % name")
      h.assert_eq(py_out[23], "  != b)")

      -- Regression C8: second triple-quote in markdown stays non-code
      local _, m2 = lsp_bridge.plaintext_to_python({
        "# %% [markdown]", '"""', "intro", '"""', '"""', "after", "# %% [1]", "val = 42",
      })
      h.assert_eq(m2[5], false)
      h.assert_eq(m2[6], false)
      h.assert_eq(m2[8], true)

      -- _rewrite_uris preserves cycles & rewrites map keys
      local rw = lsp_bridge._rewrite_uris({ uri = "file:///virt.py", changes = { ["file:///virt.py"] = { { newText = "x" } } } }, "file:///virt.py", "file:///real.ipynb")
      h.assert_eq(rw.uri, "file:///real.ipynb")
      h.assert_true(rw.changes["file:///real.ipynb"] ~= nil and rw.changes["file:///virt.py"] == nil)

      local cyc = { uri = "file:///tmp/a.ipynb" }
      cyc.self_ref = cyc
      local rwc = lsp_bridge._rewrite_uris(cyc, "file:///tmp/a.ipynb", "file:///tmp/a.py")
      h.assert_eq(rwc.uri, "file:///tmp/a.py")
      h.assert_eq(rwc.self_ref, rwc)
    end)

    it("bridges virtual .py buffer, syncs, forwards definition/hover/completion/diags, and guards rename/codeAction", function()
      local lsp_dir = h.mk_tmp_dir("lsp_proj")
      local lsp_nb = h.write_nb(lsp_dir .. "/lsp_test.ipynb", {
        { cell_type = "markdown", id = "m1", metadata = {}, source = { "# Header\n" } },
        { cell_type = "code", execution_count = 1, id = "c1", metadata = {}, outputs = {}, source = { "alpha = 1\n", "beta = alpha + 1\n" } },
      })

      local backend_state = { dispatchers = nil, latest_text = nil, seen_defs = {} }
      h.register_fake_lsp("fake_py_lsp", {
        filetypes = { "python" },
        root_dir = function(bufnr, on_dir)
          if vim.api.nvim_buf_get_name(bufnr):find(lsp_dir, 1, true) then
            on_dir(lsp_dir)
          end
        end,
        cmd = function(dispatchers)
          backend_state.dispatchers = dispatchers
          local closed = false
          local nid = 0
          return {
            request = function(method, params, cb, notify_reply)
              nid = nid + 1
              local mid = nid
              vim.schedule(function()
                if method == "initialize" then
                  cb(nil, {
                    capabilities = {
                      textDocumentSync = 1,
                      hoverProvider = true,
                      definitionProvider = true,
                      completionProvider = { triggerCharacters = { "." } },
                      renameProvider = true,
                      codeActionProvider = true,
                    },
                    serverInfo = { name = "fake_py_lsp" },
                  })
                elseif method == "textDocument/definition" then
                  table.insert(backend_state.seen_defs, { uri = params.textDocument.uri, text = backend_state.latest_text })
                  cb(nil, { { uri = params.textDocument.uri, range = { start = { line = 4, character = 0 }, ["end"] = { line = 4, character = 5 } } } })
                elseif method == "textDocument/hover" then
                  cb(nil, { contents = { kind = "markdown", value = "fake hover" } })
                elseif method == "textDocument/completion" then
                  cb(nil, {
                    isIncomplete = false,
                    items = {
                      {
                        label = "fake_sym",
                        kind = 6,
                        additionalTextEdits = {
                          { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } }, newText = "import os\n" },
                        },
                      },
                    },
                  })
                elseif method == "textDocument/rename" then
                  -- Simulate an unsafe edit touching markdown line 0!
                  cb(nil, { changes = { [params.textDocument.uri] = { { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 3 } }, newText = "X" } } } })
                elseif method == "textDocument/codeAction" then
                  -- Unsafe edit on line 0, unsafe newline-join into noncode line 8, plus SafeAction on code line 6
                  cb(nil, {
                    { title = "UnsafeAction", edit = { changes = { [params.textDocument.uri] = { { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 1 } }, newText = "!" } } } } },
                    { title = "UnsafeJoinAction", edit = { changes = { [params.textDocument.uri] = { { range = { start = { line = 7, character = 0 }, ["end"] = { line = 8, character = 0 } }, newText = "foo" } } } } },
                    { title = "SafeAction", edit = { changes = { [params.textDocument.uri] = { { range = { start = { line = 6, character = 0 }, ["end"] = { line = 6, character = 5 } }, newText = "gamma" } } } } },
                  })
                else
                  cb(nil, vim.NIL)
                end
                if notify_reply then notify_reply(mid) end
              end)
              return true, mid
            end,
            notify = function(method, params)
              local uri = params and params.textDocument and params.textDocument.uri
              if type(uri) == "string" and uri:find(".pyo_lsp_", 1, true) then
                if method == "textDocument/didOpen" then
                  backend_state.latest_text = params.textDocument.text
                elseif method == "textDocument/didChange" and params.contentChanges then
                  local last = params.contentChanges[#params.contentChanges]
                  if last and last.text ~= nil then backend_state.latest_text = last.text end
                end
              elseif method == "exit" and not closed then
                closed = true
                dispatchers.on_exit(0, 0)
              end
              return true
            end,
            is_closing = function() return closed end,
            terminate = function()
              if not closed then closed = true; dispatchers.on_exit(0, 0) end
            end,
          }
        end,
      })
      h.enable_fake_lsp("fake_py_lsp")

      vim.cmd("edit " .. vim.fn.fnameescape(lsp_nb))
      local src = vim.api.nvim_get_current_buf()
      local vbuf = lsp_bridge.get_virtual_buf(src)
      h.assert_true(vbuf ~= nil and vim.api.nvim_buf_is_valid(vbuf))
      h.assert_eq(vim.bo[vbuf].buflisted, false)
      h.assert_eq(vim.bo[vbuf].filetype, "python")
      h.assert_eq(vim.fn.glob(lsp_dir .. "/.pyo_lsp_*"), "")

      h.wait_for(2000, function()
        return h.has_client(vbuf, "fake_py_lsp") and h.has_client(src, "pyo_lsp") and not h.has_client(src, "fake_py_lsp")
      end, "Expected pyo_lsp on src and fake_py_lsp on vbuf", 20)

      local lines = vim.api.nvim_buf_get_lines(src, 0, -1, false)
      lines[#lines] = "beta = alpha + 99"
      vim.api.nvim_buf_set_lines(src, 0, -1, false, lines)
      lsp_bridge.schedule_sync(src, 5)

      local cli = assert(vim.lsp.get_clients({ bufnr = src, name = "pyo_lsp" })[1])
      local def_res, hov_res, cmp_res, ren_err, ca_res
      h.client_request(cli, "textDocument/definition", { textDocument = { uri = vim.uri_from_bufnr(src) }, position = { line = 5, character = 0 } }, function(_, r) def_res = r or false end, src)
      h.client_request(cli, "textDocument/hover", { textDocument = { uri = vim.uri_from_bufnr(src) }, position = { line = 5, character = 0 } }, function(_, r) hov_res = r or false end, src)
      h.client_request(cli, "textDocument/completion", { textDocument = { uri = vim.uri_from_bufnr(src) }, position = { line = 5, character = 0 } }, function(_, r) cmp_res = r or false end, src)
      h.client_request(cli, "textDocument/rename", { textDocument = { uri = vim.uri_from_bufnr(src) }, position = { line = 5, character = 0 }, newName = "X" }, function(e, _r) ren_err = e or false end, src)
      h.client_request(cli, "textDocument/codeAction", { textDocument = { uri = vim.uri_from_bufnr(src) }, range = { start = { line = 5, character = 0 }, ["end"] = { line = 5, character = 4 } }, context = { diagnostics = {} } }, function(_, r) ca_res = r or false end, src)

      h.wait_for(1500, function()
        return def_res ~= nil and hov_res ~= nil and cmp_res ~= nil and ren_err ~= nil and ca_res ~= nil
      end, "Timed out waiting for LSP bridge responses")

      h.assert_contains(backend_state.seen_defs[1].text, "alpha + 99")
      h.assert_eq(def_res[1].uri, vim.uri_from_bufnr(src))
      h.assert_eq(hov_res.contents.value, "fake hover")
      h.assert_eq(cmp_res.items[1].label, "fake_sym")
      h.assert_eq(cmp_res.items[1].additionalTextEdits, nil)
      -- filter_safe_result must block unsafe rename and drop UnsafeAction/UnsafeJoinAction while keeping SafeAction!
      h.assert_true(type(ren_err) == "table" and ren_err.message:find("blocked", 1, true) ~= nil)
      h.assert_eq(#ca_res, 1)
      h.assert_eq(ca_res[1].title, "SafeAction")

      -- Diagnostics mirrored only for code lines
      local code_line = #lines - 1
      backend_state.dispatchers.notification("textDocument/publishDiagnostics", {
        uri = vim.uri_from_bufnr(vbuf),
        diagnostics = {
          { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 3 } }, severity = 1, message = "md noise" },
          { range = { start = { line = code_line, character = 0 }, ["end"] = { line = code_line, character = 4 } }, severity = 1, message = "real code error" },
        },
      })
      h.wait_for(1000, function() return #vim.diagnostic.get(src) > 0 end, "Expected mirrored diagnostic")
      local diags = vim.diagnostic.get(src)
      h.assert_eq(#diags, 1)
      h.assert_eq(diags[1].message, "real code error")

      -- rename() + detach/cleanup
      lsp_bridge.rename(src, lsp_dir .. "/renamed_lsp.ipynb")
      local new_vbuf = lsp_bridge.get_virtual_buf(src)
      h.assert_true(new_vbuf ~= nil and vim.api.nvim_buf_get_name(new_vbuf):find("renamed_lsp", 1, true) ~= nil)

      vim.api.nvim_buf_delete(src, { force = true })
      h.assert_false(vim.api.nvim_buf_is_valid(new_vbuf))
      h.assert_eq(vim.fn.glob(lsp_dir .. "/.pyo_lsp_*"), "")
    end)

    it("routes by semantic capabilities and respects ignore_clients/clients and enabled=false", function()
      local lsp_dir = h.mk_tmp_dir("lsp_caps")
      local lsp_nb = h.write_nb(lsp_dir .. "/c.ipynb", {
        { cell_type = "code", execution_count = 1, id = "c1", metadata = {}, outputs = {}, source = { "alpha = 1\n", "beta = alpha + 1\n" } },
      })

      local linter_hover_calls = 0
      h.make_stub_lsp("full_py", { "python" }, { textDocumentSync = 1, hoverProvider = true, definitionProvider = true, completionProvider = { triggerCharacters = { "." } } }, function() return "full hover" end)
      h.make_stub_lsp("custom_linter", { "python" }, { textDocumentSync = 1, hoverProvider = true, codeActionProvider = true }, function()
        linter_hover_calls = linter_hover_calls + 1
        return "linter hover"
      end)
      h.make_stub_lsp("multi_lang", { "markdown", "python" }, { textDocumentSync = 1, hoverProvider = true })
      h.enable_fake_lsp("full_py")
      h.enable_fake_lsp("custom_linter")
      h.enable_fake_lsp("multi_lang")

      vim.cmd("edit " .. vim.fn.fnameescape(lsp_nb))
      local s2 = vim.api.nvim_get_current_buf()
      local v2 = lsp_bridge.get_virtual_buf(s2)
      h.wait_for(2000, function()
        return h.has_client(v2, "full_py") and h.has_client(v2, "custom_linter") and h.has_client(s2, "pyo_lsp") and h.has_client(s2, "multi_lang")
      end, "Expected capability-ranked clients on v2 and multi-lang kept on s2", 20)

      local pcli = assert(vim.lsp.get_clients({ bufnr = s2, name = "pyo_lsp" })[1])
      local hres
      h.client_request(pcli, "textDocument/hover", { textDocument = { uri = vim.uri_from_bufnr(s2) }, position = { line = 1, character = 0 } }, function(_, r) hres = r end, s2)
      h.wait_for(1000, function() return hres ~= nil end, "Hover timeout")
      h.assert_eq(hres.contents.value, "full hover")
      h.assert_eq(linter_hover_calls, 0)
      vim.api.nvim_buf_delete(s2, { force = true })

      -- ignore_clients / clients override + enabled = false cleanup
      lsp_bridge.setup({ lsp = { enabled = true, ignore_clients = { "full_py" }, clients = { "multi_lang" } } })
      vim.cmd("edit " .. vim.fn.fnameescape(lsp_nb))
      local s3 = vim.api.nvim_get_current_buf()
      local v3 = lsp_bridge.get_virtual_buf(s3)
      h.wait_for(2000, function()
        return h.has_client(s3, "full_py") and h.has_client(v3, "multi_lang") and not h.has_client(s3, "multi_lang")
      end, "ignore_clients/clients overrides failed", 20)

      lsp_bridge.setup({ lsp = { enabled = false } })
      h.assert_false(lsp_bridge.is_enabled())
      h.assert_eq(lsp_bridge.get_virtual_buf(s3), nil)
      lsp_bridge.setup({ lsp = { enabled = true } })
    end)

    it("configures backend pythonPath/extraPaths via refresh_python_env and bridges preview goto-def", function()
      local buffer = require("pyo.buffer")
      local pyo = require("pyo")
      local tmp_dir = h.mk_tmp_dir("lsp_preview")
      vim.fn.mkdir(tmp_dir .. "/.git", "p")
      local long_pad = string.rep("x", 72)
      local nb_path = h.write_nb(tmp_dir .. "/pv.ipynb", {
        { cell_type = "code", execution_count = 1, id = "c1", metadata = {}, outputs = {}, source = {
          "alpha = 1\n",
          "res_" .. long_pad .. " = alpha + 2\n",
        } },
      })

      local fake_py = tmp_dir .. "/venv/bin/python"
      h.write_file(fake_py, "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(fake_py, "rwxr-xr-x")

      local seen = { configs = {}, defs = {}, renames = 0 }
      h.register_fake_lsp("prev_py_lsp", {
        filetypes = { "python" },
        root_dir = function(bufnr, on_dir)
          if vim.api.nvim_buf_get_name(bufnr):find(tmp_dir, 1, true) then
            on_dir(tmp_dir)
          end
        end,
        cmd = function(dispatchers)
          local closed, nid = false, 0
          return {
            request = function(method, params, cb, notify_reply)
              nid = nid + 1
              local mid = nid
              vim.schedule(function()
                if method == "initialize" then
                  cb(nil, {
                    capabilities = {
                      textDocumentSync = 1,
                      hoverProvider = true,
                      definitionProvider = true,
                      renameProvider = true,
                    },
                    serverInfo = { name = "prev_py_lsp" },
                  })
                elseif method == "textDocument/definition" then
                  table.insert(seen.defs, params)
                  local lnum = params.position.line
                  if lnum == 2 and params.position.character > 5 then
                    -- In-notebook symbol -> alpha definition on code line 1 (`alpha = 1`, zero-indexed)
                    cb(nil, { { uri = params.textDocument.uri, range = { start = { line = 1, character = 0 }, ["end"] = { line = 1, character = 5 } } } })
                  else
                    -- External package URI must pass through unchanged
                    cb(nil, { { uri = "file:///ext/site-packages/mod.py", range = { start = { line = 9, character = 2 }, ["end"] = { line = 9, character = 6 } } } })
                  end
                elseif method == "textDocument/hover" then
                  cb(nil, { contents = { kind = "markdown", value = "preview hover" } })
                elseif method == "textDocument/rename" then
                  seen.renames = seen.renames + 1
                  cb(nil, {})
                else
                  cb(nil, vim.NIL)
                end
                if notify_reply then notify_reply(mid) end
              end)
              return true, mid
            end,
            notify = function(method, params)
              if method == "workspace/didChangeConfiguration" then
                table.insert(seen.configs, params.settings)
              elseif method == "exit" and not closed then
                closed = true
                dispatchers.on_exit(0, 0)
              end
              return true
            end,
            is_closing = function() return closed end,
            terminate = function()
              if not closed then closed = true; dispatchers.on_exit(0, 0) end
            end,
          }
        end,
      })
      h.enable_fake_lsp("prev_py_lsp")

      pyo.setup({ graphics = "off", max_width = 50 })
      vim.cmd("edit " .. vim.fn.fnameescape(nb_path))
      local src = vim.api.nvim_get_current_buf()
      local vbuf = lsp_bridge.get_virtual_buf(src)

      h.wait_for(2000, function()
        return h.has_client(vbuf, "prev_py_lsp") and h.has_client(src, "pyo_lsp")
      end, "Expected prev_py_lsp and pyo_lsp on src", 20)

      local updated = lsp_bridge.refresh_python_env(nb_path, fake_py, true)
      h.assert_true(updated >= 1)
      local bcli = assert(vim.lsp.get_clients({ bufnr = vbuf, name = "prev_py_lsp" })[1])
      h.assert_eq(bcli.settings.python.pythonPath, fake_py)
      h.assert_eq(bcli.config.settings.python.pythonPath, fake_py)
      h.assert_true(#seen.configs >= 1 and seen.configs[#seen.configs].python.pythonPath == fake_py)

      -- Toggle into rendered preview -> pyo_lsp attaches and translates wrapped positions
      buffer.toggle_view(src)
      local pbuf = vim.api.nvim_get_current_buf()
      h.assert_true(lsp_bridge.attach_preview(src, pbuf, buffer.get_state(src).code_line_map))
      h.wait_for(1000, function() return h.has_client(pbuf, "pyo_lsp") end, "pyo_lsp did not attach to preview_buf", 20)

      local pcli = assert(vim.lsp.get_clients({ bufnr = pbuf, name = "pyo_lsp" })[1])
      local plines = vim.api.nvim_buf_get_lines(pbuf, 0, -1, false)
      local def_l0, alpha_col, box_def_l0, wrapped_alpha_col
      for i, line in ipairs(plines) do
        if line:find("alpha = 1", 1, true) then
          box_def_l0 = i - 1
          alpha_col = vim.fn.strchars(line:sub(1, line:find("alpha", 1, true) - 1))
        elseif line:find("= alpha", 1, true) then
          def_l0 = i - 1
          wrapped_alpha_col = vim.fn.strchars(line:sub(1, line:find("alpha", 1, true) - 1))
        end
      end
      h.assert_true(box_def_l0 ~= nil and def_l0 ~= nil and def_l0 > box_def_l0 + 1, "Expected wrapped line in code box")

      local p_def, p_ext, p_hov, p_ren
      h.client_request(pcli, "textDocument/definition", {
        textDocument = { uri = vim.uri_from_bufnr(pbuf) },
        position = { line = def_l0, character = wrapped_alpha_col },
      }, function(_, r) p_def = r or false end, pbuf)
      h.client_request(pcli, "textDocument/definition", {
        textDocument = { uri = vim.uri_from_bufnr(pbuf) },
        position = { line = box_def_l0, character = alpha_col },
      }, function(_, r) p_ext = r or false end, pbuf)
      h.client_request(pcli, "textDocument/hover", {
        textDocument = { uri = vim.uri_from_bufnr(pbuf) },
        position = { line = def_l0, character = wrapped_alpha_col },
      }, function(_, r) p_hov = r or false end, pbuf)
      h.client_request(pcli, "textDocument/rename", {
        textDocument = { uri = vim.uri_from_bufnr(pbuf) },
        position = { line = def_l0, character = wrapped_alpha_col },
        newName = "beta",
      }, function(_, r) p_ren = (r == nil) and "nil_ok" or r end, pbuf)

      h.wait_for(1500, function()
        return p_def ~= nil and p_ext ~= nil and p_hov ~= nil and p_ren ~= nil
      end, "Timed out waiting for preview LSP responses")

      h.assert_eq(seen.defs[1].position.line, 2)
      h.assert_true(seen.defs[1].position.character > 50, "Wrapped preview col must map back to real source col")
      h.assert_eq(p_def[1].uri, vim.uri_from_bufnr(pbuf))
      h.assert_eq(p_def[1].range.start.line, box_def_l0)
      h.assert_eq(p_def[1].range.start.character, alpha_col)
      h.assert_eq(p_ext[1].uri, "file:///ext/site-packages/mod.py")
      h.assert_eq(p_hov.contents.value, "preview hover")
      h.assert_eq(p_ren, "nil_ok")
      h.assert_eq(seen.renames, 0)

      lsp_bridge.detach_preview(src, pbuf)
      h.assert_false(h.has_client(pbuf, "pyo_lsp"))
      vim.cmd("bwipeout! " .. pbuf)
      vim.cmd("bwipeout! " .. src)
      pyo.setup({ graphics = "off" })
    end)
  end)
end
