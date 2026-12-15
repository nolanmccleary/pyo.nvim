return function(T)
  local h = T.helpers
  local notebook = require("pyo.notebook")

  T.describe("notebook", function(it)
    it("round-trips code, markdown, raw, trailing newlines, CRLF, and extra keys", function()
      local raw = [[{
 "cells": [
  {"cell_type": "markdown", "metadata": {}, "source": ["# Title\n"]},
  {"cell_type": "raw", "id": "raw1", "metadata": {}, "source": ["raw block\n"]},
  {"cell_type": "code", "execution_count": 1, "metadata": {}, "outputs": [], "source": ["x = 1 + 2\n", "x\n"]}
 ],
 "custom_top": "keep_me",
 "metadata": {},
 "nbformat": 4,
 "nbformat_minor": 5
}]]
      local nb = assert(notebook.parse_ipynb(raw))
      h.assert_eq(nb.extra.custom_top, "keep_me")
      local pt, ranges = notebook.to_plaintext(nb)
      h.assert_eq(#ranges, 3)
      notebook.from_plaintext(nb, pt)
      local ser = notebook.serialize_ipynb(nb)
      h.assert_contains(ser, '"x = 1 + 2\\n"')
      h.assert_contains(ser, '"x\\n"')
      h.assert_contains(ser, '"custom_top": "keep_me"')
      h.assert_contains(ser, '"cell_type": "raw"')

      local nl_nb = assert(notebook.parse_ipynb('{"cells":[{"cell_type":"markdown","id":"md1","metadata":{},"source":["$$a = b$$\\n","\\n"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}'))
      notebook.from_plaintext(nl_nb, notebook.to_plaintext(nl_nb))
      local nl_ser = notebook.serialize_ipynb(nl_nb)
      h.assert_contains(nl_ser, '"$$a = b$$\\n",\n    "\\n"')

      local crlf = assert(notebook.parse_ipynb('{"cells":[{"cell_type":"code","execution_count":null,"id":"c1","metadata":{},"outputs":[],"source":["x = 1\\r\\n","\\r\\n"]},{"cell_type":"code","execution_count":null,"id":"c2","metadata":{},"outputs":[],"source":["y = 2\\n"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}'))
      h.assert_eq(crlf.cells[1].source, "x = 1\n")
      notebook.from_plaintext(crlf, notebook.to_plaintext(crlf))
      local cx_re = assert(notebook.parse_ipynb(notebook.serialize_ipynb(crlf)))
      h.assert_eq(cx_re.cells[1].source, "x = 1\n")
    end)

    it("prevents output stealing, preserves [] vs {}, handles string[] source and vim.NIL", function()
      local nb = assert(notebook.parse_ipynb([[{
 "cells": [
  {"cell_type": "markdown", "id": "md-orig-1", "metadata": {}, "source": ["# Old heading\n"]},
  {"cell_type": "code", "execution_count": 7, "id": "code-orig-1", "metadata": {"tags": []},
   "outputs": [{"name": "stdout", "output_type": "stream", "text": ["keep me\n"]}], "source": ["a = 1\n"]}
 ],
 "metadata": {"custom_empty_list": [], "custom_empty_dict": {}},
 "nbformat": 4,
 "nbformat_minor": 5
}]]))
      notebook.from_plaintext(nb, {
        "# %% [markdown]", '"""', "# Inserted heading", '"""', "",
        "# %%", "new_top_cell = 99", "",
        "# %% [markdown]", '"""', "# Old heading", '"""', "",
        "# %% [1]", "a = 1",
      })
      h.assert_eq(#nb.cells, 4)
      h.assert_true(type(nb.cells[1].id) == "string" and #nb.cells[1].id >= 8)
      h.assert_eq(nb.cells[3].id, "md-orig-1")
      h.assert_eq(nb.cells[2].source, "new_top_cell = 99")
      h.assert_eq(#nb.cells[2].outputs, 0)
      h.assert_eq(nb.cells[2].execution_count, nil)
      h.assert_eq(nb.cells[4].id, "code-orig-1")
      h.assert_eq(nb.cells[4].execution_count, 7)
      h.assert_eq(#nb.cells[4].outputs, 1)

      local ser = notebook.serialize_ipynb(nb)
      h.assert_contains(ser, '"custom_empty_list": []')
      h.assert_contains(ser, '"custom_empty_dict": {}')
      h.assert_contains(ser, '"tags": []')

      -- Null metadata + sparse objects + string[] source
      local nil_nb = assert(notebook.parse_ipynb('{"cells":[{"cell_type":null,"id":null,"metadata":{},"outputs":[],"source":"x=1"}],"metadata":{},"nbformat":null,"nbformat_minor":null}'))
      h.assert_eq(nil_nb.nbformat, 4)
      h.assert_eq(nil_nb.nbformat_minor, 5)
      h.assert_false(notebook.serialize_ipynb(nil_nb):find("vim.NIL", 1, true) ~= nil)

      local enc_sp = notebook.serialize_ipynb({
        nbformat = 4, nbformat_minor = 5, indent = " ",
        metadata = { [1] = "numkey", tag = "mix" },
        cells = { { cell_type = "code", code_num = 1, id = "c1", metadata = vim.empty_dict(), source = { "x = 1\n", "y = 2\n" }, execution_count = 1, outputs = {}, extra = { sparse = { [1] = "a", [3] = "c" } } } },
      })
      h.assert_contains(enc_sp, '"1": "numkey"')
      h.assert_contains(enc_sp, '"3": "c"')
      local p_sp = assert(notebook.parse_ipynb(enc_sp))
      h.assert_eq(p_sp.cells[1].source, "x = 1\ny = 2")
    end)

    it("refuses nbformat v3, JSON arrays, invalid JSON, and locks failed edit buffers", function()
      local v3_json = '{"nbformat":3,"nbformat_minor":0,"metadata":{},"worksheets":[{"cells":[{"cell_type":"code","input":["x=1"]}]}]}'
      local v3_nb, v3_err = notebook.parse_ipynb(v3_json)
      h.assert_eq(v3_nb, nil)
      h.assert_contains(v3_err:lower(), "upgrade")
      h.assert_contains(v3_err, "v4")

      for _, bad in ipairs({ "[1, 2, 3]", "[]", "{bad json", '{"cells": 123, "nbformat": 4}' }) do
        local p, err = notebook.parse_ipynb(bad)
        h.assert_eq(p, nil)
        h.assert_true(type(err) == "string")
      end

      local tmp = h.mk_tmp_dir("v3")
      local v3_path = h.write_file(tmp .. "/legacy_v3.ipynb", v3_json)
      local ok_e, err_e = pcall(vim.cmd, "edit " .. vim.fn.fnameescape(v3_path))
      h.assert_false(ok_e)
      h.assert_contains(tostring(err_e), "Unsupported nbformat v3")
      local b = vim.api.nvim_get_current_buf()
      h.assert_true(vim.b[b].pyo_read_failed)
      h.assert_false(vim.bo[b].modifiable)
      h.assert_true(vim.bo[b].readonly)
      require("pyo.buffer").on_buf_write(b, v3_path)
      pcall(vim.cmd, "write!")
      h.assert_eq(h.read_file(v3_path), v3_json)
    end)

    it("handles triple quotes, # fallback, header helpers, empty v4, and parse_range", function()
      h.assert_eq(notebook.match_cell_header("# %%timeit"), nil)
      h.assert_eq(notebook.match_cell_header("# %% [markdown]"), "[markdown]")

      local md_magic = assert(notebook.parse_ipynb('{"cells":[{"cell_type":"markdown","id":"m1","metadata":{},"source":"\\"\\"\\"doc\\"\\"\\"\\n\'\'\'other\'\'\'\\n%%timeit\\nx=1"}],"metadata":{},"nbformat":4,"nbformat_minor":5}'))
      notebook.from_plaintext(md_magic, notebook.to_plaintext(md_magic))
      h.assert_eq(#md_magic.cells, 1)
      h.assert_contains(md_magic.cells[1].source, "%%timeit")

      local pt_triple = { "# %% [1]", 's = """', "# %% [2] fake", '"""', "a = '''", "# %% fake2", "'''", "", "# %% [2]", "z = 3" }
      local pnb = assert(notebook.parse_ipynb(""))
      local pr = notebook.from_plaintext(pnb, pt_triple)
      h.assert_eq(#pnb.cells, 2)
      h.assert_eq(#pr, 2)
      h.assert_contains(pnb.cells[1].source, "# %% [2] fake")

      local empty_v4 = assert(notebook.parse_ipynb('{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}'))
      h.assert_eq(notebook.code_cell_count(empty_v4), 0)
      local ept, er = notebook.to_plaintext(empty_v4)
      h.assert_tbl_eq(ept, { "" })
      h.assert_eq(#er, 0)
      notebook.from_plaintext(empty_v4, ept)
      h.assert_eq(#empty_v4.cells, 0)

      notebook.from_plaintext(empty_v4, { "# %%", "a=1", "# %% [markdown]", '"""', "hi", '"""', "# %%", "b=2" })
      notebook.renumber(empty_v4)
      h.assert_eq(notebook.code_cell_count(empty_v4), 2)
      h.assert_eq(notebook.get_code_cell(empty_v4, 2).source, "b=2")

      local _, rerr = notebook.parse_range("", 2)
      h.assert_contains(rerr, ":Jr")
      h.assert_tbl_eq(notebook.parse_range("2-1", 2), { 2, 1 })
      h.assert_eq(notebook.parse_range("1", 0), nil)
      h.assert_eq(notebook.parse_range("5", 2), nil)
      h.assert_eq(notebook.parse_range("bad", 2), nil)
    end)

    it("restores deleted cell metadata via graveyard and prevents stale-header output stealing", function()
      local nb = assert(notebook.parse_ipynb([[{
 "cells": [
  {"cell_type": "code", "execution_count": 1, "id": "c1", "metadata": {},
   "outputs": [{"name": "stdout", "output_type": "stream", "text": ["OUT_A\n"]}], "source": ["a = 1\n"]},
  {"cell_type": "code", "execution_count": 2, "id": "c2", "metadata": {},
   "outputs": [{"name": "stdout", "output_type": "stream", "text": ["OUT_B\n"]}], "source": ["b = 2\n"]}
 ],
 "metadata": {},
 "nbformat": 4,
 "nbformat_minor": 5
}]]))

      -- Delete cell 1 -> sync -> restore cell 1 -> sync (repeated cycles)
      for _ = 1, 2 do
        notebook.from_plaintext(nb, { "# %% [2]", "b = 2" })
        h.assert_eq(#nb.cells, 1)
        h.assert_eq(nb.cells[1].id, "c2")
        h.assert_eq(nb.cells[1].execution_count, 2)
        h.assert_tbl_eq(nb.cells[1].outputs[1].text, { "OUT_B\n" })

        notebook.from_plaintext(nb, { "# %% [1]", "a = 1", "", "# %% [2]", "b = 2" })
        h.assert_eq(#nb.cells, 2)
        h.assert_eq(nb.cells[1].id, "c1")
        h.assert_eq(nb.cells[1].execution_count, 1)
        h.assert_tbl_eq(nb.cells[1].outputs[1].text, { "OUT_A\n" })
        h.assert_eq(nb.cells[2].id, "c2")
        h.assert_eq(nb.cells[2].execution_count, 2)
        h.assert_tbl_eq(nb.cells[2].outputs[1].text, { "OUT_B\n" })
      end

      -- Insert new cell above stale [1]/[2] headers and sync twice without swapping/dropping
      local stale_lines = { "# %%", "x = 0", "", "# %% [1]", "a = 1", "", "# %% [2]", "b = 2" }
      for _ = 1, 2 do
        notebook.from_plaintext(nb, stale_lines)
        h.assert_eq(#nb.cells, 3)
        h.assert_eq(nb.cells[1].source, "x = 0")
        h.assert_eq(#nb.cells[1].outputs, 0)
        h.assert_eq(nb.cells[1].execution_count, nil)
        h.assert_eq(nb.cells[2].id, "c1")
        h.assert_eq(nb.cells[2].execution_count, 1)
        h.assert_tbl_eq(nb.cells[2].outputs[1].text, { "OUT_A\n" })
        h.assert_eq(nb.cells[3].id, "c2")
        h.assert_eq(nb.cells[3].execution_count, 2)
        h.assert_tbl_eq(nb.cells[3].outputs[1].text, { "OUT_B\n" })
      end

      -- Deleting an empty cell and adding a new empty # %% cell must not resurrect outputs/ID from graveyard
      local nb_empty = assert(notebook.parse_ipynb([[{
 "cells": [
  {"cell_type": "code", "execution_count": 5, "id": "empty-old", "metadata": {},
   "outputs": [{"name": "stdout", "output_type": "stream", "text": ["stale\n"]}], "source": []},
  {"cell_type": "code", "execution_count": 6, "id": "keep-c", "metadata": {},
   "outputs": [], "source": ["k = 1\n"]}
 ],
 "metadata": {},
 "nbformat": 4,
 "nbformat_minor": 5
}]]))
      notebook.from_plaintext(nb_empty, { "# %% [2]", "k = 1" })
      h.assert_eq(#nb_empty.cells, 1)
      notebook.from_plaintext(nb_empty, { "# %% [1]", "k = 1", "", "# %%", "" })
      h.assert_eq(#nb_empty.cells, 2)
      h.assert_true(nb_empty.cells[2].id ~= "empty-old")
      h.assert_eq(#nb_empty.cells[2].outputs, 0)
      h.assert_eq(nb_empty.cells[2].execution_count, nil)

      h.assert_false(notebook.serialize_ipynb(nb):find("_deleted_cells", 1, true) ~= nil)
    end)

    it("handles UTF-8 BOM, dual-quote markdown with %%, parser 4-quote/continuation, edited shifted cells, and >64 graveyard", function()
      local bom_nb = assert(notebook.parse_ipynb("\239\187\191" .. '{"cells":[{"cell_type":"code","id":"b1","metadata":{},"outputs":[],"source":"x=1"}],"metadata":{},"nbformat":4,"nbformat_minor":5}'))
      h.assert_eq(#bom_nb.cells, 1)
      h.assert_eq(bom_nb.cells[1].source, "x=1")

      -- Markdown containing standalone """ and ''' plus %% line roundtrips as 1 markdown cell
      local md_dual = notebook.new()
      md_dual.cells = {
        { cell_type = "markdown", id = "md-dual", metadata = vim.empty_dict(), source = '"""\n\'\'\'\n%% [1]\n    """\nkept' },
      }
      local pt_dual = notebook.to_plaintext(md_dual)
      notebook.from_plaintext(md_dual, pt_dual)
      h.assert_eq(#md_dual.cells, 1)
      h.assert_eq(md_dual.cells[1].cell_type, "markdown")
      h.assert_contains(md_dual.cells[1].source, "%% [1]")

      -- Indented """ in markdown fenced code block does not close triple; unquoted ## Sub + blank fallback lines preserved
      local md_fence = notebook.new()
      notebook.from_plaintext(md_fence, {
        "# %% [markdown]", '"""', "```python", '    """', "```", "# %% [9]", '"""',
        "", "# %% [markdown]", "## Subheading",
        "", "# %% [markdown]", "# line1", "", "# line2",
      })
      h.assert_eq(#md_fence.cells, 3)
      h.assert_contains(md_fence.cells[1].source, "# %% [9]")
      h.assert_eq(md_fence.cells[2].source, "## Subheading")
      h.assert_eq(md_fence.cells[3].source, "line1\n\nline2")

      -- scan_python_triple: 4-quote string + backslash short-string continuation
      local sc = notebook.new_line_scanner()
      local t1 = sc.step_py('s = """a"""" + """b"""')
      h.assert_eq(t1, nil)
      sc.reset("code")
      sc.step_py('s = "hello \\')
      h.assert_eq(sc.header_or_triple("# %% [2]"), nil)
      sc.step_py('"""')
      h.assert_eq(sc.py_triple, nil)

      -- Inserting cell above # %% [1] then editing # %% [1] preserves c1's outputs/ID
      local shift_nb = assert(notebook.parse_ipynb([[{
 "cells": [
  {"cell_type": "code", "execution_count": 4, "id": "orig-1", "metadata": {"tag": "v"},
   "outputs": [{"name": "stdout", "output_type": "stream", "text": ["KEEP\n"]}], "source": ["a = 1\n"]}
 ],
 "metadata": {},
 "nbformat": 4,
 "nbformat_minor": 5
}]]))
      notebook.to_plaintext(shift_nb)
      notebook.from_plaintext(shift_nb, { "# %%", "x = 0", "", "# %% [1]", "a = 1" })
      notebook.from_plaintext(shift_nb, { "# %%", "x = 0", "", "# %% [1]", "a = 99" })
      h.assert_eq(#shift_nb.cells, 2)
      h.assert_eq(#shift_nb.cells[1].outputs, 0)
      h.assert_eq(shift_nb.cells[2].id, "orig-1")
      h.assert_eq(shift_nb.cells[2].execution_count, 4)
      h.assert_tbl_eq(shift_nb.cells[2].outputs[1].text, { "KEEP\n" })

      -- >64-cell unclosed docstring transient edit recovers all cells when closed
      local big_cells = {}
      local big_pt_open = { "# %% [1]", '"""', "oops" }
      local big_pt_closed = {}
      for i = 1, 70 do
        table.insert(big_cells, {
          cell_type = "code",
          code_num = i,
          id = "big-" .. i,
          metadata = vim.empty_dict(),
          execution_count = i,
          outputs = { { output_type = "stream", name = "stdout", text = { "o" .. i } } },
          source = "v" .. i .. " = " .. i,
        })
        if i > 1 then
          vim.list_extend(big_pt_open, { "", "# %% [" .. i .. "]", "v" .. i .. " = " .. i })
        end
        vim.list_extend(big_pt_closed, { "# %% [" .. i .. "]", "v" .. i .. " = " .. i, "" })
      end
      local big_nb = { nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(), cells = big_cells }
      notebook.from_plaintext(big_nb, big_pt_open)
      h.assert_eq(#big_nb.cells, 1)
      notebook.from_plaintext(big_nb, big_pt_closed)
      h.assert_eq(#big_nb.cells, 70)
      h.assert_eq(big_nb.cells[2].id, "big-2")
      h.assert_eq(big_nb.cells[70].id, "big-70")
      h.assert_eq(big_nb.cells[2].execution_count, 2)
    end)
  end)
end
