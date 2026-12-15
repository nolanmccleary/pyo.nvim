-- Unified, seed-reproducible Lua fuzz suite for pyo.nvim (CI + deep soak).
-- Runs either standalone (`nvim --headless ... -l tests/fuzz_lua.lua`) or via `dofile("tests/fuzz_lua.lua")`.

local SEED = tonumber(vim.env.PYO_FUZZ_SEED) or 42
local SCALE = math.max(1, tonumber(vim.env.PYO_FUZZ_SCALE) or 1)
math.randomseed(SEED)

local pyo = require("pyo")
if not pyo._did_setup then
  pyo.setup({ graphics = "off" })
end
local util = require("pyo.util")
local notebook = require("pyo.notebook")
local markdown = require("pyo.markdown")
local render = require("pyo.render")
local driver = require("pyo.driver")
local lsp = require("pyo.lsp")
local graphics = require("pyo.graphics")
local widgets = require("pyo.widgets")
local fonts = require("pyo.fonts")
local commands = require("pyo.commands")
local buffer = require("pyo.buffer")
local server = require("pyo.server")

local failures = {}
local stats = {}

local function fail(surface, case_id, msg)
  table.insert(failures, string.format("[%s #%s] %s", surface, tostring(case_id), tostring(msg)))
end

local function rand_int(lo, hi)
  return math.random(lo, hi)
end

