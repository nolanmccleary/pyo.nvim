return function(T)
  local h = T.helpers
  local notebook = require("pyo.notebook")
  local pyo = require("pyo")
  local render = require("pyo.render")
  local widgets = require("pyo.widgets")

  T.describe("render", function(it)
    it("renders highlights, plaintext stubs (stream/error/widget/png/non-png/text), and resolves theme hex", function()
      render.setup_highlights()
      local hex = render.resolve_hl_hex("Normal", "#123456")
      h.assert_match(hex, "^#%x%x%x%x%x%x$")

      local tmp = h.mk_tmp_dir("ren_stubs")
      local p = h.write_nb(tmp .. "/stubs.ipynb", {
        {
          cell_type = "markdown", id = "m1", metadata = {},
          source = { "# H1\n", "**foo** plain **bar**\n", "``a ` b``\n" },
        },
        {
          cell_type = "code", execution_count = 1, id = "c1", metadata = {},
          source = { "plot()\n" },
          outputs = {
            { output_type = "stream", name = "stdout", text = { "out1\n", "out2\n" } },
            { output_type = "error", ename = "ValueError", evalue = "line 1\nline 2", traceback = {} },
            { output_type = "display_data", metadata = {}, data = { ["image/png"] = h.DUMMY_PNG_1X1_B64 } },
            { output_type = "display_data", metadata = {}, data = { ["image/jpeg"] = "/9j/4AAQ" } },
            { output_type = "display_data", metadata = {}, data = { ["text/html"] = "<table><tr><th>Col</th></tr><tr><td>Val</td></tr></table>", ["text/plain"] = "<IPython.core.display.HTML object>" } },
            { output_type = "execute_result", execution_count = 1, metadata = {}, data = { ["text/plain"] = "plain_ok" } },
          },
        },
      })
      vim.cmd("edit " .. vim.fn.fnameescape(p))
      local buf = vim.api.nvim_get_current_buf()
      local st = assert(require("pyo.buffer").get_state(buf))
      render.highlight_plaintext(buf)
      render.render_plaintext_stubs(buf, st)

      local hl_marks = h.ns_extmarks(buf, "pyo_plaintext_hl")
      h.assert_true(#hl_marks > 0)
      local found_bt = false
      local bt_col = select(1, ("``a ` b``"):find("``a ` b``", 1, true))
      local plain_col = ("**foo** plain **bar**"):find("plain", 1, true) - 1
      for _, m in ipairs(hl_marks) do
        if m[4] and m[4].hl_group == "PyoMdCode" and m[3] == 0 and m[4].end_col == #"``a ` b``" then
          found_bt = true
        end
        if m[2] == 2 and m[4] and m[4].hl_group == "PyoMdBold" then
          h.assert_false(m[3] <= plain_col and m[4].end_col > plain_col)
        end
      end
      h.assert_true(bt_col ~= nil and found_bt)

      local stub_marks = h.ns_extmarks(buf, "pyo_plaintext_stubs")
      local stub_texts = {}
      for _, m in ipairs(stub_marks) do
        for _, vl in ipairs((m[4] and m[4].virt_lines) or {}) do
          table.insert(stub_texts, tostring(vl[1] and vl[1][1] or ""))
        end
      end
      local joined = h.lines_join(stub_texts)
      h.assert_contains(joined, "[stdout]")
      h.assert_contains(joined, "[error] ValueError")
      h.assert_contains(joined, "image/png 1x1")
      h.assert_contains(joined, "image/jpeg")
      h.assert_contains(joined, "[html table] Col")
      h.assert_contains(joined, "plain_ok")

      -- Rendered preview renders text/html table cleanly instead of <IPython.core.display.HTML object>
      local html_pbuf = vim.api.nvim_create_buf(false, true)
      render.render_buffer(html_pbuf, st, pyo.config, -1, 1.0, 1.0)
      local hp_joined = h.lines_join(vim.api.nvim_buf_get_lines(html_pbuf, 0, -1, false))
      h.assert_contains(hp_joined, "│ Col │")
      h.assert_contains(hp_joined, "│ Val │")
      h.assert_false(hp_joined:find("<IPython.core.display.HTML object>", 1, true) ~= nil)
    end)

    it("handles vim.NIL guards, non-PNG queuing, standalone markdown buffer, and clear_all", function()
      local pbuf = vim.api.nvim_create_buf(false, true)
      local st_nil = {
        kind = "ipynb",
        bufnr = pbuf,
        filepath = "/tmp/nil_test.ipynb",
        latex_sizes = {},
        nb = {
          nbformat = 4, nbformat_minor = 5,
          cells = {
            {
              cell_type = "code", code_num = 1, source = "1/0", status = "error",
              execution_count = vim.NIL, elapsed_ms = vim.NIL,
              outputs = {
                { output_type = "execute_result", data = { ["image/png"] = vim.NIL, ["text/plain"] = vim.NIL } },
                { output_type = "display_data", data = { ["image/jpeg"] = "/9j/4AAQSkZJRgABAQAAAQABAAD=" } },
              },
            },
          },
        },
      }
      local pending
      h.with_kitty_transport(function()
        pending = render.render_buffer(pbuf, st_nil, { graphics = "kitty", driver = { enabled = true } }, -1, 1.0, 1.0)
      end)
      local found_jpg = false
      for _, blk in ipairs(pending) do
        if blk.kind == "image" and blk.mime == "image/jpeg" then
          found_jpg = true
        end
      end
      h.assert_true(found_jpg)

      -- render_markdown_buffer + clear_all
      local mdbuf = vim.api.nvim_create_buf(false, true)
      render.render_markdown_buffer(mdbuf, { raw_lines = { "# Standalone", "", "Body" }, filepath = "/tmp/s.md", latex_sizes = {} }, pyo.config, -1, 1.0, 1.0)
      h.assert_contains(h.lines_join(vim.api.nvim_buf_get_lines(mdbuf, 0, -1, false)), "Standalone")
      render.clear_all(mdbuf)
      h.assert_eq(#h.ns_extmarks(mdbuf, "pyo_rendered"), 0)
    end)

    it("patches widgets in-place across duplicate lines and diffs middle lines incrementally", function()
      local tmp = h.mk_tmp_dir("perf_w")
      local nb_path = tmp .. "/perf_widget.ipynb"
      local raw = h.write_nb(nb_path, {
        { cell_type = "markdown", id = "m1", metadata = {}, source = { "# Title One\n", "\n", "Formula $x_1$.\n" } },
        { cell_type = "code", id = "c1", metadata = {}, execution_count = 1, source = { "interact()\n" },
          outputs = { { output_type = "display_data", data = { ["application/vnd.jupyter.widget-view+json"] = { model_id = "sl_1" } }, metadata = {} } } },
        { cell_type = "code", id = "c2", metadata = {}, execution_count = 2, source = { "print('tail')\n" },
          outputs = {
            { output_type = "display_data", data = { ["application/vnd.jupyter.widget-view+json"] = { model_id = "sl_1" } }, metadata = {} },
            { output_type = "stream", name = "stdout", text = "line A\n" },
          } },
      })
      local parsed = assert(notebook.parse_ipynb(h.read_file(raw)))
      widgets.handle_comm_open(nb_path, "sl_1", "jupyter.widget", {
        _model_name = "FloatSliderModel", description = "freq", min = 0.0, max = 10.0, step = 0.5, value = 2.0,
      })

      local pbuf = vim.api.nvim_create_buf(false, true)
      local st = { kind = "ipynb", filepath = nb_path, nb = parsed, preview_buf = pbuf, pending_clear = {}, latex_sizes = {} }
      render.render_buffer(pbuf, st, { max_width = 72 }, -1, 1.0, 1.0)
      local orig_cnt = vim.api.nvim_buf_line_count(pbuf)

      local w_lines = {}
      for lnr, winfo in pairs(st.widget_lines or {}) do
        if winfo.comm_id == "sl_1" then table.insert(w_lines, lnr) end
      end
      h.assert_eq(#w_lines, 2)

      widgets.handle_comm_msg(nb_path, "sl_1", "update", { value = 7.5 }, nil)
      h.assert_true(render.patch_widget_lines(pbuf, st, "sl_1"))
      for _, lnr in ipairs(w_lines) do
        h.assert_contains(vim.api.nvim_buf_get_lines(pbuf, lnr - 1, lnr, false)[1], "7.5")
      end

      -- Same line-count diff + grow/shrink preserving suffix extmarks
      parsed.cells[3].outputs[2].text = "line B\n"
      render.render_buffer(pbuf, st, { max_width = 72 }, -1, 1.0, 1.0)
      h.assert_eq(vim.api.nvim_buf_line_count(pbuf), orig_cnt)

      parsed.cells[2].outputs[2] = { output_type = "stream", name = "stdout", text = "extra1\nextra2\nextra3\n" }
      render.render_buffer(pbuf, st, { max_width = 72 }, -1, 1.0, 1.0)
      h.assert_eq(vim.api.nvim_buf_line_count(pbuf), orig_cnt + 3)
      local tail_line = vim.api.nvim_buf_get_lines(pbuf, -2, -1, false)[1]
      h.assert_contains(tail_line, "line B")
      local ns_r = vim.api.nvim_create_namespace("pyo_rendered")
      h.assert_true(#vim.api.nvim_buf_get_extmarks(pbuf, ns_r, { orig_cnt + 2, 0 }, { orig_cnt + 2, -1 }, {}) >= 1)

      parsed.cells[2].outputs[2] = nil
      render.render_buffer(pbuf, st, { max_width = 72 }, -1, 1.0, 1.0)
      h.assert_eq(vim.api.nvim_buf_line_count(pbuf), orig_cnt)
    end)
  end)
end
