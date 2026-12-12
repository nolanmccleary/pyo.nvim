return function(T)
  local h = T.helpers
  local pyo = require("pyo")
  local buffer = require("pyo.buffer")
  local graphics = require("pyo.graphics")
  local markdown = require("pyo.markdown")
  local notebook = require("pyo.notebook")
  local server = require("pyo.server")

  T.describe("buffer", function(it)
    it("navigates hot links, #anchors, missing targets, vim.ui.open, and <C-o> jumplist", function()
      local tmp = h.mk_tmp_dir("nav")
      local nb_a = h.write_nb(tmp .. "/a.ipynb", {
        { cell_type = "markdown", id = "ma", metadata = {}, source = { "[TOC](./b.ipynb) and [Ext](https://example.com) and [Miss](./nope.md)\n\n# Target Heading\n\nBody." } },
        { cell_type = "code", id = "ca", execution_count = nil, metadata = {}, outputs = {}, source = { "a = 1" } },
      })
      h.write_nb(tmp .. "/b.ipynb", {
        { cell_type = "markdown", id = "mb", metadata = {}, source = { "<center><h1>TOC</h1></center>\n\n[**Back**](./a.ipynb#target-heading)" } },
        { cell_type = "code", id = "cb", execution_count = nil, metadata = {}, outputs = {}, source = { "b = 2" } },
      })

      vim.cmd("edit " .. vim.fn.fnameescape(nb_a))
      local src_a = vim.api.nvim_get_current_buf()
      buffer.toggle_view(src_a)
      local pbuf_a = vim.api.nvim_get_current_buf()
      h.assert_contains(vim.api.nvim_buf_get_name(pbuf_a), "pyo://preview/")

      -- Locate line containing [TOC] and click <CR>
      local lines_a = vim.api.nvim_buf_get_lines(pbuf_a, 0, -1, false)
      local toc_row, toc_col = nil, 2
      for idx, l in ipairs(lines_a) do
        local c = l:find("TOC", 1, true)
        if c then toc_row, toc_col = idx, c - 1; break end
      end
      h.assert_true(toc_row ~= nil)
      vim.api.nvim_win_set_cursor(0, { toc_row, toc_col })
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "tx", false)
      h.wait_for(500, function()
        return vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf()):find("/b.ipynb", 1, true) ~= nil
      end, "Hot link <CR> must navigate to rendered b.ipynb")
      local pbuf_b = vim.api.nvim_get_current_buf()

      -- Test gf back with #target-heading anchor
      local lines_b = vim.api.nvim_buf_get_lines(pbuf_b, 0, -1, false)
      local back_row
      for idx, l in ipairs(lines_b) do
        if l:find("Back", 1, true) then back_row = idx; break end
      end
      h.assert_true(back_row ~= nil)
      vim.api.nvim_win_set_cursor(0, { back_row, 2 })
      vim.api.nvim_feedkeys("gf", "tx", false)
      h.wait_for(500, function() return vim.api.nvim_get_current_buf() == pbuf_a end, "gf must return to pbuf_a")
      local jrow = vim.api.nvim_win_get_cursor(0)[1]
      h.assert_contains(vim.api.nvim_buf_get_lines(pbuf_a, jrow - 1, jrow, false)[1], "Target Heading")

      -- <C-o> jumps back in jumplist to pbuf_b
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-o>", true, false, true), "tx", false)
      h.wait_for(500, function() return vim.api.nvim_get_current_buf() == pbuf_b end, "<C-o> must return to pbuf_b")

      -- External link opens via vim.ui.open; missing link warns cleanly
      local opened_urls = {}
      h.patch(vim.ui, "open", function(url) table.insert(opened_urls, url) end)
      local warns = {}
      h.patch(vim, "notify", function(m, lvl) table.insert(warns, { m = m, l = lvl }) end)
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      buffer.toggle_view(pbuf_b)
      -- Follow external & missing links on a markdown file preview
      local md_file = h.write_file(tmp .. "/doc.md", "# Doc\n\n[Ext](https://example.com)   [Miss](./missing.md)\n")
      vim.cmd("edit " .. vim.fn.fnameescape(md_file))
      local md_src = vim.api.nvim_get_current_buf()
      buffer.attach_markdown(md_src, md_file)
      buffer.toggle_view(md_src)
      local md_pbuf = vim.api.nvim_get_current_buf()
      local ml = vim.api.nvim_buf_get_lines(md_pbuf, 0, -1, false)
      for r, l in ipairs(ml) do
        local ec = l:find("Ext", 1, true)
        local mc = l:find("Miss", 1, true)
        if ec then
          vim.api.nvim_win_set_cursor(0, { r, ec - 1 })
          vim.api.nvim_feedkeys("gx", "tx", false)
        end
        if mc then
          vim.api.nvim_win_set_cursor(0, { r, mc - 1 })
          vim.api.nvim_feedkeys("gx", "tx", false)
        end
      end
      h.wait_for(500, function() return #opened_urls == 1 and #warns >= 1 end, "Expected vim.ui.open and missing link warning")
      h.assert_eq(opened_urls[1], "https://example.com")
    end)

    it("supports :enew, :w copy isolation, :saveas, :nohidden, :e!, and .ipynb->.md rename", function()
      local tmp = h.mk_tmp_dir("saveas")
      vim.cmd("enew!")
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "# %% [1]", "z = 123" })
      local s1 = tmp .. "/created.ipynb"
      local s2 = tmp .. "/renamed.ipynb"
      vim.cmd("write " .. vim.fn.fnameescape(s1))
      h.assert_eq(vim.fn.filereadable(s1), 1)
      h.assert_eq(assert(notebook.parse_ipynb(h.read_file(s1))).cells[1].source, "z = 123")
      vim.cmd("saveas " .. vim.fn.fnameescape(s2))
      local cur_b = vim.api.nvim_get_current_buf()
      h.assert_contains(buffer.get_state(cur_b).filepath, "renamed.ipynb")
      vim.api.nvim_buf_delete(cur_b, { force = true })

      -- :w copy does not hijack original buffer
      local orig_p = h.write_nb(tmp .. "/orig.ipynb", { { cell_type = "code", execution_count = nil, id = "c1", metadata = {}, outputs = {}, source = "a = 1" } })
      local copy_p = tmp .. "/copy.ipynb"
      vim.cmd("edit " .. vim.fn.fnameescape(orig_p))
      local obuf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(obuf, 1, 2, false, { "a = 999" })
      vim.cmd("write! " .. vim.fn.fnameescape(copy_p))
      h.assert_true(vim.bo[obuf].modified)
      h.assert_contains(buffer.get_state(obuf).filepath, "orig.ipynb")

      -- :set nohidden + :Jview + :e!
      vim.o.hidden = false
      buffer.get_state(obuf).latex_sizes[1] = 2.0
      vim.cmd("Jview")
      h.assert_neq(vim.api.nvim_get_current_buf(), obuf)
      vim.cmd("Jview")
      h.assert_eq(vim.api.nvim_get_current_buf(), obuf)
      vim.o.hidden = true
      vim.cmd("edit!")
      h.assert_eq(buffer.get_state(obuf).latex_sizes[1], 2.0)

      -- on_buf_rename .ipynb -> .md clears widgets and slider keymaps
      buffer.toggle_view(obuf)
      local st = assert(buffer.get_state(obuf))
      local pbuf = st.preview_buf
      st.widget_lines = { [1] = { comm_id = "w_stale" } }
      buffer.on_buf_rename(obuf, tmp .. "/ren.md")
      h.assert_eq(next(st.widget_lines or {}), nil)
      for _, km in ipairs(vim.api.nvim_buf_get_keymap(pbuf, "n")) do
        h.assert_neq(km.lhs, "<LeftDrag>")
      end
      buffer.on_buf_unload(obuf)
    end)

    it("ignores URI-prefixed schemes, skips reflow when hidden, and supports sync/colorscheme/keymaps", function()
      local uri_buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_name(uri_buf, "virtual-scheme:///tmp/ignored.ipynb")
      vim.api.nvim_set_current_buf(uri_buf)
      vim.cmd("doautocmd BufReadCmd virtual-scheme:///tmp/ignored.ipynb")
      h.assert_eq(buffer.get_state(uri_buf), nil)

      local refresh_calls = 0
      local orig_refresh = graphics.refresh_cell_size
      h.patch(graphics, "refresh_cell_size", function(...)
        refresh_calls = refresh_calls + 1
        return orig_refresh(...)
      end)
      buffer.reflow_visible()
      h.assert_eq(refresh_calls, 0)

      -- keymaps.toggle_view binding + track_enter + sync_from_plaintext + set_latex_block_scale + reflow when visible + colorscheme
      pyo.setup({ graphics = "off", keymaps = { toggle_view = "<leader>mt" } })
      local tmp = h.mk_tmp_dir("sync")
      local nb_p = h.write_nb(tmp .. "/sync.ipynb", {
        { cell_type = "markdown", id = "m1", metadata = {}, source = { "$$x^2 + 1$$\n" } },
        { cell_type = "code", execution_count = nil, id = "c1", metadata = {}, outputs = {}, source = { "x = 1" } },
      })
      vim.cmd("edit " .. vim.fn.fnameescape(nb_p))
      local sbuf = vim.api.nvim_get_current_buf()
      buffer.track_enter(sbuf)
      local target_buf, target_st = buffer.get_target_notebook()
      h.assert_eq(target_buf, sbuf)
      h.assert_eq(target_st, buffer.get_state(sbuf))
      local ok_blk, blk_err = buffer.set_latex_block_scale(sbuf, 1, 2.0)
      h.assert_true(ok_blk, tostring(blk_err))
      h.assert_false(buffer.set_latex_block_scale(sbuf, 99, 2.0))

      buffer.toggle_view(sbuf)
      local pbuf = vim.api.nvim_get_current_buf()
      local has_plug = false
      for _, km in ipairs(vim.api.nvim_buf_get_keymap(pbuf, "n")) do
        if km.rhs and km.rhs:find("PyoToggleView", 1, true) then has_plug = true end
      end
      h.assert_true(has_plug)

      buffer.rerender_visible()
      buffer.reflow_visible()
      h.assert_true(refresh_calls >= 1)
      buffer.on_colorscheme()

      -- Edit source buffer & trigger sync_from_plaintext
      buffer.toggle_view(pbuf)
      vim.api.nvim_buf_set_lines(sbuf, 6, 7, false, { "x = 2" })
      buffer.sync_from_plaintext(sbuf)
      h.assert_eq(buffer.get_state(sbuf).nb.cells[2].source, "x = 2")
    end)

    it("handles dirty_on_execute, stdin input_request/<C-c>, and all server lifecycle events", function()
      local tmp = h.mk_tmp_dir("events")
      local nb_p = h.write_nb(tmp .. "/ev.ipynb", {
        { cell_type = "code", execution_count = nil, id = "d1", metadata = {}, outputs = {}, source = { "print(123)" } },
      })
      vim.cmd("edit " .. vim.fn.fnameescape(nb_p))
      local buf = vim.api.nvim_get_current_buf()
      local st = assert(buffer.get_state(buf))
      h.assert_false(vim.bo[buf].modified)

      buffer.on_server_event({ event = "cell_status", notebook = st.filepath, cell_num = 1, status = "running" })
      buffer.on_server_event({ event = "cell_output", notebook = st.filepath, cell_num = 1, output = { output_type = "stream", name = "stdout", text = "first\n" } })
      buffer.on_server_event({ event = "cell_status", notebook = st.filepath, cell_num = 1, status = "ok", execution_count = 1, elapsed_ms = 5 })
      h.assert_false(vim.bo[buf].modified)
      h.assert_eq(st.nb.cells[1].outputs[1].text, "first\n")

      vim.cmd("write")
      local disk = assert(notebook.parse_ipynb(h.read_file(nb_p)))
      h.assert_eq(disk.cells[1].execution_count, 1)

      pyo.setup({ graphics = "off", dirty_on_execute = true })
      vim.bo[buf].modified = false
      buffer.on_server_event({ event = "cell_clear_output", notebook = st.filepath, cell_num = 1, wait = false })
      h.assert_eq(#st.nb.cells[1].outputs, 0)
      buffer.on_server_event({ event = "cell_output", notebook = st.filepath, cell_num = 1, output = { output_type = "stream", name = "stdout", text = "second\n" } })
      buffer.on_server_event({ event = "cell_status", notebook = st.filepath, cell_num = 1, status = "ok", execution_count = 2, elapsed_ms = 6 })
      h.assert_true(vim.bo[buf].modified)

      -- Stdin input_request normal + <C-c> cancel + kernel_interrupted/restarted/server_stopped
      local replies, ints = {}, {}
      h.patch(server, "send_input_reply", function(fp, iid, val) table.insert(replies, { fp = fp, iid = iid, val = val }); return true end)
      h.patch(server, "interrupt", function(fp) table.insert(ints, fp); return true, nil end)
      buffer._set_input_handler(function(p, _pw) return (p == "CANCEL") and error("Vim:Interrupt") or ("ans:" .. p) end)

      buffer.on_server_event({ event = "input_request", notebook = st.filepath, input_id = "r1", prompt = "Name? ", password = false })
      h.wait_for(500, function() return #replies == 1 end, "input_request must reply")
      h.assert_eq(replies[1].val, "ans:Name? ")

      buffer.on_server_event({ event = "input_request", notebook = st.filepath, input_id = "r2", prompt = "CANCEL", password = false })
      h.wait_for(500, function() return #ints == 1 end, "<C-c> cancel must call server.interrupt")
      h.assert_eq(#replies, 1)

      local notes = {}
      h.patch(vim, "notify", function(m) table.insert(notes, m) end)
      buffer.on_server_event({ event = "kernel_interrupted", notebook = st.filepath })
      buffer.on_server_event({ event = "kernel_restarted", notebook = st.filepath })
      buffer.on_server_event({ event = "server_stopped" })
      h.assert_true(#notes >= 2)

      -- Regression 1: <Esc> (cancelreturn sentinel) at vim.fn.input cancels via server.interrupt
      buffer._set_input_handler(nil)
      h.patch(vim.api, "nvim_list_uis", function() return { { width = 80, height = 24 } } end)
      h.patch(vim.fn, "input", function(opts)
        return type(opts) == "table" and opts.cancelreturn or ""
      end)
      local esc_ints = {}
      h.patch(server, "interrupt", function(fp) table.insert(esc_ints, fp); return true, nil end)
      buffer.on_server_event({ event = "input_request", notebook = st.filepath, input_id = "r_esc", prompt = "Val? ", password = false })
      h.wait_for(500, function() return #esc_ints == 1 end, "<Esc> cancelreturn must trigger server.interrupt")

      -- Regression 2: newly written .ipynb via symlink receives kernel events cleanly
      local sym_real = tmp .. "/sym_real"
      local sym_alias = tmp .. "/sym_alias"
      vim.fn.mkdir(sym_real, "p")
      vim.uv.fs_symlink(sym_real, sym_alias)
      vim.cmd("enew!")
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "# %% [1]", "sym = 1" })
      local sym_nb = sym_alias .. "/fresh.ipynb"
      vim.cmd("write " .. vim.fn.fnameescape(sym_nb))
      local sym_buf = vim.api.nvim_get_current_buf()
      local sym_st = assert(buffer.get_state(sym_buf))
      buffer.on_server_event({ event = "cell_output", notebook = sym_st.filepath, cell_num = 1, output = { output_type = "stream", name = "stdout", text = "sym_ok\n" } })
      h.assert_eq(sym_st.nb.cells[1].outputs[1].text, "sym_ok\n")
    end)
  end)
end