local function choice(tbl)
  return tbl[math.random(1, #tbl)]
end

local function rand_bytes(min_len, max_len, alphabet)
  local n = rand_int(min_len, max_len)
  local out = {}
  for i = 1, n do
    if alphabet then
      local idx = rand_int(1, #alphabet)
      out[i] = alphabet:sub(idx, idx)
    else
      out[i] = string.char(rand_int(0, 255))
    end
  end
  return table.concat(out)
end

local TOKEN_POOL = {
  "{", "}", "[", "]", ":", ",", "\"", "\\", "\\\\", "\\\"", "\\n", "\\u0000", "\\uD800",
  "true", "false", "null", "0", "-1", "1e999", "NaN", "Infinity",
  "nbformat", "nbformat_minor", "cells", "cell_type", "code", "markdown", "raw",
  "source", "outputs", "metadata", "execution_count", "output_type", "stream",
  "execute_result", "display_data", "error", "data", "text/plain", "image/png",
  "image/jpeg", "image/webp", "image/gif",
  "application/vnd.jupyter.widget-view+json", "3", "4", "5", "\n", "\r", "\0",
  "# %% [code]", "# %% [markdown]", "# %% [raw]", [["""]], "'''",
  "$", "$$", "\\frac{a}{b}", "\\alpha", "\\left(", "\\right)", "\\text{x}",
  "*", "**", "_", "`", "```", "|", ">", "-", "1.", "<",
  "http://a.b", "[[ref]]", "&amp;", "&#123;", "\\$",
  "日本語", "🚀", "αβγ", "$5 and $10", "$|x|$",
  "[p](../Resources/a_(1).pdf)", "\\begin{split}", "\\begin{dcases}", "\\newline",
}

local function rand_tok_str(min_t, max_t)
  local n = rand_int(min_t, max_t)
  local out = {}
  for i = 1, n do
    out[i] = choice(TOKEN_POOL)
  end
  return table.concat(out)
end

-- 1. util.lua
do
  local u_ok = 0
  local tmp_dir = vim.fn.tempname()
  vim.fn.mkdir(tmp_dir, "p")
  local cache = util.new_fifo_cache(8)
  for i = 1, 100 * SCALE do
    local ok1, f = pcall(util.finite_num, choice({ 0, -1, 1.5, 0 / 0, 1 / 0, -1 / 0, "1", {}, nil }))
    local ok2, d = pcall(util.url_decode, choice({ "a%20b%2Fc", "%ZZ", "plain", "100%25", "" }))
    local ok3, c = pcall(util.canon_path, choice({ "", nil, tmp_dir, tmp_dir .. "/sub/../", "/nonexistent/x///" }))
    local ok4, r = pcall(util.resolve_rel_path, choice({ "", tmp_dir }), choice({ "", "a.ipynb", "/abs/b.ipynb", "sub/c.md" }))
    local ok5, w = pcall(util.strwidth, choice({ "", "ascii", "日本語 🚀 αβγ", "\t\n\0" }))
    cache.put("k" .. tostring(i % 16), i)
    local cv = cache.get("k" .. tostring(i % 16))
    if not ok1 or (f ~= nil and type(f) ~= "number") then
      fail("util.finite_num", i, tostring(f))
    elseif not ok2 or type(d) ~= "string" then
      fail("util.url_decode", i, tostring(d))
    elseif not ok3 or type(c) ~= "string" then
      fail("util.canon_path", i, tostring(c))
    elseif not ok4 or type(r) ~= "string" then
      fail("util.resolve_rel_path", i, tostring(r))
    elseif not ok5 or type(w) ~= "number" or w < 0 then
      fail("util.strwidth", i, tostring(w))
    elseif cache.size() > 8 or cv ~= i then
      fail("util.fifo_cache", i, string.format("size=%d val=%s", cache.size(), tostring(cv)))
    else
      u_ok = u_ok + 1
    end
  end
  local ok_aw1, aw_res1 = util.atomic_write(tmp_dir .. "/nested/ok.txt", "hello\n")
  local ok_aw2, _ = util.atomic_write(tmp_dir .. "/nested/ok.txt/child", "fail")
  if not ok_aw1 then
    fail("util.atomic_write_valid", 1, tostring(aw_res1))
  end
  if ok_aw2 then
    fail("util.atomic_write_invalid_parent", 2, "expected failure writing under file path")
  end
  pcall(vim.fn.delete, tmp_dir, "rf")
  stats["util"] = u_ok
end

-- 2. notebook.lua
do
  local malformed_ok = 0
  for i = 1, 150 * SCALE do
    local s
    local mode = i % 5
    if mode == 0 then
      s = rand_tok_str(0, 40)
    elseif mode == 1 then
      local d = rand_int(40, 180)
      s = string.rep("[", d) .. string.rep("]", d)
    elseif mode == 2 then
      local base = [[{"nbformat":4,"nbformat_minor":5,"metadata":{},"cells":[{"cell_type":"code","id":"c1","metadata":{},"execution_count":null,"outputs":[],"source":["x = 1"]}]}]]
      local cut = rand_int(1, #base)
      s = base:sub(1, cut) .. rand_tok_str(1, 5) .. base:sub(cut + 1)
    elseif mode == 3 then
      s = [[{"nbformat":3,"nbformat_minor":0,"worksheets":[{"cells":[]}]}]]
    else
      s = rand_bytes(0, 120)
    end
    local ok, nb_or_err = pcall(notebook.parse_ipynb, s)
    if not ok then
      fail("notebook.parse_ipynb", i, "uncaught error: " .. tostring(nb_or_err))
    else
      malformed_ok = malformed_ok + 1
    end
  end
  stats["notebook.parse_ipynb_malformed"] = malformed_ok

  local rt_ok = 0
  for i = 1, 150 * SCALE do
    local num_cells = rand_int(0, 10)
    local cells = {}
    for c = 1, num_cells do
      local ctype = choice({ "code", "markdown", "raw" })
      local nlines = rand_int(0, 5)
      local src = {}
      for l = 1, nlines do
        local line = choice({
          "x = 1",
          's = """hello',
          'still_in_triple"""',
          "# %% [code] fake header inside code",
          "# %% [markdown]",
          "$x^2 + \\alpha$",
          "$$\\int_0^1 x\\,dx$$",
          "",
          "line\rwith\rcr",
          "unicode: αβγ 🚀",
        })
        if l < nlines then
          line = line .. "\n"
        end
        src[l] = line
      end
      local cell = {
        cell_type = ctype,
        metadata = (c % 2 == 0) and { custom = { a = 1, empty_arr = {} } } or {},
        source = (i % 5 == 0) and table.concat(src) or src,
      }
      if i % 3 ~= 0 then
        cell.id = "cell-" .. tostring(c)
      end
      if ctype == "code" then
        cell.execution_count = (c % 2 == 0) and c or vim.NIL
        cell.outputs = {}
        if c % 4 == 0 then
          table.insert(cell.outputs, { output_type = "stream", name = "stdout", text = { "out\n" } })
        elseif c % 4 == 1 then
          local mime = choice({ "image/png", "image/jpeg", "image/webp", "image/gif" })
          table.insert(cell.outputs, {
            output_type = "display_data",
            metadata = {},
            data = { [mime] = "/9j/4AAQSkZJRg==", ["text/plain"] = "<Figure>" },
          })
        elseif c % 4 == 2 then
          table.insert(cell.outputs, {
            output_type = "error",
            ename = "ValueError",
            evalue = "bad",
            traceback = { "ValueError: bad" },
          })
        end
      end
      cells[c] = cell
    end
    local nb_in = { nbformat = 4, nbformat_minor = 5, metadata = {}, cells = cells }
    local ok_ser1, raw1 = pcall(notebook.serialize_ipynb, nb_in)
    if not ok_ser1 or type(raw1) ~= "string" then
      fail("notebook.serialize1", i, tostring(raw1))
    else
      local ok_p1, parsed1, perr1 = pcall(notebook.parse_ipynb, raw1)
      if not ok_p1 or not parsed1 then
        fail("notebook.parse1", i, tostring(parsed1) .. " " .. tostring(perr1))
      else
        local ok_pt, lines, ranges = pcall(notebook.to_plaintext, parsed1)
        if not ok_pt or type(lines) ~= "table" or type(ranges) ~= "table" then
          fail("notebook.to_plaintext", i, tostring(lines))
        else
          local edited = {}
          for idx, l in ipairs(lines) do
            if idx % 7 == 0 and rand_int(1, 3) == 1 then
              table.insert(edited, "# %% [code] [99]")
              table.insert(edited, "injected = True")
            end
            if rand_int(1, 10) ~= 1 then
              table.insert(edited, l)
            end
          end
          local ok_fp, fp_ranges = pcall(notebook.from_plaintext, parsed1, edited)
          if not ok_fp or type(fp_ranges) ~= "table" then
            fail("notebook.from_plaintext", i, tostring(fp_ranges))
          else
            local ok_ser2, raw2 = pcall(notebook.serialize_ipynb, parsed1)
            if not ok_ser2 or type(raw2) ~= "string" then
              fail("notebook.serialize2", i, tostring(raw2))
            else
              local ok_p2, parsed2, perr2 = pcall(notebook.parse_ipynb, raw2)
              if not ok_p2 or not parsed2 or type(parsed2.cells) ~= "table" then
                fail("notebook.parse2", i, tostring(parsed2) .. " " .. tostring(perr2))
              else
                local bad_out = false
                for ci, c in ipairs(parsed2.cells) do
                  if c.cell_type == "code" and c.outputs ~= nil and type(c.outputs) ~= "table" then
                    fail("notebook.outputs_type", i .. "." .. ci, type(c.outputs))
                    bad_out = true
                    break
                  end
                end
                if not bad_out then
                  rt_ok = rt_ok + 1
                end
              end
            end
          end
        end
      end
    end
  end
  stats["notebook.v4_roundtrip"] = rt_ok

  local pr_ok = 0
  for i = 1, 150 * SCALE do
    local max_c = rand_int(0, 20)
    local arg = choice({
      "", " ", "0", "-1", "1", "999999999999999", "1-3", "3-1", "1-1",
      "0-2", "1-99", "-5-2", "a-b", "1--2", "1,2,3", rand_tok_str(1, 6),
    })
    local ok, res = pcall(notebook.parse_range, arg, max_c)
    local ok_h, _ = pcall(notebook.parse_cell_header, arg)
    local ok_t, _ = pcall(notebook.scan_python_triple, arg, choice({ nil, '"""', "'''" }))
    if not ok or not ok_h or not ok_t then
      fail("notebook.helpers", i, tostring(res))
    else
      local bounds_ok = true
      if res ~= nil then
        for _, v in ipairs(res) do
          if type(v) ~= "number" or v < 1 or v > max_c or math.floor(v) ~= v then
            fail("notebook.parse_range_bounds", i, "invalid cell index " .. tostring(v) .. " max=" .. tostring(max_c))
            bounds_ok = false
            break
          end
        end
      end
      if bounds_ok then
        pr_ok = pr_ok + 1
      end
    end
  end
  stats["notebook.parse_range"] = pr_ok
end

-- 3. markdown.lua + render.lua + driver.lua key/wire
do
  render.setup_highlights()
  local md_ok = 0
  local buf = vim.api.nvim_create_buf(false, true)
  local ns = vim.api.nvim_create_namespace("pyo_fuzz_md")
  for i = 1, 150 * SCALE do
    local nlines = rand_int(1, 20)
    local raw_lines = {}
    for l = 1, nlines do
      local mode = rand_int(1, 6)
      if mode == 1 then
        raw_lines[l] = string.rep("#", rand_int(1, 8)) .. " " .. rand_tok_str(1, 8)
      elseif mode == 2 then
        raw_lines[l] = "| " .. rand_tok_str(1, 4) .. " | " .. rand_tok_str(1, 4) .. " |"
      elseif mode == 3 then
        raw_lines[l] = "> " .. choice({ "[!NOTE]", "[!WARNING]", "[!IMPORTANT]", "" }) .. " " .. rand_tok_str(1, 8)
      elseif mode == 4 then
        raw_lines[l] = choice({ "```python", "```", "$$", "$x_1 + \\frac{1}{2}$", "\\begin{equation}", "$5 and $10" }) .. rand_tok_str(0, 5)
      elseif mode == 5 then
        raw_lines[l] = "[lbl" .. l .. "]: https://example.com/" .. tostring(l)
      else
        raw_lines[l] = rand_tok_str(0, 12)
      end
      raw_lines[l] = raw_lines[l]:gsub("[\r\n%z]", " ")
    end

    local ctx = {
      lines = {},
      hl_ops = {},
      link_lines = {},
      link_spans = {},
      anchors = {},
      width = rand_int(12, 120),
      use_driver_inline_math = (i % 3 == 0),
      latex_inline_scale = choice({ 0.5, 1.0, 1.5, 3.0 }),
      latex_inline_base_factor = 1.32,
      pending_driver_blocks = {},
    }
    local ok, err = pcall(markdown.render, raw_lines, ctx)
    if not ok then
      fail("markdown.render", i, tostring(err))
    else
      local bad = false
      for li, line in ipairs(ctx.lines) do
        if type(line) ~= "string" or line:find("[\r\n%z]") then
          fail("markdown.line_invalid", i .. "." .. li, tostring(line))
          bad = true
          break
        end
      end
      if not bad then
        for hi, op in ipairs(ctx.hl_ops) do
          if type(op.line) ~= "number" or op.line < 0 or op.line >= #ctx.lines then
            fail("markdown.hl_line_oob", i .. "." .. hi, tostring(op.line) .. "/" .. tostring(#ctx.lines))
            bad = true
            break
          end
          local line_len = #ctx.lines[op.line + 1]
          if type(op.col) ~= "number" or type(op.end_col) ~= "number"
            or op.col < 0 or op.end_col < op.col or op.end_col > line_len then
            fail("markdown.hl_col_oob", i .. "." .. hi,
              string.format("line=%d col=%s end_col=%s len=%d hl=%s",
                op.line, tostring(op.col), tostring(op.end_col), line_len, tostring(op.hl)))
            bad = true
            break
          end
        end
      end
      if not bad then
        local ok_lines, err_lines = pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, ctx.lines)
        if not ok_lines then
          fail("markdown.buf_set_lines", i, tostring(err_lines))
          bad = true
        else
          vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
          for _, op in ipairs(ctx.hl_ops) do
            local ok_ext, ext_err = pcall(vim.api.nvim_buf_set_extmark, buf, ns, op.line, op.col, {
              end_col = op.end_col,
              hl_group = op.hl,
            })
            if not ok_ext then
              fail("markdown.extmark", i, tostring(ext_err))
              bad = true
              break
            end
          end
        end
      end
      if not bad then
        local ok_t, t_res = pcall(markdown.tex_to_unicode, rand_tok_str(1, 15))
        local ok_c, c_res = pcall(markdown.count_math_blocks, raw_lines)
        if not ok_t or type(t_res) ~= "string" then
          fail("markdown.tex_to_unicode", i, tostring(t_res))
        elseif not ok_c or type(c_res) ~= "number" then
          fail("markdown.count_math_blocks", i, tostring(c_res))
        else
          md_ok = md_ok + 1
        end
      end
    end
  end
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  stats["markdown.render"] = md_ok

  -- render.lua (plaintext + full render_buffer + non-PNG data_b64 cache + driver.make_key)
  local rbuf = vim.api.nvim_create_buf(false, true)
  local pbuf = vim.api.nvim_create_buf(false, true)
  local r_ok = 0
  local orig_graphics_opts = { graphics = "off" }
  local ok_rb_loop, err_rb_loop = pcall(function()
    graphics.setup({ graphics = "kitty", tmux_auto_passthrough = false })
    graphics._set_test_transport(function() return true end)
    driver.setup({ graphics = "kitty", driver = { enabled = true, disk_cache = false } })

    for i = 1, 60 * SCALE do
      local lines = {}
      local ranges = {}
      local cur = 1
      local cells = {}
      for c = 1, rand_int(1, 5) do
        local kind = choice({ "code", "markdown", "raw" })
        local header = kind == "code" and ("# %% [code] [" .. c .. "]") or ("# %% [" .. kind .. "]")
        table.insert(lines, header)
        local s_line = cur + 1
        local src_lines = {}
        for _ = 1, rand_int(1, 3) do
          local ln = choice({
            "print('hi')",
            "$$x^2 + y^2 = z^2$$",
            "inline $a_1 + b_2$ math",
            "# Heading",
            'triple = """abc',
            'end"""',
            "regular text",
          })
          table.insert(lines, ln)
          table.insert(src_lines, ln)
        end
        local e_line = #lines
        cur = e_line + 1
        table.insert(ranges, { cell_idx = c, kind = kind, start_line = s_line, end_line = e_line })
        cells[c] = {
          cell_type = kind,
          code_num = (kind == "code") and c or nil,
          id = "c" .. c,
          metadata = {},
          source = table.concat(src_lines, "\n"),
          outputs = kind == "code" and {
            { output_type = "stream", name = "stdout", text = { "hello\n" } },
            { output_type = "display_data", data = { ["image/png"] = "iVBORw0KGgo=", ["text/plain"] = "<PNG>" }, metadata = {} },
            { output_type = "display_data", data = { ["application/vnd.jupyter.widget-view+json"] = { model_id = "fuzz-m1" }, ["text/plain"] = "Widget()" }, metadata = {} },
            { output_type = "display_data", data = { ["text/html"] = choice({ "<table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table>", "<style>td{color:red}</style><p>hi &amp; ok</p>", "<table><tr><td>unclosed", "" }), ["text/plain"] = "<HTML>" }, metadata = {} },
            { output_type = "display_data", data = { [choice({ "image/jpeg", "image/webp", "image/gif" })] = choice({ "/9j/4AAQ", { "/9j/", "4AAQ" }, "" }), ["text/plain"] = "<IMG>" }, metadata = {} },
          } or nil,
        }
      end
      vim.bo[rbuf].modifiable = true
      vim.api.nvim_buf_set_lines(rbuf, 0, -1, false, lines)
      local st_render = {
        nb = { nbformat = 4, nbformat_minor = 5, metadata = {}, cells = cells },
        plaintext_ranges = ranges,
        latex_sizes = {},
        widget_lines = {},
        filepath = "/tmp/fuzz.ipynb",
      }
      local ok1, e1 = pcall(render.highlight_plaintext, rbuf)
      local ok2, e2 = pcall(render.render_plaintext_stubs, rbuf, st_render)
      local ok3, pending = pcall(render.render_buffer, pbuf, st_render, { graphics = "kitty", driver = { enabled = true } }, -1, 1.0, 1.5)
      if not ok1 then
        fail("render.highlight_plaintext", i, tostring(e1))
      elseif not ok2 then
        fail("render.render_plaintext_stubs", i, tostring(e2))
      elseif not ok3 or type(pending) ~= "table" then
        fail("render.render_buffer", i, tostring(pending))
      else
        r_ok = r_ok + 1
      end
    end

    for i = 1, 100 * SCALE do
      local k_kind = choice({ "heading", "math", "inline_math", "math_prose", "image", "", nil })
      local blk = {
        kind = k_kind,
        level = choice({ 1, 2, 3, nil }),
        text = choice({ nil, "Title", rand_tok_str(1, 5) }),
        tex = choice({ nil, "x^2", rand_tok_str(1, 4) }),
        runs = (k_kind == "math_prose") and {
          { t = "text", s = rand_tok_str(1, 3), style = choice({ nil, "bold", "code", "link" }) },
          { t = "math", s = choice({ "x^2", rand_tok_str(1, 3) }) },
        } or nil,
        code_fg = choice({ nil, "#e49b5d" }),
        data_hash = choice({ nil, "abcd1234", "" }),
        path = choice({ nil, "/tmp/x.jpg" }),
        scale = choice({ nil, 0 / 0, 0.5, 1.0, 2.0 }),
        base_factor = choice({ nil, 1.32, 1.46 }),
        max_cols = choice({ nil, 40, 80 }),
        max_rows = choice({ nil, 10, 22 }),
      }
      local ok_k1, k1 = pcall(driver.make_key, blk, 10, 20)
      local ok_k2, k2 = pcall(driver.make_key, blk, 10, 20)
      if not ok_k1 or not ok_k2 or type(k1) ~= "string" or #k1 ~= 64 or k1 == "" then
        fail("driver.make_key", i, tostring(k1))
      elseif k1 ~= k2 then
        fail("driver.make_key_det", i, k1 .. " ~= " .. k2)
      end
    end
  end)
  graphics._set_test_transport(nil)
  pyo.setup(orig_graphics_opts)
  render.clear_render_caches()
  pcall(vim.api.nvim_buf_delete, rbuf, { force = true })
  pcall(vim.api.nvim_buf_delete, pbuf, { force = true })
  if not ok_rb_loop then
    fail("render.setup", 0, tostring(err_rb_loop))
  end
  stats["render.plaintext_and_buffer"] = r_ok
end

-- 4. lsp.lua
do
  local lsp_ok = 0
  for i = 1, 150 * SCALE do
    local n = rand_int(0, 35)
    local lines = {}
    for l = 1, n do
      lines[l] = choice({
        "# %% [code]",
        "# %% [code] [12]",
        "# %% [markdown]",
        "# %% [raw]",
        "# %% unknown",
        "x = 1",
        "    indented = 2",
        "$math$",
        "# comment",
        "",
        "%%bash",
        "%%latex",
        "%matplotlib inline",
        "!ls -la",
        "  % format_arg",
        "  != rhs)",
        "café = '日本語 🚀 αβγ'",
        rand_tok_str(0, 6):gsub("[\r\n%z]", " "),
      })
    end
    local ok, py_lines, mask = pcall(lsp.plaintext_to_python, lines)
    if not ok then
      fail("lsp.plaintext_to_python", i, tostring(py_lines))
    elseif #py_lines ~= #lines or #mask ~= #lines then
      fail("lsp.line_count_mismatch", i, string.format("in=%d py=%d mask=%d", #lines, #py_lines, #mask))
    else
      local bad = false
      for li, pl in ipairs(py_lines) do
        if type(pl) ~= "string" or pl:find("[\r\n]") then
          fail("lsp.py_line_invalid", i .. "." .. li, tostring(pl))
          bad = true
          break
        end
      end
      if not bad then
        lsp_ok = lsp_ok + 1
      end
    end
  end
  stats["lsp.plaintext_to_python"] = lsp_ok

  local uri_ok = 0
  for i = 1, 60 * SCALE do
    local from_uri = "file:///a/b.ipynb"
    local to_uri = "file:///a/b.py"
    local cyc = { uri = from_uri, nested = { { textDocument = { uri = from_uri .. "#frag" } } } }
    if i % 3 == 0 then
      cyc.self_ref = cyc
    end
    local ok, res = pcall(lsp._rewrite_uris, cyc, from_uri, to_uri)
    if not ok then
      fail("lsp._rewrite_uris", i, tostring(res))
    else
      uri_ok = uri_ok + 1
    end
  end
  stats["lsp._rewrite_uris"] = uri_ok
end

-- 5. graphics.lua
do
  local gbuf = vim.api.nvim_create_buf(false, true)
  local g_ok = 0
  local ok_g, err_g = pcall(function()
    graphics.setup({ graphics = "kitty", tmux_auto_passthrough = false })
    graphics._set_test_transport(function(_data) return true end)
    local valid_1x1_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    for i = 1, 150 * SCALE do
      local b64
      local m = i % 4
      if m == 0 then
        b64 = valid_1x1_b64
      elseif m == 1 then
        local cut = rand_int(1, #valid_1x1_b64)
        b64 = valid_1x1_b64:sub(1, cut) .. rand_bytes(0, 12, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=\n ")
      elseif m == 2 then
        b64 = rand_bytes(0, 80)
      else
        b64 = string.rep("A", rand_int(0, 200)) .. "=="
      end
      local ok1, w, _ = pcall(graphics.png_dimensions, b64)
      local ok2, cols, _ = pcall(graphics.compute_grid, w or rand_int(-10, 2000), rand_int(-10, 2000), rand_int(0, 100), rand_int(0, 60))
      local ok3, chunks = pcall(graphics.build_direct_chunks, rand_int(1, 9999), b64)
      local ok4, tr1 = pcall(graphics.transmit_png, gbuf, b64, 40, 20)
      local ok5, tr2 = pcall(graphics.transmit_png_exact, gbuf, b64, 20, 10)
      if not ok1 then
        fail("graphics.png_dimensions", i, tostring(w))
      elseif not ok2 then
        fail("graphics.compute_grid", i, tostring(cols))
      elseif not ok3 then
        fail("graphics.build_direct_chunks", i, tostring(chunks))
      elseif not ok4 then
        fail("graphics.transmit_png", i, tostring(tr1))
      elseif not ok5 then
        fail("graphics.transmit_png_exact", i, tostring(tr2))
      else
        g_ok = g_ok + 1
      end
    end
  end)
  pcall(graphics.cleanup_all)
  graphics._set_test_transport(nil)
  pyo.setup({ graphics = "off" })
  pcall(vim.api.nvim_buf_delete, gbuf, { force = true })
  if not ok_g then
    fail("graphics.setup", 0, tostring(err_g))
  end
  stats["graphics"] = g_ok
end

-- 6. widgets.lua
do
  local w_ok = 0
  local nb_path = "/tmp/fuzz_widgets.ipynb"
  local targets = {}
  for _, mname in ipairs(widgets._SUPPORTED_MODELS) do
    table.insert(targets, mname)
  end
  for _, extra in ipairs({ "SelectModel", "TextModel", "TextareaModel", "IntProgressModel", "FloatProgressModel", "TabModel", "UnknownModel", "" }) do
    table.insert(targets, extra)
  end
  for i = 1, 150 * SCALE do
    local cid = "comm-" .. tostring(i % 20)
    local target = choice(targets)
    local nan = 0 / 0
    local inf = 1 / 0
    local cyc_children = { "IPY_MODEL_" .. cid }
    local state
    local m = i % 5
    if m == 0 then
      state = {
        _model_name = target,
        value = choice({ 0, -5, 100, 1e-12, 1e-6, 1e7, 1e14, -3.5e-8, nan, inf, "hello\nworld\r", true, false, {} }),
        min = choice({ 0, 10, 1e-12, -1e14, nan, "bad" }),
        max = choice({ 10, 5, -1, 1e14, 1e-5, nan, inf }),
        step = choice({ 0, -1, 0.5, 1e-7, 1e6, nan }),
        description = choice({ "desc\nline2", "日本語 🚀", "", string.rep("x", 120), 42 }),
        options = { "a\nb", "c", 123, {} },
        children = cyc_children,
      }
    elseif m == 1 then
      state = "not-a-table"
    elseif m == 2 then
      state = { _model_name = target, disabled = "yes", _view_count = nan }
    elseif m == 3 then
      state = { _model_name = "VBoxModel", children = cyc_children }
    elseif i % 10 == 4 then
      state = {
        _model_name = "FloatSliderModel",
        value = 1e-6,
        min = 1e-7,
        max = 1e-5,
        step = 1e-7,
        description = "Cavity Length",
      }
    else
      state = {}
    end

    local ok1, e1 = pcall(widgets.handle_comm_open, nb_path, cid, "jupyter.widget", state)
    local ok2, e2 = pcall(widgets.handle_comm_msg, nb_path, cid, choice({ "update", "custom", "", 123 }), state, { some = "content" })
    local ok3, sum = pcall(widgets.summarize, nb_path, cid)
    local wctx = {
      lines = {},
      hl_ops = {},
      widget_lines = {},
      max_width = rand_int(5, 100),
      render_outputs = function() end,
    }
    local ok4, e4 = pcall(widgets.render_widget, nb_path, cid, wctx)
    local bad = false
    if not ok1 or not ok2 or not ok3 or not ok4 then
      fail("widgets.lifecycle", i,
        string.format("open=%s(%s) msg=%s(%s) sum=%s(%s) ren=%s(%s)",
          tostring(ok1), tostring(e1), tostring(ok2), tostring(e2),
          tostring(ok3), tostring(sum), tostring(ok4), tostring(e4)))
      bad = true
    else
      for li, line in ipairs(wctx.lines) do
        if type(line) ~= "string" or line:find("[\r\n%z]") then
          fail("widgets.line_invalid", i .. "." .. li, tostring(line))
          bad = true
          break
        end
      end
      if not bad and type(state) == "table" and state.description == "Cavity Length" and wctx.lines[1] then
        if wctx.lines[1]:find("]  0.0  ", 1, true) then
          fail("widgets.sci_format", i, "1e-6 formatted as 0.0: " .. tostring(wctx.lines[1]))
          bad = true
        end
      end
      if not bad then
        for hi, op in ipairs(wctx.hl_ops) do
          if type(op.line) ~= "number" or op.line < 0 or op.line >= #wctx.lines then
            fail("widgets.hl_line_oob", i .. "." .. hi, tostring(op.line) .. "/" .. tostring(#wctx.lines))
            bad = true
            break
          end
          local line_len = #wctx.lines[op.line + 1]
          if type(op.col) ~= "number" or type(op.end_col) ~= "number"
            or op.col < 0 or op.end_col < op.col or op.end_col > line_len then
            fail("widgets.hl_col_oob", i .. "." .. hi,
              string.format("line=%d col=%s end_col=%s len=%d hl=%s",
                op.line, tostring(op.col), tostring(op.end_col), line_len, tostring(op.hl)))
            bad = true
            break
          end
        end
      end
      if not bad and wctx.widget_lines then
        for _, info in pairs(wctx.widget_lines) do
          local ok5, meth, payload = pcall(widgets.interact, nb_path, info, choice(widgets._ACTIONS), rand_int(-10, 100))
          if not ok5 then
            fail("widgets.interact", i, tostring(meth))
            bad = true
            break
          elseif type(payload) == "table" and type(payload.value) == "number" then
            if payload.value ~= payload.value or math.abs(payload.value) == math.huge then
              fail("widgets.interact_nonfinite", i, tostring(payload.value))
              bad = true
              break
            end
          end
        end
      end
    end
    if i % 19 == 0 then
      local ok_close, err_close = pcall(widgets.handle_comm_close, nb_path, cid)
      if not ok_close then
        fail("widgets.handle_comm_close", i, tostring(err_close))
        bad = true
      end
    end
    if not bad then
      w_ok = w_ok + 1
    end
  end
  pcall(widgets.clear_all)
  stats["widgets"] = w_ok
end

-- 7. commands.lua, fonts.lua, buffer.lua events & server.lua guards
do
  local cmd_ok = 0
  local orig_send_json = server._send_json
  local orig_running = server.running
  local orig_job = server.job_id
  local orig_int = server.interrupt
  local orig_notify = vim.notify
  local replies_sent = 0
  local ok_cmd_block, err_cmd_block = pcall(function()
    vim.notify = function() end
    server.running = true
    server.job_id = 999999
    server._send_json = function(_jid, payload)
      if type(payload) == "table" and payload.cmd == "input_reply" then
        replies_sent = replies_sent + 1
      end
      return true
    end
    server.interrupt = function() return true, nil end

    for i = 1, 60 * SCALE do
      local arg = choice({ "", "0.5", "1.0", "1.5", "3.0", "0", "99", "nan", "inf", "abc", "1 2", "-5" })
      local ok1, r1 = pcall(commands.set_latex_scale, arg)
      local ok2, r2 = pcall(commands.set_inline_latex_scale, arg)
      local ok3, r3 = pcall(fonts.apply_entry, choice({
        {},
        { name = "", mathtext_fontset = "" },
        { name = "Custom", regular = "/tmp/r.ttf", mathtext_fontset = "stix", source = "system" },
      }))
      local ok4, r4 = pcall(server.send_input_reply, choice({ nil, "", "/tmp/f.ipynb" }), choice({ nil, 123, "id" }), choice({ nil, 42, "ok" }))
      if not ok1 or not ok2 or not ok3 or not ok4 then
        fail("commands_fonts_server", i,
          string.format("ok1=%s(%s) ok2=%s(%s) ok3=%s(%s) ok4=%s(%s)",
            tostring(ok1), tostring(r1), tostring(ok2), tostring(r2),
            tostring(ok3), tostring(r3), tostring(ok4), tostring(r4)))
      elseif (arg == "0.5" or arg == "1.0" or arg == "1.5" or arg == "3.0") and (r1 ~= true or r2 ~= true) then
        fail("commands.valid_scale_rejected", i, string.format("arg=%s r1=%s r2=%s", arg, tostring(r1), tostring(r2)))
      else
        cmd_ok = cmd_ok + 1
      end
    end

    buffer._set_input_handler(function(prompt, _pw)
      if prompt == "CANCEL" then
        error("Vim:Interrupt")
      end
      return choice({ nil, "typed", 42 })
    end)
    local expected_replies = 0
    for i = 1, 40 * SCALE do
      local ev = choice({
        { event = "input_request", notebook = choice({ nil, "", "/tmp/nb.ipynb" }), input_id = choice({ nil, 123, "id-" .. i }), prompt = choice({ nil, "", "CANCEL", "Name? " }), password = (i % 2 == 0) },
        { event = "cell_status", notebook = "/tmp/missing.ipynb", cell_num = 1, status = "ok" },
        { event = "cell_output", notebook = "/tmp/missing.ipynb", cell_num = 1, output = {} },
        { event = "server_exited" },
      })
      if ev.event == "input_request" and type(ev.notebook) == "string" and ev.notebook ~= "" then
        expected_replies = expected_replies + 1
      end
      local ok_ev, ev_err = pcall(buffer.on_server_event, ev)
      if not ok_ev then
        fail("buffer.on_server_event", i, tostring(ev_err))
      else
        cmd_ok = cmd_ok + 1
      end
    end
    if expected_replies > 0 then
      local drained = vim.wait(1000, function() return replies_sent >= expected_replies end, 5)
      if not drained then
        fail("buffer.input_request_drain", 0, string.format("expected=%d got=%d", expected_replies, replies_sent))
      end
    end
  end)
  buffer._set_input_handler(nil)
  server._send_json = orig_send_json
  server.running = orig_running
  server.job_id = orig_job
  server.interrupt = orig_int
  pcall(commands.set_latex_scale, "1.0")
  pcall(commands.set_inline_latex_scale, "1.0")
  vim.notify = orig_notify
  fonts.reset()
  widgets.clear_all()
  if not ok_cmd_block then
    fail("commands_buffer_block", 0, tostring(err_cmd_block))
  end
  stats["commands_events"] = cmd_ok
end

local stat_parts = {}
for k, v in pairs(stats) do
  table.insert(stat_parts, k .. "=" .. tostring(v))
end
table.sort(stat_parts)

if #failures > 0 then
  local seen_buckets = {}
  local bucket_lines = {}
  for _, f in ipairs(failures) do
    local surf, rest = f:match("^%[([^ ]+) #[^%]]+%] (.*)$")
    local bucket = (surf or "?") .. ":" .. ((rest or f):gsub("%d+", "N"):sub(1, 90))
    if not seen_buckets[bucket] then
      seen_buckets[bucket] = 0
      table.insert(bucket_lines, "  BUCKET: " .. f)
    end
    seen_buckets[bucket] = seen_buckets[bucket] + 1
  end
  error(string.format("FUZZ_LUA_FAILED count=%d buckets=%d\n%s", #failures, #bucket_lines, table.concat(bucket_lines, "\n")))
end

print(string.format("FUZZ_LUA_OK scale=%d %s", SCALE, table.concat(stat_parts, " ")))
