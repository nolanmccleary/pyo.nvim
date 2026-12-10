-- Headless Neovim test suite for pyo.nvim.
-- Run with:
--   nvim --headless -u NONE --cmd "set rtp+=." -l tests/test_nvim.lua

local function assert_eq(got, want, msg)
  if got ~= want then
    error(string.format("%s: got=%s want=%s", msg or "assert_eq", vim.inspect(got), vim.inspect(want)))
  end
end

local function assert_true(val, msg)
  if not val then
    error(msg or "expected truthy value")
  end
end

local function write_text(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
end

-- Initialize plugin cleanly
local pyo = require("pyo")
pyo.setup({ graphics = "off" })

local driver = require("pyo.driver")
local fonts = require("pyo.fonts")
local graphics = require("pyo.graphics")
local install = require("pyo.install")
local markdown = require("pyo.markdown")
local notebook = require("pyo.notebook")

-- 1. Official command surface & zero lowercase / <leader> leaks
local cmds = vim.api.nvim_get_commands({})
for _, name in ipairs({ "Jstart", "Jstop", "Jinterrupt", "Jrestart", "Jr", "Ja", "Jview", "Jsl", "Jf", "Jinstall" }) do
  assert_true(cmds[name] ~= nil, "Missing official command :" .. name)
end
for _, bad in ipairs({ "jstart", "jstop", "jinterrupt", "jrestart", "jr", "ja", "jview", "jsl", "jf", "jinstall" }) do
  assert_true(cmds[bad] == nil, "Forbidden lowercase command leaked: :" .. bad)
end
assert_eq(vim.fn.has("nvim-0.10"), 1, "Neovim >= 0.10 required")

-- 1b. :Jinterrupt / :Jrestart error cleanly on non-ipynb buffers
vim.cmd("enew!")
local int_ok, int_err = pyo.interrupt()
assert_eq(int_ok, false, "interrupt on non-ipynb should return false")
assert_true(type(int_err) == "string" and int_err ~= "", "interrupt should return an error string")
local rst_ok, rst_err = pyo.restart()
assert_eq(rst_ok, false, "restart on non-ipynb should return false")
assert_true(type(rst_err) == "string" and rst_err ~= "", "restart should return an error string")

-- 2. Notebook codec round-trip & uppercase :Jr error message
local sample_nb_json = [[{
 "cells": [
  {
   "cell_type": "markdown",
   "metadata": {},
   "source": ["# Title\n"]
  },
  {
   "cell_type": "code",
   "execution_count": 1,
   "metadata": {},
   "outputs": [],
   "source": ["x = 1 + 2\n", "x\n"]
  }
 ],
 "metadata": {},
 "nbformat": 4,
 "nbformat_minor": 5
}]]
local nb, nerr = notebook.parse_ipynb(sample_nb_json)
assert_true(nb ~= nil, nerr)
local plines, ranges = notebook.to_plaintext(nb)
assert_eq(#ranges, 2, "Expected 2 ranges")
notebook.from_plaintext(nb, plines)
local reserialized = notebook.serialize_ipynb(nb)
assert_true(reserialized:find('"x = 1 + 2\\n"', 1, true) ~= nil, "Notebook round-trip preserved code")

local _, rerr = notebook.parse_range("", 2)
assert_true(rerr ~= nil and rerr:find(":Jr", 1, true) ~= nil, "Expected uppercase :Jr in usage error: " .. tostring(rerr))
local rev, rev_err = notebook.parse_range("2-1", 2)
assert_true(rev ~= nil and rev_err == nil and rev[1] == 2 and rev[2] == 1, "Reverse range 2-1 failed")

-- 3. Markdown inline parsing: bold links, multiple links per line, HTML <a>, autolinks, reference links, anchors
local md_lines = {
  "<center><h1>Kalman Book</h1></center>",
  "",
  "See [**Chapter 7: Kalman Math**](./07-math.ipynb) and [`API`](https://example.com/a_(b)) or <https://neovim.io>.",
  "",
  '<a id="custom-sec"></a>',
  '<a href="./appendix.md#sec-two">Appendix <b>Link</b></a> and [Ref][myref]',
  "",
  "## Sec Two",
  "",
  "[myref]: https://github.com/neovim/neovim",
}
local ctx = {
  width = 120,
  lines = {},
  hl_ops = {},
  link_lines = {},
  link_spans = {},
  anchors = {},
}
markdown.render(md_lines, ctx)

local joined = table.concat(ctx.lines, "\n")
assert_true(joined:find("Kalman Book", 1, true) ~= nil, "HTML heading text should render")
assert_true(joined:find("<center>", 1, true) == nil, "<center> wrapper should be stripped")
assert_true(joined:find("**Chapter 7", 1, true) == nil, "Raw ** inside bold link label must be stripped")
assert_true(joined:find("Chapter 7: Kalman Math", 1, true) ~= nil, "Bold link label missing")
assert_true(joined:find("Appendix Link", 1, true) ~= nil, "HTML anchor inner label should strip <b> tags cleanly")

local found_multi = false
for _, spans in pairs(ctx.link_spans) do
  if #spans >= 3 then
    found_multi = true
    assert_eq(spans[1].url, "./07-math.ipynb", "1st link URL mismatch")
    assert_eq(spans[2].url, "https://example.com/a_(b)", "Balanced parens URL mismatch")
    assert_eq(spans[3].url, "https://neovim.io", "Autolink URL mismatch")
  end
end
assert_true(found_multi, "Expected line with 3 column-accurate link spans")

assert_true(ctx.anchors["kalman-book"] ~= nil, "Missing heading slug anchor")
assert_true(ctx.anchors["custom-sec"] ~= nil, "Missing HTML <a id='custom-sec'> anchor")
assert_true(ctx.anchors["sec-two"] ~= nil, "Missing ## Sec Two anchor")

-- 3b. README.md logo (<p align="center"><img src="assets/pyo.png" .../></p>) renders cleanly
local readme_path = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h") .. "/README.md"
local readme_lines = vim.fn.readfile(readme_path)
local rctx = {
  base_dir = vim.fn.fnamemodify(readme_path, ":h"),
  width = 100,
  lines = {},
  hl_ops = {},
  link_lines = {},
  link_spans = {},
  anchors = {},
}
markdown.render(readme_lines, rctx)
local rjoined = table.concat(rctx.lines, "\n")
assert_true(rjoined:find("<p align", 1, true) == nil, "README preview leaked <p align=...")
assert_true(rjoined:find("<img", 1, true) == nil, "README preview leaked raw <img")
assert_true(rjoined:find("pyo.png", 1, true) ~= nil or rjoined:find("%[image: pyo%.nvim", 1, false) ~= nil,
  "Expected README logo image block/dimensions to render")

-- 4. End-to-end hot link navigation & <C-o> jumplist between rendered notebooks/markdown
local tmp_dir = vim.fn.tempname()
vim.fn.mkdir(tmp_dir, "p")
local nb_a = tmp_dir .. "/a.ipynb"
local nb_b = tmp_dir .. "/b.ipynb"

write_text(nb_a, [[{
 "cells": [
  {"cell_type": "markdown", "metadata": {}, "source": ["[Table of Contents](./b.ipynb)\n\n# Target Heading\n\nBody text."]},
  {"cell_type": "code", "execution_count": null, "metadata": {}, "outputs": [], "source": ["a = 1"]}
 ],
 "metadata": {}, "nbformat": 4, "nbformat_minor": 5
}]])
write_text(nb_b, [[{
 "cells": [
  {"cell_type": "markdown", "metadata": {}, "source": ["<center><h1>TOC</h1></center>\n\n[**Back to Heading**](./a.ipynb#target-heading)"]},
  {"cell_type": "code", "execution_count": null, "metadata": {}, "outputs": [], "source": ["b = 2"]}
 ],
 "metadata": {}, "nbformat": 4, "nbformat_minor": 5
}]])

vim.cmd("edit " .. vim.fn.fnameescape(nb_a))
local buf_a_src = vim.api.nvim_get_current_buf()
pyo.toggle_view(buf_a_src)
local pbuf_a = vim.api.nvim_get_current_buf()
assert_true(vim.api.nvim_buf_get_name(pbuf_a):find("pyo://preview/", 1, true) ~= nil, "Expected preview buffer for a.ipynb")

-- Put cursor on "Table of Contents" link line (line 1) and press <CR>
vim.api.nvim_win_set_cursor(0, { 1, 2 })
local cr_keys = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
vim.api.nvim_feedkeys(cr_keys, "tx", false)
vim.wait(300, function()
  local cur_name = vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf())
  return cur_name:find("/b.ipynb", 1, true) ~= nil
end, 10)
local pbuf_b = vim.api.nvim_get_current_buf()
assert_true(vim.api.nvim_buf_get_name(pbuf_b):find("pyo://preview/.*/b%.ipynb$") ~= nil,
  "Hot link should land directly in rendered preview of b.ipynb, got: " .. vim.api.nvim_buf_get_name(pbuf_b))

-- Follow [**Back to Heading**](./a.ipynb#target-heading) back with gf
local b_lines = vim.api.nvim_buf_get_lines(pbuf_b, 0, -1, false)
local link_row = nil
for i, l in ipairs(b_lines) do
  if l:find("Back to Heading", 1, true) then
    link_row = i
    break
  end
end
assert_true(link_row ~= nil, "Expected 'Back to Heading' link line in rendered b.ipynb")
vim.api.nvim_win_set_cursor(0, { link_row, 2 })
vim.api.nvim_feedkeys("gf", "tx", false)
vim.wait(300, function()
  return vim.api.nvim_get_current_buf() == pbuf_a
end, 10)
assert_eq(vim.api.nvim_get_current_buf(), pbuf_a, "Expected gf on Back link to return to rendered a.ipynb preview")
local jumped_line = vim.api.nvim_win_get_cursor(0)[1]
local heading_text = vim.api.nvim_buf_get_lines(pbuf_a, jumped_line - 1, jumped_line, false)[1] or ""
assert_true(heading_text:find("Target Heading", 1, true) ~= nil,
  "Expected #target-heading jump to land on Target Heading line, landed on: " .. heading_text)

-- 5. Graphics portability, refcounting, pruning, SSH chunking, and toggle_view eviction
local dummy_png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
local prev_ssh = vim.env.SSH_CONNECTION
local emitted = {}
graphics._set_test_transport(function(seq)
  table.insert(emitted, seq)
  return true
end)
local ok_gfx, gfx_err = pcall(function()
  vim.env.SSH_CONNECTION = nil
  graphics.setup({ graphics = "kitty", tmux_auto_passthrough = false })
  assert_true(graphics.is_supported(), "Test transport should enable graphics.is_supported()")
  assert_eq(graphics.is_remote(), false, "Expected local mode when SSH_CONNECTION is unset")

  local b1 = vim.api.nvim_create_buf(false, true)
  local b2 = vim.api.nvim_create_buf(false, true)
  local g1 = graphics.transmit_png(b1, dummy_png_b64, 10, 5)
  local g2 = graphics.transmit_png(b2, dummy_png_b64, 10, 5)
  assert_true(g1.supported and type(g1.id) == "number", "transmit_png must succeed under kitty test transport")
  assert_eq(g1.id, g2.id, "Identical PNGs share img_id")
  assert_true(g1.tmp_path ~= nil and vim.fn.filereadable(g1.tmp_path) == 1, "Local mode must write temp PNG file")
  local all_seq1 = table.concat(emitted, "\n")
  assert_true(all_seq1:find("a=t,t=f", 1, true) ~= nil, "Expected local a=t,t=f transmit escape")
  assert_true(all_seq1:find("a=p,U=1", 1, true) ~= nil, "Expected a=p,U=1 placement escape")
  local plines = graphics.placeholder_lines(g1)
  assert_true(#plines >= 1 and plines[1]:find(vim.fn.nr2char(0x10EEEE), 1, true) ~= nil,
    "Expected U+10EEEE Unicode placeholder text")

  -- clear_buffer(b1) must keep g2 alive if b2 still references it
  emitted = {}
  graphics.clear_buffer(b1)
  assert_eq(#emitted, 0, "clear_buffer(b1) must not delete shared img_id while b2 holds it")
  assert_eq(vim.fn.filereadable(g1.tmp_path), 1, "Shared temp PNG must remain on disk while b2 holds it")

  -- clear_buffer(b2) must emit Kitty delete escape and unlink temp PNG
  graphics.clear_buffer(b2)
  assert_true(table.concat(emitted, "\n"):find(string.format("a=d,d=I,i=%d", g1.id), 1, true) ~= nil,
    "Last buffer clear_buffer must emit Kitty delete escape")
  assert_eq(vim.fn.filereadable(g1.tmp_path), 0, "Last buffer clear_buffer must delete temp PNG file")
  local g_new = graphics.transmit_png(b1, dummy_png_b64, 10, 5)
  assert_true(g_new.id ~= g1.id, "Evicted PNG should allocate a fresh img_id on re-transmit")
  graphics.clear_buffer(b1)

  -- begin_render / end_render pruning removes stale image IDs once > 512 IDs accumulate
  emitted = {}
  graphics.begin_render(b1)
  local gA = graphics.transmit_png_exact(b1, dummy_png_b64, 8, 4)
  local gB = graphics.transmit_png_exact(b1, dummy_png_b64, 14, 7)
  assert_true(gA.id ~= gB.id, "Distinct grid sizes must produce distinct cached image IDs")
  for k = 1, 511 do
    graphics.transmit_png_exact(b1, dummy_png_b64, k, 2)
  end
  graphics.end_render(b1)

  emitted = {}
  graphics.begin_render(b1)
  graphics.transmit_png_exact(b1, dummy_png_b64, 8, 4)
  graphics.end_render(b1)
  local prune_seq = table.concat(emitted, "\n")
  assert_true(prune_seq:find(string.format("a=d,d=I,i=%d", gB.id), 1, true) ~= nil,
    "end_render pruning must delete unused gB.id when >512 IDs accumulated")
  assert_true(prune_seq:find(string.format("a=d,d=I,i=%d", gA.id), 1, true) == nil,
    "end_render pruning must preserve active gA.id")
  graphics.clear_buffer(b1)

  -- SSH detection switches transport to remote (t=d) & chunks >4096B payloads
  vim.env.SSH_CONNECTION = "127.0.0.1 1234 127.0.0.1 22"
  assert_true(graphics.is_remote(), "Expected is_remote() true under SSH_CONNECTION")
  emitted = {}
  local g_rem = graphics.transmit_png(b1, dummy_png_b64, 10, 5)
  assert_true(g_rem.supported and g_rem.tmp_path == nil, "Remote t=d transmit must not create local temp PNG")
  assert_true(table.concat(emitted, "\n"):find("a=t,t=d", 1, true) ~= nil, "Expected remote a=t,t=d transmit escape")
  local chunks = graphics.build_direct_chunks(0x010101, string.rep("A", 9000))
  assert_eq(#chunks, 3, "9000B payload must split into 3 chunks")
  assert_true(chunks[1]:find("t=d,f=100,i=65793,q=2,m=1;", 1, true) ~= nil, "1st chunk header mismatch")
  assert_true(chunks[2]:find("Gm=1;", 1, true) ~= nil, "2nd chunk m=1 mismatch")
  assert_true(chunks[3]:find("Gm=0;", 1, true) ~= nil, "Final chunk m=0 mismatch")
  graphics.clear_buffer(b1)
  vim.env.SSH_CONNECTION = nil

  -- End-to-end toggle_view on a notebook with image/png (exercises clear_buffer -> evict_unused_ids)
  local img_nb = tmp_dir .. "/img_test.ipynb"
  write_text(img_nb, string.format([[{
   "cells": [
    {"cell_type": "code", "execution_count": 1, "id": "img1", "metadata": {}, "outputs": [
     {"output_type": "execute_result", "execution_count": 1, "metadata": {}, "data": {"image/png": "%s"}}
    ], "source": ["plot()"]}
   ],
   "metadata": {}, "nbformat": 4, "nbformat_minor": 5
  }]], dummy_png_b64))
  vim.cmd("edit " .. vim.fn.fnameescape(img_nb))
  local img_src = vim.api.nvim_get_current_buf()
  pyo.toggle_view(img_src)
  local img_pbuf = vim.api.nvim_get_current_buf()
  assert_true(vim.api.nvim_buf_get_name(img_pbuf):find("pyo://preview/", 1, true) ~= nil, "Expected preview for img_test.ipynb")
  local plines_buf = table.concat(vim.api.nvim_buf_get_lines(img_pbuf, 0, -1, false), "\n")
  assert_true(plines_buf:find(vim.fn.nr2char(0x10EEEE), 1, true) ~= nil, "Rendered image notebook must contain Kitty placeholder")
  emitted = {}
  pyo.toggle_view(img_pbuf) -- preview -> source triggers clear_buffer -> evict_unused_ids
  assert_true(table.concat(emitted, "\n"):find("a=d,d=I,i=", 1, true) ~= nil,
    "toggle_view back to source must evict rendered Kitty image")
  pyo.toggle_view(img_src) -- source -> preview re-transmits cleanly
  pyo.toggle_view(img_pbuf)
  vim.api.nvim_buf_delete(img_src, { force = true })
  vim.api.nvim_buf_delete(b1, { force = true })
  vim.api.nvim_buf_delete(b2, { force = true })
end)
vim.env.SSH_CONNECTION = prev_ssh
graphics._set_test_transport(nil)
graphics.cleanup_all()
graphics.setup({ graphics = "off", tmux_auto_passthrough = false })
if not ok_gfx then
  error(gfx_err)
end

-- 6. :Jsl scale bounds & opts overrides
local min_s, max_s = require("pyo.buffer").get_latex_bounds()
assert_eq(min_s, 0.5, "Default min latex scale")
assert_eq(max_s, 3.0, "Default max latex scale")

-- 7. Installer build_plan (pure computation against temp dir) & lazy.lua spec
local steps, vdir, ierr = install.build_plan({ venv_dir = tmp_dir .. "/test-pyo-venv" })
assert_true(steps ~= nil and #steps >= 2 and ierr == nil, "install.build_plan failed: " .. tostring(ierr))
assert_eq(vdir, tmp_dir .. "/test-pyo-venv", "build_plan venv_dir mismatch")

local fake_venv = tmp_dir .. "/existing-venv"
local fake_py = (vim.fn.has("win32") == 1) and (fake_venv .. "/Scripts/python.exe") or (fake_venv .. "/bin/python")
write_text(fake_py, "#!/bin/sh\nexit 0\n")
if vim.fn.has("win32") ~= 1 then
  vim.fn.setfperm(fake_py, "rwxr-xr-x")
end
local orig_find_uv = install.find_uv
install.find_uv = function() return nil end
local fsteps, _, ferr = install.build_plan({ venv_dir = fake_venv, force = true })
install.find_uv = orig_find_uv
assert_true(fsteps ~= nil and ferr == nil, "force build_plan without uv failed: " .. tostring(ferr))
assert_true(table.concat(fsteps[1], " "):find("-m venv", 1, true) ~= nil,
  "Expected :Jinstall! without uv to recreate existing venv on step 1")

local plugin_root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
local lazy_spec = dofile(plugin_root .. "/lazy.lua")
assert_eq(lazy_spec[1], "nolanmccleary/pyo.nvim", "lazy.lua repo spec mismatch")
assert_eq(lazy_spec.build, ":Jinstall", "lazy.lua build command mismatch")

-- 8. :Jf font picker selection & :checkhealth pyo
local picked = nil
fonts.open_picker(function(act)
  picked = act
end)
vim.wait(3000, function()
  return vim.api.nvim_get_mode().mode:sub(1, 1) == "i"
end, 20)
if vim.api.nvim_get_mode().mode:sub(1, 1) == "i" then
  local keys = vim.api.nvim_replace_termcodes("<Down><CR>", true, false, true)
  vim.api.nvim_feedkeys(keys, "tx", false)
  vim.wait(500, function()
    return picked ~= nil
  end, 20)
  assert_true(picked ~= nil and picked.name ~= "Computer Modern", "Fallback picker <Down><CR> should select 2nd font")
end

-- 8b. Re-calling pyo.setup() with an already-open buffer binds toggle_view cleanly without error
pyo.setup({ graphics = "off", max_width = 96 })

-- Checkhealth runs without Lua errors
local ok_h, h_err = pcall(require("pyo.health").check)
assert_true(ok_h, ":checkhealth pyo failed: " .. tostring(h_err))

-- 2b. Bug 2/3/4 regression: output stealing, empty [] vs {}, and nbformat 4.5 cell ids
local roundtrip_json = [[{
 "cells": [
  {
   "cell_type": "markdown",
   "id": "md-orig-1",
   "metadata": {},
   "source": ["# Old heading\n"]
  },
  {
   "cell_type": "code",
   "execution_count": 7,
   "id": "code-orig-1",
   "metadata": { "tags": [] },
   "outputs": [
    {
     "name": "stdout",
     "output_type": "stream",
     "text": ["keep me\n"]
    }
   ],
   "source": ["a = 1\n"]
  }
 ],
 "metadata": { "custom_empty_list": [], "custom_empty_dict": {} },
 "nbformat": 4,
 "nbformat_minor": 5
}]]
local nb2, err2 = notebook.parse_ipynb(roundtrip_json)
assert_true(nb2 ~= nil, err2)
notebook.from_plaintext(nb2, {
  "# %% [markdown]",
  '"""',
  "# Inserted heading",
  '"""',
  "",
  "# %%",
  "new_top_cell = 99",
  "",
  "# %% [markdown]",
  '"""',
  "# Old heading",
  '"""',
  "",
  "# %% [1]",
  "a = 1",
})
assert_eq(#nb2.cells, 4, "Expected 4 cells after inserting new markdown and unnumbered code cells")
-- New markdown cell gets fresh id, original keeps id
assert_true(type(nb2.cells[1].id) == "string" and #nb2.cells[1].id >= 8, "Inserted markdown cell missing nbformat 4.5 id")
assert_eq(nb2.cells[3].id, "md-orig-1", "Original markdown cell lost its id")
-- Inserted unnumbered code cell must NOT steal outputs/execution_count and must get an id
assert_eq(nb2.cells[2].source, "new_top_cell = 99")
assert_eq(#nb2.cells[2].outputs, 0, "Inserted unnumbered code cell stole outputs!")
assert_eq(nb2.cells[2].execution_count, nil, "Inserted unnumbered code cell stole execution_count!")
assert_true(type(nb2.cells[2].id) == "string" and nb2.cells[2].id ~= "code-orig-1", "Inserted code cell missing unique id")
-- Original code cell retains id, outputs, and execution_count
assert_eq(nb2.cells[4].id, "code-orig-1", "Original code cell lost id")
assert_eq(nb2.cells[4].execution_count, 7, "Original code cell lost execution_count")
assert_eq(#nb2.cells[4].outputs, 1, "Original code cell lost its output")

local ser2 = notebook.serialize_ipynb(nb2)
assert_true(ser2:find('"custom_empty_list": []', 1, true) ~= nil, "Empty JSON array [] was corrupted into {}")
assert_true(ser2:find('"custom_empty_dict": {}', 1, true) ~= nil, "Empty JSON dict {} was corrupted into []")
assert_true(ser2:find('"tags": []', 1, true) ~= nil, "Empty cell metadata tags [] was corrupted")

-- 2c. Inline $...$ math parsing + currency guard
local im_ctx = {
  width = 100,
  lines = {},
  hl_ops = {},
  link_lines = {},
  link_spans = {},
  anchors = {},
}
markdown.render({
  "Let $ x$ and $\\alpha_k + 1$ be variables, while $5 and $10 or $5 on sale and $y$ or \\$9 work.",
}, im_ctx)
local rendered_line = table.concat(im_ctx.lines, "\n")
assert_true(rendered_line:find("αₖ", 1, true) ~= nil, "Expected Unicode fallback for \\alpha_k: " .. rendered_line)
assert_true(rendered_line:find("Let x and", 1, true) ~= nil, "Expected spaced '$ x$' to render cleanly: " .. rendered_line)
assert_true(rendered_line:find("$5 and $10", 1, true) ~= nil, "Currency '$5 and $10' must remain literal")
assert_true(rendered_line:find("$5 on sale and y or $9", 1, true) ~= nil, "Currency before inline math or escaped \\$ failed: " .. rendered_line)
local has_math_hl = false
for _, op in ipairs(im_ctx.hl_ops) do
  if op.hl == "PyoMdMath" then
    has_math_hl = true
    break
  end
end
assert_true(has_math_hl, "Expected PyoMdMath highlight on inline math spans")

-- 2d. # %% inside markdown triple-quoted block does not split the cell
local nb3 = assert(notebook.parse_ipynb(""))
local ranges3 = notebook.from_plaintext(nb3, {
  "# %% [markdown]",
  '"""',
  "Example percent cell:",
  "# %%",
  "x = 1",
  '"""',
  "",
  "# %% [1]",
  "y = 2",
})
assert_eq(#nb3.cells, 2, "# %% inside markdown triple-quotes must not split cell")
assert_eq(nb3.cells[1].cell_type, "markdown")
assert_eq(nb3.cells[2].cell_type, "code")
assert_eq(#ranges3, 2)

-- 2e. Sparse array vs numeric dict keys in notebook JSON serializer
local sparse_tbl = { [1] = "a", [3] = "c" }
local encoded_sparse = notebook.serialize_ipynb({
  nbformat = 4,
  nbformat_minor = 5,
  indent = " ",
  metadata = { [1] = "numkey", tag = "mix" },
  cells = {
    {
      cell_type = "code",
      code_num = 1,
      id = "cell1",
      metadata = vim.empty_dict(),
      source = "x = 1",
      execution_count = 1,
      outputs = {},
      extra = { sparse = sparse_tbl },
    },
  },
})
assert_true(encoded_sparse:find('"1": "numkey"', 1, true) ~= nil, "Numeric dict key serialized cleanly")
assert_true(encoded_sparse:find('"tag": "mix"', 1, true) ~= nil, "Mixed dict string key preserved")
assert_true(encoded_sparse:find('"3": "c"', 1, true) ~= nil, "Sparse table must encode as object preserving key 3")

-- 2f. Dot-in-path image extension + title + cache invalidation via mtime/size
local dot_dir = tmp_dir .. "/dir.with.dots"
vim.fn.mkdir(dot_dir, "p")
local fake_jpg = dot_dir .. "/sample.jpg"
write_text(fake_jpg, "not-a-png-bytes")
local img_ctx = {
  base_dir = dot_dir,
  width = 80,
  lines = {},
  hl_ops = {},
  link_lines = {},
  link_spans = {},
  anchors = {},
  use_driver_images = true,
  pending_driver_blocks = {},
}
markdown.render({ '![photo](sample.jpg?v=2 "Photo Title")' }, img_ctx)
assert_eq(#img_ctx.pending_driver_blocks, 1, "Dot-in-path .jpg with query & title must queue driver conversion")
assert_eq(img_ctx.pending_driver_blocks[1].kind, "image")
assert_true(img_ctx.pending_driver_blocks[1].path:match("sample%.jpg$") ~= nil)

-- 2g. Narrow table alignment + multiple $$...$$ on one line + nested bold link/math
local adv_ctx = {
  width = 24,
  lines = {},
  hl_ops = {},
  link_lines = {},
  link_spans = {},
  anchors = {},
}
markdown.render({
  "| A | B | C | D |",
  "|---|---|---|---|",
  "| a│b | w2 | w3 | w4 |",
  "",
  "Both $$a + b$$ and $$c + d$$ inline, plus **[BoldLink](https://x.test)** and **$x^2$**.",
  "",
  "$$x = 1$$.",
}, adv_ctx)
local adv_joined = table.concat(adv_ctx.lines, "\n")
assert_true(adv_joined:find("[1] ∑ a + b", 1, true) ~= nil, "First inline $$ block missing: " .. adv_joined)
assert_true(adv_joined:find("[2] ∑ c + d", 1, true) ~= nil, "Second inline $$ block missing: " .. adv_joined)
assert_true(adv_joined:find("[3] ∑ x = 1", 1, true) ~= nil, "Punctuated $$x = 1$$. math block missing: " .. adv_joined)
assert_true(not adv_joined:match("\n%.%s*\n") and not adv_joined:match("\n%.%s*$"), "Punctuated $$x = 1$$. must not emit stray '.' line: " .. adv_joined)
assert_true(adv_joined:find("BoldLink", 1, true) ~= nil and adv_joined:find("x²", 1, true) ~= nil, "Nested bold link/math failed: " .. adv_joined)

-- 2h. vim.NIL defensive guards in render + widgets & :enew / :saveas support
local nil_buf = vim.api.nvim_create_buf(false, true)
local nil_state = {
  kind = "ipynb",
  bufnr = nil_buf,
  filepath = dot_dir .. "/nil_test.ipynb",
  latex_sizes = {},
  nb = {
    nbformat = 4,
    nbformat_minor = 5,
    cells = {
      {
        cell_type = "code",
        code_num = 1,
        source = "1/0",
        status = "error",
        execution_count = vim.NIL,
        elapsed_ms = vim.NIL,
        outputs = {
          {
            output_type = "execute_result",
            data = {
              ["image/png"] = vim.NIL,
              ["text/plain"] = vim.NIL,
            },
          },
        },
      },
    },
  },
}
local ok_nil, err_nil = pcall(require("pyo.render").render_buffer, nil_buf, nil_state, pyo.config, nil, 1.0)
assert_true(ok_nil, "vim.NIL in cell status/outputs must not crash render_buffer: " .. tostring(err_nil))
vim.api.nvim_buf_delete(nil_buf, { force = true })

local w_mod = require("pyo.widgets")
w_mod.handle_comm_open(dot_dir .. "/nil_test.ipynb", "w1", "jupyter.widget", {
  _model_name = "DropdownModel",
  description = vim.NIL,
  index = vim.NIL,
  _options_labels = { "opt1", "opt2" },
})
local w_sum = w_mod.summarize(dot_dir .. "/nil_test.ipynb", "w1")
assert_true(w_sum:find("Dropdown", 1, true) ~= nil, "widgets.summarize failed with vim.NIL: " .. w_sum)
w_mod.clear_all()

-- :enew -> :w foo.ipynb -> :saveas bar.ipynb
vim.cmd("enew!")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "# %% [1]", "z = 123" })
local save1 = dot_dir .. "/created.ipynb"
local save2 = dot_dir .. "/renamed.ipynb"
vim.cmd("write " .. vim.fn.fnameescape(save1))
assert_eq(vim.fn.filereadable(save1), 1, ":w on unnamed .ipynb buffer must write valid nbformat file")
local s1_nb = assert(notebook.parse_ipynb(table.concat(vim.fn.readfile(save1, "b"), "\n")))
assert_eq(s1_nb.cells[1].source, "z = 123")
vim.cmd("saveas " .. vim.fn.fnameescape(save2))
local st_after_saveas = require("pyo.buffer").get_state(vim.api.nvim_get_current_buf())
assert_true(st_after_saveas ~= nil and st_after_saveas.filepath:find("renamed.ipynb", 1, true) ~= nil, "saveas must update state.filepath")

driver.stop()
vim.fn.delete(tmp_dir, "rf")
print("ALL_PYO_NVIM_HEADLESS_TESTS_OK")
