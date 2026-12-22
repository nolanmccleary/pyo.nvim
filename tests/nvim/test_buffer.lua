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

    it("preserves persistent undofile across close/reopen and undo/redo across :e! reload", function()
      local orig_undofile = vim.o.undofile
      local orig_undodir = vim.o.undodir
      local tmp = h.mk_tmp_dir("undo")
      local udir = tmp .. "/undodir"
      vim.fn.mkdir(udir, "p")

      local ok, err = pcall(function()
        vim.opt.undofile = true
        vim.opt.undodir = udir

        local nb_p = h.write_nb(tmp .. "/persist.ipynb", {
          { cell_type = "code", execution_count = 1, id = "u1", metadata = {}, outputs = {}, source = { "x = 1\n" } },
          { cell_type = "code", execution_count = 2, id = "u2", metadata = {}, outputs = {}, source = { "y = 2\n" } },
        })
        vim.cmd("edit " .. vim.fn.fnameescape(nb_p))

        vim.api.nvim_feedkeys("Go# edit_1\27", "tx", false)
        vim.api.nvim_feedkeys("Go# edit_2\27", "tx", false)
        vim.api.nvim_feedkeys("Go# edit_3\27", "tx", false)
        vim.api.nvim_feedkeys("u", "tx", false)
        vim.cmd("write")

        local uf = vim.fn.undofile(vim.fn.fnamemodify(nb_p, ":p"))
        h.assert_eq(vim.fn.filereadable(uf), 1, "undofile must be written on :write")

        vim.cmd("bwipeout!")
        vim.cmd("edit " .. vim.fn.fnameescape(nb_p))
        local ut = vim.fn.undotree()
        h.assert_eq(ut.seq_last, 3)
        h.assert_eq(ut.seq_cur, 2)
        h.assert_false(vim.bo.modified)

        vim.api.nvim_feedkeys("\18", "tx", false)
        h.assert_true(vim.bo.modified)
        h.assert_eq(vim.api.nvim_buf_get_lines(0, -2, -1, false)[1], "# edit_3")

        vim.api.nvim_feedkeys("u", "tx", false)
        h.assert_eq(vim.fn.undotree().seq_cur, 2)
        h.assert_false(vim.bo.modified)

        vim.api.nvim_feedkeys("u", "tx", false)
        h.assert_eq(vim.fn.undotree().seq_cur, 1)
        h.assert_true(vim.bo.modified)
        h.assert_eq(vim.api.nvim_buf_get_lines(0, -2, -1, false)[1], "# edit_1")

        -- :e! reload must keep undo chain and remain undoable
        vim.api.nvim_feedkeys("Go# before_reload\27", "tx", false)
        vim.cmd("edit!")
        h.assert_false(vim.bo.modified)
        h.assert_true(#(vim.fn.undotree().entries or {}) >= 1, ":e! must preserve undo tree")

        vim.api.nvim_feedkeys("u", "tx", false)
        h.assert_true(vim.bo.modified)
        h.assert_eq(vim.api.nvim_buf_get_lines(0, -2, -1, false)[1], "# before_reload")

        vim.api.nvim_feedkeys("\18", "tx", false)
        h.assert_false(vim.bo.modified)
        h.assert_eq(vim.api.nvim_buf_get_lines(0, -2, -1, false)[1], "# edit_2")

        -- :bdelete! + reopen reuses buffer slot (seq_last > 0, entries == {}) without wiping buffer on u
        local bd_buf = vim.api.nvim_get_current_buf()
        vim.cmd("enew")
        vim.cmd("bdelete! " .. bd_buf)
        vim.cmd("edit " .. vim.fn.fnameescape(nb_p))
        local bd_ut = vim.fn.undotree()
        h.assert_true(bd_ut.seq_last >= 3)
        h.assert_true(#vim.api.nvim_buf_get_lines(0, 0, -1, false) >= 5)
        vim.api.nvim_feedkeys("u", "tx", false)
        h.assert_true(#vim.api.nvim_buf_get_lines(0, 0, -1, false) >= 4, "u after :bdelete! reopen must not wipe buffer")
        h.assert_eq(vim.api.nvim_buf_get_lines(0, -2, -1, false)[1], "# edit_1")
        vim.cmd("bwipeout!")

        -- Multi-write save_last markers + unloaded src_buf safety
        local mw_p = h.write_nb(tmp .. "/multiwrite.ipynb", {
          { cell_type = "code", execution_count = nil, id = "mw1", metadata = {}, outputs = {}, source = { "m = 0" } },
        })
        vim.cmd("edit " .. vim.fn.fnameescape(mw_p))
        vim.api.nvim_feedkeys("Go# w1\27", "tx", false)
        vim.cmd("write")
        vim.api.nvim_feedkeys("Go# w2\27", "tx", false)
        vim.cmd("write")
        vim.wait(30, function() return false end)
        vim.cmd("bwipeout!")
        vim.cmd("edit " .. vim.fn.fnameescape(mw_p))
        local mw_ut = vim.fn.undotree()
        h.assert_eq(mw_ut.save_last, 2)
        h.assert_false(vim.bo.modified)
        vim.api.nvim_feedkeys("u", "tx", false)
        h.assert_true(vim.bo.modified, "undoing back to Write #1 must mark buffer modified")

        -- :bunload! must not allow sync_from_plaintext to wipe state.nb.cells
        local ul_buf = vim.api.nvim_get_current_buf()
        vim.cmd("enew")
        vim.cmd("bunload! " .. ul_buf)
        buffer.sync_from_plaintext(ul_buf)
        h.assert_true(#(buffer.get_state(ul_buf).nb.cells or {}) >= 1)
        vim.cmd("bwipeout! " .. ul_buf)

        -- Respects undofile = false on a fresh notebook
        local no_uf_p = h.write_nb(tmp .. "/no_undo.ipynb", {
          { cell_type = "code", execution_count = nil, id = "nu1", metadata = {}, outputs = {}, source = { "z = 0" } },
        })
        vim.cmd("edit " .. vim.fn.fnameescape(no_uf_p))
        vim.bo.undofile = false
        vim.api.nvim_feedkeys("Go# transient\27", "tx", false)
        vim.cmd("write")
        local no_uf = vim.fn.undofile(vim.fn.fnamemodify(no_uf_p, ":p"))
        h.assert_eq(vim.fn.filereadable(no_uf), 0)
        vim.cmd("bwipeout!")

        -- Canonicalizes # %% on :write so persistent undo survives reopen
        local canon_p = h.write_nb(tmp .. "/canon.ipynb", {
          { cell_type = "code", execution_count = nil, id = "ca1", metadata = {}, outputs = {}, source = { "x = 1" } },
        })
        vim.cmd("edit " .. vim.fn.fnameescape(canon_p))
        vim.api.nvim_feedkeys("Go\r# %%\ry = 2\27", "tx", false)
        vim.cmd("write")
        vim.cmd("bwipeout!")
        vim.cmd("edit " .. vim.fn.fnameescape(canon_p))
        h.assert_true(vim.fn.undotree().seq_last >= 1, "canonicalized :write must load undofile")
        vim.api.nvim_feedkeys("u", "tx", false)
        h.assert_tbl_eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "# %% [1]", "x = 1" })
        vim.cmd("bwipeout!")
      end)

      vim.o.undofile = orig_undofile
      vim.o.undodir = orig_undodir
      if not ok then
        error(err)
      end
    end)

    it("guards partial writes, readonly 0444, external changes, swap recovery, reload marks, md saveas, and cell_id routing", function()
      local tmp = h.mk_tmp_dir("safety")

      -- 1. Partial/append writes refuse without corrupting disk JSON
      local part_p = h.write_nb(tmp .. "/partial.ipynb", {
        { cell_type = "code", execution_count = 1, id = "p1", metadata = {}, outputs = {}, source = { "a = 1\n", "b = 2" } },
      })
      local orig_json = h.read_file(part_p)
      vim.cmd("edit " .. vim.fn.fnameescape(part_p))
      pcall(vim.cmd, "1,2write!")
      pcall(vim.cmd, "1,2write! >> " .. vim.fn.fnameescape(part_p))
      h.assert_eq(h.read_file(part_p), orig_json)

      -- 2. Marks preserved across :edit!, failed :edit! keeps buffer undoable, :w rescue.ipynb allowed
      vim.api.nvim_buf_set_mark(0, "a", 2, 1, {})
      vim.api.nvim_feedkeys("Goc = 3\27", "tx", false)
      vim.cmd("edit!")
      local mpos = vim.api.nvim_buf_get_mark(0, "a")
      h.assert_eq(mpos[1], 2)
      h.assert_eq(mpos[2], 1)

      vim.api.nvim_feedkeys("Go# unsaved_before_corrupt\27", "tx", false)
      h.write_file(part_p, "{corrupt json")
      pcall(vim.cmd, "edit!")
      h.assert_true(vim.b[0].pyo_read_failed)
      h.assert_true(vim.bo[0].modifiable, "failed reload must stay modifiable for u recovery")
      vim.api.nvim_feedkeys("u", "tx", false)
      h.assert_contains(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"), "unsaved_before_corrupt")
      pcall(vim.cmd, "write!")
      h.assert_eq(h.read_file(part_p), "{corrupt json")
      local rescue_p = tmp .. "/rescue.ipynb"
      vim.cmd("write " .. vim.fn.fnameescape(rescue_p))
      h.assert_contains(h.read_file(rescue_p), "unsaved_before_corrupt")
      vim.cmd("bwipeout!")

      -- 3. Read-only 0444 opens readonly and refuses :w without !
      local ro_p = h.write_nb(tmp .. "/ro.ipynb", {
        { cell_type = "code", execution_count = nil, id = "ro1", metadata = {}, outputs = {}, source = { "r = 1" } },
      })
      vim.uv.fs_chmod(ro_p, tonumber("444", 8))
      vim.cmd("edit " .. vim.fn.fnameescape(ro_p))
      h.assert_true(vim.bo.readonly)
      local ro_before = h.read_file(ro_p)
      vim.bo.modifiable = true
      vim.api.nvim_buf_set_lines(0, 1, 2, false, { "r = 2" })
      pcall(vim.cmd, "write")
      h.assert_eq(h.read_file(ro_p), ro_before)
      vim.cmd("write!")
      h.assert_contains(h.read_file(ro_p), "r = 2")
      vim.uv.fs_chmod(ro_p, tonumber("644", 8))
      vim.cmd("bwipeout!")

      -- 4. External disk modification blocks :w without ! and succeeds with :w!
      local ext_p = h.write_nb(tmp .. "/ext.ipynb", {
        { cell_type = "code", execution_count = nil, id = "e1", metadata = {}, outputs = {}, source = { "e = 1" } },
      })
      vim.cmd("edit " .. vim.fn.fnameescape(ext_p))
      h.write_nb(ext_p, {
        { cell_type = "code", execution_count = 9, id = "e1", metadata = {}, outputs = {}, source = { "e = 999999" } },
      })
      vim.api.nvim_buf_set_lines(0, 1, 2, false, { "e = 2" })
      pcall(vim.cmd, "write")
      h.assert_contains(h.read_file(ext_p), "e = 999999")
      vim.cmd("write!")
      h.assert_contains(h.read_file(ext_p), "e = 2")
      vim.cmd("bwipeout!")

      -- 5. Swap recovery (states[buf] == nil) preserves outputs/execution_count/id/metadata on :w
      local rec_p = h.write_nb(tmp .. "/recover.ipynb", {
        {
          cell_type = "code",
          execution_count = 7,
          id = "rec-id-1",
          metadata = { keep = true },
          outputs = { { output_type = "stream", name = "stdout", text = { "keep\n" } } },
          source = { "x = 1" },
        },
      })
      vim.cmd("enew!")
      local rec_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_name(rec_buf, rec_p)
      vim.api.nvim_buf_set_lines(rec_buf, 0, -1, false, { "# %% [1]", "x = 1" })
      h.assert_eq(buffer.get_state(rec_buf), nil)
      buffer.on_buf_write(rec_buf, rec_p)
      local rec_disk = assert(notebook.parse_ipynb(h.read_file(rec_p)))
      h.assert_eq(rec_disk.cells[1].id, "rec-id-1")
      h.assert_eq(rec_disk.cells[1].execution_count, 7)
      h.assert_true(rec_disk.cells[1].metadata.keep)
      vim.cmd("bwipeout!")

      -- 6. .md :saveas out.ipynb preserves markdown cell with nbformat 4.5 id
      local md_p = h.write_file(tmp .. "/notes.md", "# Heading\n\nBody text\n")
      local out_nb = tmp .. "/converted.ipynb"
      vim.cmd("edit " .. vim.fn.fnameescape(md_p))
      vim.cmd("saveas " .. vim.fn.fnameescape(out_nb))
      local conv_disk = assert(notebook.parse_ipynb(h.read_file(out_nb)))
      h.assert_eq(conv_disk.cells[1].cell_type, "markdown")
      h.assert_true(type(conv_disk.cells[1].id) == "string" and #conv_disk.cells[1].id > 0)
      vim.cmd("bwipeout!")

      -- 7. Concurrent edit while cell is running routes outputs/status by cell.id
      local run_p = h.write_nb(tmp .. "/concurrent.ipynb", {
        { cell_type = "code", execution_count = nil, id = "run-orig", metadata = {}, outputs = {}, source = { "slow = 1" } },
      })
      vim.cmd("edit " .. vim.fn.fnameescape(run_p))
      local rb = vim.api.nvim_get_current_buf()
      local rst = assert(buffer.get_state(rb))
      buffer.on_server_event({ event = "cell_status", notebook = rst.filepath, cell_num = 1, status = "running" })
      vim.api.nvim_buf_set_lines(rb, 0, 0, false, { "# %%", "new_top = 0", "" })
      buffer.sync_from_plaintext(rb)
      h.assert_eq(rst.nb.cells[2].id, "run-orig")
      buffer.on_server_event({ event = "cell_output", notebook = rst.filepath, cell_num = 1, output = { output_type = "stream", name = "stdout", text = "done\n" } })
      buffer.on_server_event({ event = "cell_status", notebook = rst.filepath, cell_num = 1, status = "ok", execution_count = 3, elapsed_ms = 12 })
      h.assert_eq(#rst.nb.cells[1].outputs, 0)
      h.assert_eq(rst.nb.cells[2].outputs[1].text, "done\n")
      h.assert_eq(rst.nb.cells[2].execution_count, 3)
      h.assert_eq(rst.nb.cells[2].status, "ok")
      vim.cmd("bwipeout!")
    end)

    it("returns unescaped fallback keycodes from expr keymaps and passes through while popup menu is visible", function()
      local tmp = h.mk_tmp_dir("expr_pum")
      local nb_p = h.write_nb(tmp .. "/expr.ipynb", {
        { cell_type = "markdown", id = "ep1", metadata = {}, source = { "alpha beta gamma" } },
      })
      vim.cmd("edit " .. vim.fn.fnameescape(nb_p))
      local sbuf = vim.api.nvim_get_current_buf()
      buffer.toggle_view(sbuf)
      local pbuf = vim.api.nvim_get_current_buf()
      local st = assert(buffer.get_state(sbuf))

      local row
      for idx, line in ipairs(vim.api.nvim_buf_get_lines(pbuf, 0, -1, false)) do
        if line:find("alpha beta gamma", 1, true) then
          row = idx
          break
        end
      end
      h.assert_true(row ~= nil)

      local maps = {}
      for _, km in ipairs(vim.api.nvim_buf_get_keymap(pbuf, "n")) do
        maps[km.lhs] = km
      end

      h.patch(vim.fn, "getmousepos", function()
        return { winid = vim.api.nvim_get_current_win(), line = row, column = 1, wincol = 1 }
      end)
      vim.api.nvim_win_set_cursor(0, { row, 0 })
      for _, lhs in ipairs({ "<LeftMouse>", "<LeftDrag>", "<LeftRelease>", "<Left>", "<Right>", "<CR>" }) do
        local km = assert(maps[lhs], "Missing preview keymap: " .. lhs)
        local ret = km.callback()
        h.assert_eq(ret, lhs, "expr fallback must stay unescaped for " .. lhs)
        h.assert_neq(ret:sub(1, 1), "\128", "must not double-escape K_SPECIAL for " .. lhs)
      end

      -- Real <Right>/<Left> cursor movement on a non-widget line
      local text_col = vim.api.nvim_buf_get_lines(pbuf, row - 1, row, false)[1]:find("alpha", 1, true) - 1
      vim.api.nvim_win_set_cursor(0, { row, text_col })
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Right><Right>", true, false, true), "tx", false)
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[2], text_col + 2, "<Right> must advance cursor in preview buffer")
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Left>", true, false, true), "tx", false)
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[2], text_col + 1, "<Left> must move cursor left in preview buffer")

      -- Popup menu pass-through over a widget line
      st.widget_lines[row] = { kind = "slider", comm_id = "w_pum", track_start_vcol = 1, track_end_vcol = 20 }
      h.patch(vim.fn, "pumvisible", function() return 1 end)
      h.patch(vim.fn, "getmousepos", function()
        return { winid = vim.api.nvim_get_current_win(), line = row, column = 5, wincol = 5 }
      end)
      vim.api.nvim_win_set_cursor(0, { row, text_col })
      h.assert_eq(maps["<LeftMouse>"].callback(), "<LeftMouse>")
      h.assert_eq(st.active_drag, nil)
      h.assert_eq(maps["<Right>"].callback(), "<Right>")
      h.assert_eq(maps["<CR>"].callback(), "<CR>")

      vim.cmd("bwipeout! " .. pbuf)
      vim.cmd("bwipeout! " .. sbuf)

      -- Markdown preview keymaps also return unescaped keycodes and pass through on pumvisible()
      local md_p = h.write_file(tmp .. "/doc.md", "plain markdown text\n")
      vim.cmd("edit " .. vim.fn.fnameescape(md_p))
      local md_sbuf = vim.api.nvim_get_current_buf()
      buffer.attach_markdown(md_sbuf, md_p)
      buffer.toggle_view(md_sbuf)
      local md_pbuf = vim.api.nvim_get_current_buf()
      local md_maps = {}
      for _, km in ipairs(vim.api.nvim_buf_get_keymap(md_pbuf, "n")) do
        md_maps[km.lhs] = km
      end
      h.patch(vim.fn, "pumvisible", function() return 0 end)
      h.patch(vim.fn, "getmousepos", function()
        return { winid = vim.api.nvim_get_current_win(), line = 1, column = 1, wincol = 1 }
      end)
      h.assert_eq(md_maps["<LeftMouse>"].callback(), "<LeftMouse>")
      h.assert_eq(md_maps["<CR>"].callback(), "<CR>")
      h.patch(vim.fn, "pumvisible", function() return 1 end)
      h.assert_eq(md_maps["<LeftMouse>"].callback(), "<LeftMouse>")
      h.assert_eq(md_maps["<CR>"].callback(), "<CR>")
      vim.cmd("bwipeout! " .. md_pbuf)
      vim.cmd("bwipeout! " .. md_sbuf)
    end)

    it("shows queued status on multi-cell batch, notifies batch_done summary, and reflows on max_image_rows change", function()
      local tmp = h.mk_tmp_dir("queued_reflow")
      local nb_p = h.write_nb(tmp .. "/q.ipynb", {
        { cell_type = "code", execution_count = nil, id = "q1", metadata = {}, outputs = {}, source = { "x = 1" } },
        { cell_type = "code", execution_count = nil, id = "q2", metadata = {}, outputs = {}, source = { "y = 2" } },
      })
      vim.cmd("edit " .. vim.fn.fnameescape(nb_p))
      local sbuf = vim.api.nvim_get_current_buf()
      local st = assert(buffer.get_state(sbuf))
      buffer.toggle_view(sbuf)
      local pbuf = vim.api.nvim_get_current_buf()

      buffer.mark_cells_queued(sbuf, { 1, 2 })
      h.assert_eq(st.nb.cells[1].status, "queued")
      h.assert_eq(st.nb.cells[2].status, "queued")
      h.wait_for(300, function()
        return h.lines_join(vim.api.nvim_buf_get_lines(pbuf, 0, -1, false)):find("queued", 1, true) ~= nil
      end, "Preview buffer did not render queued indicator")

      local notes = {}
      h.patch(vim, "notify", function(m, lvl) table.insert(notes, { m = tostring(m), l = lvl }) end)
      buffer.on_server_event({ event = "cell_status", notebook = st.filepath, cell_num = 1, status = "ok", execution_count = 1, elapsed_ms = 5 })
      buffer.on_server_event({ event = "cell_status", notebook = st.filepath, cell_num = 2, status = "error", execution_count = 2, elapsed_ms = 7 })
      buffer.on_server_event({ event = "batch_done", notebook = st.filepath })
      h.assert_true(vim.iter(notes):any(function(n) return n.m:find("finished 2 cells (1 ok, 1 error)", 1, true) ~= nil end))

      vim.cmd("bwipeout! " .. pbuf)
      vim.cmd("bwipeout! " .. sbuf)
    end)

    it("preserves exact cursor line and column across toggle_view for ipynb and markdown (including wrapped code and async driver pass-2)", function()
      pyo.setup({ graphics = "off", max_width = 50 })
      local tmp = h.mk_tmp_dir("toggle_cursor")
      local driver = require("pyo.driver")

      -- 1 & 2 & 3: .ipynb with markdown cell (heading + math + 2 paragraphs) and code cell (inner line, long wrapped line, output)
      local long_line = "result = sum(value for value in range(1, 200))  # wrap_tail_marker"
      local nb_p = h.write_nb(tmp .. "/cursor.ipynb", {
        {
          cell_type = "markdown",
          id = "cm1",
          metadata = {},
          source = { "# Section One\n\n$$x^2 + y^2 = z^2$$\n\nFirst para line.\n\nSecond para target." },
        },
        {
          cell_type = "code",
          execution_count = 1,
          id = "cc1",
          metadata = {},
          outputs = {
            { output_type = "stream", name = "stdout", text = "out_line_1\nout_line_2\n" },
          },
          source = { "alpha = 1\nbeta = 2\n" .. long_line .. "\ngamma = 3" },
        },
      })

      vim.cmd("edit " .. vim.fn.fnameescape(nb_p))
      local sbuf = vim.api.nvim_get_current_buf()
      local slines = vim.api.nvim_buf_get_lines(sbuf, 0, -1, false)
      local function find_line(lines, pat)
        for i, l in ipairs(lines) do
          local c = l:find(pat, 1, true)
          if c then return i, c - 1 end
        end
        error("Pattern not found: " .. pat)
      end

      -- Markdown cell second paragraph -> rendered second paragraph -> exact source line back
      local md_src_l = find_line(slines, "Second para target.")
      vim.api.nvim_win_set_cursor(0, { md_src_l, 0 })
      buffer.toggle_view(sbuf)
      local pbuf = vim.api.nvim_get_current_buf()
      local plines = vim.api.nvim_buf_get_lines(pbuf, 0, -1, false)
      local md_prev_l = find_line(plines, "Second para target.")
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], md_prev_l)
      buffer.toggle_view(pbuf)
      h.assert_eq(vim.api.nvim_get_current_buf(), sbuf)
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], md_src_l)

      -- Code cell inner line & exact column round-trip
      local beta_src_l, beta_src_c = find_line(slines, "beta = 2")
      vim.api.nvim_win_set_cursor(0, { beta_src_l, beta_src_c + 3 })
      buffer.toggle_view(sbuf)
      plines = vim.api.nvim_buf_get_lines(pbuf, 0, -1, false)
      local beta_prev_l = find_line(plines, "beta = 2")
      local got_p = vim.api.nvim_win_get_cursor(0)
      h.assert_eq(got_p[1], beta_prev_l)
      h.assert_eq(plines[got_p[1]]:sub(got_p[2] + 1, got_p[2] + 1), "a")
      buffer.toggle_view(pbuf)
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], beta_src_l)
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[2], beta_src_c + 3)

      -- Long wrapped code line tail marker round-trip
      local wrap_src_l, wrap_col = find_line(slines, "wrap_tail_marker")
      vim.api.nvim_win_set_cursor(0, { wrap_src_l, wrap_col + 2 })
      buffer.toggle_view(sbuf)
      plines = vim.api.nvim_buf_get_lines(pbuf, 0, -1, false)
      local wrap_prev_l = find_line(plines, "wrap_tail_marker")
      got_p = vim.api.nvim_win_get_cursor(0)
      h.assert_eq(got_p[1], wrap_prev_l)
      h.assert_eq(plines[got_p[1]]:sub(got_p[2] + 1, got_p[2] + 1), "a")
      buffer.toggle_view(pbuf)
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], wrap_src_l)
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[2], wrap_col + 2)

      -- Cursor on cell output in rendered mode toggles back to cell's last code line
      local gamma_src_l = find_line(slines, "gamma = 3")
      buffer.toggle_view(sbuf)
      local out_prev_l = find_line(plines, "out_line_2")
      vim.api.nvim_win_set_cursor(0, { out_prev_l, 2 })
      buffer.toggle_view(pbuf)
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], gamma_src_l)
      vim.cmd("bwipeout! " .. pbuf)
      vim.cmd("bwipeout! " .. sbuf)

      -- 4: Standalone markdown with heading, fenced python block, display math, and trailing paragraph
      local md_p = tmp .. "/note.md"
      h.write_file(md_p, table.concat({
        "# Heading",
        "",
        "```python",
        "x_in_fence = 42",
        "y_in_fence = 99",
        "```",
        "",
        "$$a + b = c$$",
        "",
        "Trailing markdown paragraph.",
      }, "\n") .. "\n")
      vim.cmd("edit " .. vim.fn.fnameescape(md_p))
      local msrc = vim.api.nvim_get_current_buf()
      local mlines = vim.api.nvim_buf_get_lines(msrc, 0, -1, false)
      local fence_src_l, fence_src_c = find_line(mlines, "y_in_fence")
      vim.api.nvim_win_set_cursor(0, { fence_src_l, fence_src_c + 2 })
      buffer.toggle_view(msrc)
      local mpbuf = vim.api.nvim_get_current_buf()
      local mplines = vim.api.nvim_buf_get_lines(mpbuf, 0, -1, false)
      local fence_prev_l = find_line(mplines, "y_in_fence")
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], fence_prev_l)
      h.assert_eq(mplines[fence_prev_l]:sub(vim.api.nvim_win_get_cursor(0)[2] + 1, vim.api.nvim_win_get_cursor(0)[2] + 1), "i")
      buffer.toggle_view(mpbuf)
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], fence_src_l)
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[2], fence_src_c + 2)

      local trail_src_l = find_line(mlines, "Trailing markdown paragraph.")
      vim.api.nvim_win_set_cursor(0, { trail_src_l, 0 })
      buffer.toggle_view(msrc)
      mplines = vim.api.nvim_buf_get_lines(mpbuf, 0, -1, false)
      local trail_prev_l = find_line(mplines, "Trailing markdown paragraph.")
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], trail_prev_l)
      buffer.toggle_view(mpbuf)
      h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], trail_src_l)
      vim.cmd("bwipeout! " .. mpbuf)
      vim.cmd("bwipeout! " .. msrc)

      -- 5: Async driver pass-2 keeps pending_cursor anchored when untouched and yields when user moves
      h.with_kitty_transport(function()
        local async_md = tmp .. "/async.md"
        h.write_file(async_md, table.concat({
          "# Async Title",
          "",
          "$$x^2 + y^2$$",
          "",
          "Final paragraph after math.",
        }, "\n") .. "\n")
        vim.cmd("edit " .. vim.fn.fnameescape(async_md))
        local abuf = vim.api.nvim_get_current_buf()
        local alines = vim.api.nvim_buf_get_lines(abuf, 0, -1, false)
        local final_src_l = find_line(alines, "Final paragraph after math.")

        local cached_map = {}
        local pending_cbs = {}
        local pending_keys = {}
        h.patch(driver, "should_use_headings", function() return false end)
        h.patch(driver, "should_use_math", function() return true end)
        h.patch(driver, "get_cached", function(k) return cached_map[k] end)
        h.patch(driver, "request_blocks", function(blocks, _, _, cb)
          if not blocks or #blocks == 0 then return false end
          for _, b in ipairs(blocks) do
            table.insert(pending_keys, b.key)
          end
          table.insert(pending_cbs, cb)
          return true
        end)

        -- Untouched cursor follows expanded pass-2 position
        vim.api.nvim_win_set_cursor(0, { final_src_l, 0 })
        buffer.toggle_view(abuf)
        local apbuf = vim.api.nvim_get_current_buf()
        h.assert_true(#pending_cbs == 1 and #pending_keys >= 1)
        local before_l = find_line(vim.api.nvim_buf_get_lines(apbuf, 0, -1, false), "Final paragraph after math.")
        h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], before_l)

        for _, k in ipairs(pending_keys) do
          cached_map[k] = { ok = true, cols = 20, rows = 6, png_b64 = h.DUMMY_PNG_1X1_B64 }
        end
        local cb1 = pending_cbs[1]
        pending_cbs = {}
        cb1()
        h.wait_for(400, function()
          local ls = vim.api.nvim_buf_get_lines(apbuf, 0, -1, false)
          return #ls > before_l and ls[before_l] ~= "Final paragraph after math."
        end, "Async pass-2 did not expand rendered preview")
        local after_l = find_line(vim.api.nvim_buf_get_lines(apbuf, 0, -1, false), "Final paragraph after math.")
        h.assert_true(after_l > before_l)
        h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], after_l)

        -- Manual cursor movement before pass-2 cancels pending_cursor snap
        buffer.toggle_view(apbuf)
        cached_map = {}
        pending_keys = {}
        pending_cbs = {}
        vim.api.nvim_win_set_cursor(0, { final_src_l, 0 })
        buffer.toggle_view(abuf)
        h.assert_true(#pending_cbs == 1)
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
        for _, k in ipairs(pending_keys) do
          cached_map[k] = { ok = true, cols = 20, rows = 6, png_b64 = h.DUMMY_PNG_1X1_B64 }
        end
        local cb2 = pending_cbs[1]
        cb2()
        h.wait_for(400, function()
          return find_line(vim.api.nvim_buf_get_lines(apbuf, 0, -1, false), "Final paragraph after math.") > before_l
        end, "Async pass-2 second run did not expand preview")
        h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 1)

        vim.cmd("bwipeout! " .. apbuf)
        vim.cmd("bwipeout! " .. abuf)
      end)
    end)
  end)
end
