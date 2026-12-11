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
assert_true(reserialized:find('"x\\n"', 1, true) ~= nil, "Notebook round-trip must preserve trailing newline on last source line")

-- Trailing blank line inside markdown source (e.g. ["$$a = b$$\n", "\n"]) must round-trip losslessly
local nl_nb_json = [[{
 "cells": [
  {
   "cell_type": "markdown",
   "id": "md-blank-tail",
   "metadata": {},
   "source": [
    "$$a = b$$\n",
    "\n"
   ]
  }
 ],
 "metadata": {},
 "nbformat": 4,
 "nbformat_minor": 5
}]]
local nl_nb = assert(notebook.parse_ipynb(nl_nb_json))
local nl_pt = notebook.to_plaintext(nl_nb)
notebook.from_plaintext(nl_nb, nl_pt)
local nl_ser = notebook.serialize_ipynb(nl_nb)
assert_true(nl_ser:find('"$$a = b$$\\n",\n    "\\n"', 1, true) ~= nil,
  "Markdown trailing blank line must round-trip losslessly:\n" .. nl_ser)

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
  for _, m in ipairs({ "n", "x" }) do
    local has_drag = false
    local has_rel = false
    for _, km in ipairs(vim.api.nvim_buf_get_keymap(img_pbuf, m)) do
      if km.lhs == "<LeftDrag>" then has_drag = true end
      if km.lhs == "<LeftRelease>" then has_rel = true end
    end
    assert_true(has_drag, "Preview buffer must bind <LeftDrag> in mode " .. m)
    assert_true(has_rel, "Preview buffer must bind <LeftRelease> in mode " .. m)
  end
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
vim.api.nvim_buf_delete(vim.api.nvim_get_current_buf(), { force = true })

-- 9. Virtual .py LSP bridge, URI guard, and notebook_to_plaintext helper
local lsp_bridge = require("pyo.lsp")
assert_true(lsp_bridge.is_enabled(), "LSP bridge must be enabled by default")

local pt_in = {
  "# %% [markdown]",
  '"""',
  "# %%",
  "not python",
  '"""',
  "# %% [1]",
  "x = 1",
  "  %time y = x + 1",
  's = """',
  "%not_a_magic",
  '"""',
  "# %% [2]",
  "%%bash",
  "echo hi",
  "# %% [3]",
  "%%time",
  "z = 2",
}
local py_out, mask = lsp_bridge.plaintext_to_python(pt_in)
assert_eq(#py_out, #pt_in, "plaintext_to_python must preserve exact line count")
assert_eq(#mask, #pt_in, "code_mask must match line count")
for _, idx in ipairs({ 1, 2, 3, 4, 5, 6, 8, 12, 13, 14, 15, 16 }) do
  assert_eq(mask[idx], false, "Expected mask=false at line " .. idx)
end
for _, idx in ipairs({ 7, 9, 10, 11, 17 }) do
  assert_eq(mask[idx], true, "Expected mask=true at line " .. idx)
end
assert_eq(py_out[7], "x = 1")
assert_eq(py_out[8], "  pass  # pyo:magic")
assert_eq(py_out[10], "%not_a_magic", "Percent line inside multiline string must stay verbatim")
assert_eq(py_out[13], "")
assert_eq(py_out[14], "", "%%bash body must be masked")
assert_eq(py_out[17], "z = 2", "%%time body must remain Python")

local rw = lsp_bridge._rewrite_uris({
  uri = "file:///virt.py",
  changes = { ["file:///virt.py"] = { { newText = "x" } } },
}, "file:///virt.py", "file:///real.ipynb")
assert_eq(rw.uri, "file:///real.ipynb")
assert_true(rw.changes["file:///real.ipynb"] ~= nil and rw.changes["file:///virt.py"] == nil,
  "WorkspaceEdit.changes URI key must be rewritten")

-- URI-prefixed *.ipynb names must NOT be hijacked by BufReadCmd
local uri_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_name(uri_buf, "virtual-scheme:///tmp/ignored.ipynb")
vim.api.nvim_set_current_buf(uri_buf)
vim.cmd("doautocmd BufReadCmd virtual-scheme:///tmp/ignored.ipynb")
assert_true(require("pyo.buffer").get_state(uri_buf) == nil, "URI-prefixed .ipynb buffer must not be hijacked")
vim.api.nvim_buf_delete(uri_buf, { force = true })

-- End-to-end virtual .py LSP bridge test with in-process fake backend
local lsp_dir = tmp_dir .. "/lsp_proj"
vim.fn.mkdir(lsp_dir, "p")
local lsp_nb = lsp_dir .. "/lsp_test.ipynb"
write_text(lsp_nb, [[{
 "cells": [
  {"cell_type": "markdown", "id": "m1", "metadata": {}, "source": ["# Header\n"]},
  {"cell_type": "code", "execution_count": 1, "id": "c1", "metadata": {}, "outputs": [], "source": ["alpha = 1\n", "beta = alpha + 1\n"]}
 ],
 "metadata": {}, "nbformat": 4, "nbformat_minor": 5
}]])

local backend_state = { dispatchers = nil, opened_uri = nil, latest_text = nil, seen_defs = {} }
vim.lsp.config("fake_py_lsp", {
  filetypes = { "python" },
  root_dir = function(bufnr, on_dir)
    if vim.api.nvim_buf_get_name(bufnr):find(lsp_dir, 1, true) then
      on_dir(lsp_dir)
    end
  end,
  cmd = function(dispatchers, _cfg)
    backend_state.dispatchers = dispatchers
    local closed = false
    local nid = 0
    return {
      request = function(method, params, cb, notify_reply)
        nid = nid + 1
        local mid = nid
        if method == "initialize" then
          vim.schedule(function()
            cb(nil, {
              capabilities = {
                textDocumentSync = 1,
                hoverProvider = true,
                definitionProvider = true,
                completionProvider = { triggerCharacters = { "." } },
              },
              serverInfo = { name = "fake_py_lsp" },
            })
            if notify_reply then notify_reply(mid) end
          end)
        elseif method == "textDocument/definition" then
          table.insert(backend_state.seen_defs, {
            uri = params.textDocument and params.textDocument.uri,
            text = backend_state.latest_text,
          })
          vim.schedule(function()
            cb(nil, {
              {
                uri = params.textDocument.uri,
                range = { start = { line = 4, character = 0 }, ["end"] = { line = 4, character = 5 } },
              },
            })
            if notify_reply then notify_reply(mid) end
          end)
        elseif method == "textDocument/hover" then
          vim.schedule(function()
            cb(nil, { contents = { kind = "markdown", value = "fake hover" } })
            if notify_reply then notify_reply(mid) end
          end)
        elseif method == "textDocument/completion" then
          vim.schedule(function()
            cb(nil, { isIncomplete = false, items = { { label = "fake_sym", kind = 6 } } })
            if notify_reply then notify_reply(mid) end
          end)
        elseif method == "shutdown" then
          vim.schedule(function()
            cb(nil, vim.NIL)
            if notify_reply then notify_reply(mid) end
          end)
        else
          vim.schedule(function()
            cb(nil, nil)
            if notify_reply then notify_reply(mid) end
          end)
        end
        return true, mid
      end,
      notify = function(method, params)
        local uri = params and params.textDocument and params.textDocument.uri
        if type(uri) == "string" and uri:find(".pyo_lsp_", 1, true) then
          if method == "textDocument/didOpen" then
            backend_state.opened_uri = uri
            backend_state.latest_text = params.textDocument.text
          elseif method == "textDocument/didChange" and params.contentChanges then
            local last = params.contentChanges[#params.contentChanges]
            if last and last.text ~= nil then
              backend_state.latest_text = last.text
            end
          end
        elseif method == "exit" and not closed then
          closed = true
          dispatchers.on_exit(0, 0)
        end
        return true
      end,
      is_closing = function() return closed end,
      terminate = function()
        if not closed then
          closed = true
          dispatchers.on_exit(0, 0)
        end
      end,
    }
  end,
})
vim.lsp.enable("fake_py_lsp")

vim.cmd("edit " .. vim.fn.fnameescape(lsp_nb))
local lsp_src = vim.api.nvim_get_current_buf()
local vbuf = lsp_bridge.get_virtual_buf(lsp_src)
assert_true(vbuf ~= nil and vim.api.nvim_buf_is_valid(vbuf), "Expected valid virtual .py buffer")
assert_eq(vim.bo[vbuf].buflisted, false, "vbuf must stay unlisted")
assert_eq(vim.bo[vbuf].buftype, "", "vbuf must have normal buftype for vim.lsp.enable")
assert_eq(vim.bo[vbuf].filetype, "python", "vbuf must have filetype=python")
assert_eq(vim.bo[vbuf].modified, false, "vbuf must stay unmodified")
assert_eq(vim.fn.glob(lsp_dir .. "/.pyo_lsp_*"), "", "Virtual .py file must never be written to disk")

local function has_client(buf, cname)
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    if c.name == cname then
      return c
    end
  end
  return nil
end

local ready_lsp = vim.wait(2000, function()
  return has_client(vbuf, "fake_py_lsp") ~= nil
    and has_client(lsp_src, "pyo_lsp") ~= nil
    and has_client(lsp_src, "fake_py_lsp") == nil
end, 20)
assert_true(ready_lsp, "Expected pyo_lsp on src_buf and fake_py_lsp only on vbuf")

-- Modify src_buf so sync must flush updated text before definition request
local cur_lsp_lines = vim.api.nvim_buf_get_lines(lsp_src, 0, -1, false)
cur_lsp_lines[#cur_lsp_lines] = "beta = alpha + 99"
vim.api.nvim_buf_set_lines(lsp_src, 0, -1, false, cur_lsp_lines)

local pyo_cli = assert(has_client(lsp_src, "pyo_lsp"))
local def_done, def_res = false, nil
pyo_cli:request("textDocument/definition", {
  textDocument = { uri = vim.uri_from_bufnr(lsp_src) },
  position = { line = 4, character = 8 },
}, function(_, r)
  def_res = r
  def_done = true
end, lsp_src)
assert_true(vim.wait(1000, function() return def_done end, 10), "Timed out waiting for definition via pyo_lsp")
assert_true(#backend_state.seen_defs == 1 and backend_state.seen_defs[1].uri == vim.uri_from_bufnr(vbuf),
  "Backend must receive virtual .py URI")
assert_true(backend_state.seen_defs[1].text:find("alpha + 99", 1, true) ~= nil,
  "Virtual .py text must be synced synchronously before forwarded LSP request")
assert_eq(def_res[1].uri, vim.uri_from_bufnr(lsp_src), "Returned Location URI must map back to .ipynb URI")

local hov_done, hov_res = false, nil
pyo_cli:request("textDocument/hover", {
  textDocument = { uri = vim.uri_from_bufnr(lsp_src) },
  position = { line = 4, character = 0 },
}, function(_, r)
  hov_res = r
  hov_done = true
end, lsp_src)
assert_true(vim.wait(1000, function() return hov_done end, 10), "Timed out waiting for hover via pyo_lsp")
assert_eq(hov_res.contents.value, "fake hover")

local cmp_done, cmp_res = false, nil
pyo_cli:request("textDocument/completion", {
  textDocument = { uri = vim.uri_from_bufnr(lsp_src) },
  position = { line = 4, character = 0 },
}, function(_, r)
  cmp_res = r
  cmp_done = true
end, lsp_src)
assert_true(vim.wait(1000, function() return cmp_done end, 10), "Timed out waiting for completion via pyo_lsp")
assert_eq(cmp_res.items[1].label, "fake_sym")

-- Publish diagnostics on both markdown line (0) and code line (#cur_lsp_lines - 1)
local code_diag_line = #cur_lsp_lines - 1
backend_state.dispatchers.notification("textDocument/publishDiagnostics", {
  uri = vim.uri_from_bufnr(vbuf),
  diagnostics = {
    {
      range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 3 } },
      severity = 1,
      message = "md noise",
    },
    {
      range = { start = { line = code_diag_line, character = 0 }, ["end"] = { line = code_diag_line, character = 4 } },
      severity = 1,
      message = "real code error",
    },
  },
})
assert_true(vim.wait(1000, function() return #vim.diagnostic.get(lsp_src) > 0 end, 10),
  "Expected mirrored code diagnostics on src_buf")
local src_diags = vim.diagnostic.get(lsp_src)
assert_eq(#src_diags, 1, "Markdown-line diagnostic must be filtered out")
assert_eq(src_diags[1].message, "real code error")
assert_eq(src_diags[1].lnum, code_diag_line)

vim.api.nvim_buf_delete(lsp_src, { force = true })
assert_eq(vim.api.nvim_buf_is_valid(vbuf), false, "Deleting src_buf must delete hidden virtual .py buffer")
assert_eq(vim.fn.glob(lsp_dir .. "/.pyo_lsp_*"), "", "Unloading .ipynb must leave zero files on disk")

-- 9b. Decoupled capability routing, multi-language LSP preservation, and ignore_clients/clients overrides
local function make_stub_lsp(name, fts, caps, on_hover)
  local closed_flag = false
  vim.lsp.config(name, {
    filetypes = fts,
    root_dir = function(bufnr, on_dir)
      if vim.api.nvim_buf_get_name(bufnr):find(lsp_dir, 1, true) then
        on_dir(lsp_dir)
      end
    end,
    cmd = function(dispatchers, _cfg)
      local nid = 0
      return {
        request = function(method, _params, cb, notify_reply)
          nid = nid + 1
          local mid = nid
          vim.schedule(function()
            if method == "initialize" then
              cb(nil, { capabilities = caps, serverInfo = { name = name } })
            elseif method == "textDocument/hover" then
              local txt = on_hover and on_hover() or (name .. " hover")
              cb(nil, { contents = { kind = "markdown", value = txt } })
            elseif method == "shutdown" then
              cb(nil, vim.NIL)
            else
              cb(nil, nil)
            end
            if notify_reply then notify_reply(mid) end
          end)
          return true, mid
        end,
        notify = function(method)
          if method == "exit" and not closed_flag then
            closed_flag = true
            dispatchers.on_exit(0, 0)
          end
          return true
        end,
        is_closing = function() return closed_flag end,
        terminate = function()
          if not closed_flag then
            closed_flag = true
            dispatchers.on_exit(0, 0)
          end
        end,
      }
    end,
  })
end

local linter_hover_calls = 0
make_stub_lsp("custom_py_linter", { "python" }, { textDocumentSync = 1, hoverProvider = true, codeActionProvider = true }, function()
  linter_hover_calls = linter_hover_calls + 1
  return "linter hover"
end)
make_stub_lsp("fake_multi_lsp", { "markdown", "python" }, { textDocumentSync = 1, hoverProvider = true })
vim.lsp.enable("custom_py_linter")
vim.lsp.enable("fake_multi_lsp")

vim.cmd("edit " .. vim.fn.fnameescape(lsp_nb))
local lsp_src2 = vim.api.nvim_get_current_buf()
local vbuf2 = lsp_bridge.get_virtual_buf(lsp_src2)
assert_true(vbuf2 ~= nil and vim.api.nvim_buf_is_valid(vbuf2))
assert_true(vim.wait(2000, function()
  return has_client(vbuf2, "custom_py_linter") ~= nil
    and has_client(vbuf2, "fake_py_lsp") ~= nil
    and has_client(lsp_src2, "pyo_lsp") ~= nil
    and has_client(lsp_src2, "fake_multi_lsp") ~= nil
    and has_client(vbuf2, "fake_multi_lsp") == nil
    and has_client(lsp_src2, "custom_py_linter") == nil
    and has_client(lsp_src2, "fake_py_lsp") == nil
end, 20), "Expected capability-ranked Python clients on vbuf2 and multi-lang client kept directly on src_buf")

local pyo_cli2 = assert(has_client(lsp_src2, "pyo_lsp"))
local h2_done, h2_res = false, nil
pyo_cli2:request("textDocument/hover", {
  textDocument = { uri = vim.uri_from_bufnr(lsp_src2) },
  position = { line = 4, character = 0 },
}, function(_, r)
  h2_res = r
  h2_done = true
end, lsp_src2)
assert_true(vim.wait(1000, function() return h2_done end, 10), "Timed out waiting for capability-routed hover")
assert_eq(h2_res.contents.value, "fake hover", "Hover must route by semantic capability score without hardcoded names")
assert_eq(linter_hover_calls, 0, "Arbitrary-named linter must not intercept hover ahead of full Python server")

vim.api.nvim_buf_delete(lsp_src2, { force = true })
vim.lsp.enable("custom_py_linter", false)
vim.lsp.enable("fake_multi_lsp", false)

-- Explicit opts.lsp.ignore_clients / opts.lsp.clients override
lsp_bridge.setup({
  lsp = {
    enabled = true,
    ignore_clients = { "fake_py_lsp" },
    clients = { "fake_explicit_bridge" },
  },
})
make_stub_lsp("fake_explicit_bridge", { "markdown", "python" }, { textDocumentSync = 1, hoverProvider = true })
vim.lsp.enable("fake_explicit_bridge")

vim.cmd("edit " .. vim.fn.fnameescape(lsp_nb))
local lsp_src3 = vim.api.nvim_get_current_buf()
local vbuf3 = lsp_bridge.get_virtual_buf(lsp_src3)
assert_true(vim.wait(2000, function()
  return has_client(lsp_src3, "fake_py_lsp") ~= nil
    and has_client(vbuf3, "fake_explicit_bridge") ~= nil
    and has_client(lsp_src3, "fake_explicit_bridge") == nil
end, 20), "ignore_clients must keep client on src_buf while explicit clients must bridge via vbuf")

vim.api.nvim_buf_delete(lsp_src3, { force = true })
vim.lsp.enable("fake_explicit_bridge", false)
vim.lsp.enable("fake_py_lsp", false)
lsp_bridge.setup({ lsp = { enabled = true } })

-- 10. Plaintext Markdown + LaTeX highlighting inside .ipynb buffers
local hl_nb = tmp_dir .. "/hl_test.ipynb"
write_text(hl_nb, [[{
 "cells": [
  {
   "cell_type": "markdown",
   "id": "mhl",
   "metadata": {},
   "source": [
    "# Kalman Intro\n",
    "State $x + \\alpha_k$ costs $5 and $10.\n",
    "Display $$y = \\frac{a}{b}$$ here.\n",
    "\\begin{aligned}\n",
    "P &= F P F^T \\\\\n",
    "K &= P H^T\n",
    "\\end{aligned}\n"
   ]
  },
  {
   "cell_type": "code",
   "execution_count": 1,
   "id": "chl",
   "metadata": {},
   "outputs": [],
   "source": ["x = 42  # $not_latex$\n"]
  }
 ],
 "metadata": {}, "nbformat": 4, "nbformat_minor": 5
}]])
vim.cmd("edit " .. vim.fn.fnameescape(hl_nb))
local hl_buf = vim.api.nvim_get_current_buf()
local hl_ns = vim.api.nvim_get_namespaces()["pyo_plaintext_hl"]
assert_true(hl_ns ~= nil, "Expected pyo_plaintext_hl namespace")
local marks = vim.api.nvim_buf_get_extmarks(hl_buf, hl_ns, 0, -1, { details = true })
assert_true(#marks > 0, "Expected plaintext Markdown/LaTeX extmarks on .ipynb buffer")

local function has_hl_on_line(target_sub, hl_group)
  local blines = vim.api.nvim_buf_get_lines(hl_buf, 0, -1, false)
  local row0 = nil
  for i, l in ipairs(blines) do
    if l:find(target_sub, 1, true) then
      row0 = i - 1
      break
    end
  end
  assert_true(row0 ~= nil, "Missing expected line matching: " .. target_sub)
  for _, m in ipairs(marks) do
    if m[2] == row0 and m[4] and m[4].hl_group == hl_group then
      return true
    end
  end
  return false
end

assert_true(has_hl_on_line("# Kalman Intro", "PyoMdH1"), "Heading must get PyoMdH1")
assert_true(has_hl_on_line("State $x +", "PyoMdText"), "Prose line must get PyoMdText")
assert_true(has_hl_on_line("State $x +", "PyoMdMath"), "Inline $x + \\alpha_k$ must get PyoMdMath")
assert_true(has_hl_on_line("State $x +", "PyoMdMathDelim"), "Inline $ must get PyoMdMathDelim")
assert_true(has_hl_on_line("State $x +", "PyoMdMathCmd"), "\\alpha must get PyoMdMathCmd")
assert_true(has_hl_on_line("Display $$y =", "PyoMdMathCmd"), "\\frac must get PyoMdMathCmd")
assert_true(has_hl_on_line("\\begin{aligned}", "PyoMdMathDelim"), "\\begin{aligned} must get PyoMdMathDelim")
assert_true(has_hl_on_line("P &= F P F^T", "PyoMdMathOp"), "^ / & in aligned must get PyoMdMathOp")
assert_true(has_hl_on_line("# %% [1]", "PyoCellHeader"), "Code cell header must get PyoCellHeader")
assert_true(not has_hl_on_line("x = 42", "PyoMdText"), "Code cell body must NOT get PyoMdText")
assert_true(not has_hl_on_line("x = 42", "PyoMdMath"), "Code cell body must NOT get PyoMdMath")

-- Currency '$5 and $10' span must NOT get PyoMdMath
local cur_row0 = nil
for i, l in ipairs(vim.api.nvim_buf_get_lines(hl_buf, 0, -1, false)) do
  if l:find("costs $5 and $10", 1, true) then
    cur_row0 = i - 1
    local cs = l:find("$5 and $10", 1, true) - 1
    for _, m in ipairs(marks) do
      if m[2] == cur_row0 and m[4] and m[4].hl_group == "PyoMdMath" then
        assert_true(m[3] < cs, "Currency '$5 and $10' must not be highlighted as PyoMdMath")
      end
    end
  end
end
assert_true(cur_row0 ~= nil, "Missing currency test line")
vim.api.nvim_buf_delete(hl_buf, { force = true })

-- 11. Parser & codec hardening regressions:
-- 11a. Refuse nbformat v3 / worksheets-only notebooks and JSON array roots
local v3_json = '{"nbformat":3,"nbformat_minor":0,"metadata":{},"worksheets":[{"cells":[{"cell_type":"code","input":["x=1"]}]}]}'
local v3_nb, v3_err = notebook.parse_ipynb(v3_json)
assert_true(v3_nb == nil, "v3 notebook must be refused")
assert_true(v3_err:lower():find("upgrade", 1, true) ~= nil and v3_err:find("v4", 1, true) ~= nil, "v3 error must ask user to upgrade to v4")

local arr_nb, arr_err = notebook.parse_ipynb('[1, 2, 3]')
assert_true(arr_nb == nil and arr_err ~= nil, "Top-level JSON array must be refused")
local empty_arr_nb, empty_arr_err = notebook.parse_ipynb('[]')
assert_true(empty_arr_nb == nil and empty_arr_err ~= nil, "Empty JSON array [] must be refused")

-- Opening a v3 file must lock the buffer readonly and refuse to overwrite disk on write
local v3_path = tmp_dir .. "/legacy_v3.ipynb"
write_text(v3_path, v3_json)
local ok_v3_edit, err_v3_edit = pcall(vim.cmd, "edit " .. vim.fn.fnameescape(v3_path))
assert_true(not ok_v3_edit, "Opening v3 notebook should surface error notification")
assert_true(tostring(err_v3_edit):find("Unsupported nbformat v3", 1, true) ~= nil, "Error should mention nbformat v3")
local v3_buf = vim.api.nvim_get_current_buf()
assert_true(vim.b[v3_buf].pyo_read_failed == true, "Failed v3 read must set pyo_read_failed")
assert_true(vim.bo[v3_buf].modifiable == false and vim.bo[v3_buf].readonly == true, "Failed v3 buffer must be readonly/non-modifiable")
assert_true(vim.bo[v3_buf].modified == false, "Failed v3 buffer must not be modified")
local buffer_mod = require("pyo.buffer")
buffer_mod.on_buf_write(v3_buf, v3_path)
pcall(vim.cmd, "write!")
assert_eq(table.concat(vim.fn.readfile(v3_path, "b"), "\n"), v3_json, "Write after failed v3 read must leave disk untouched")
vim.api.nvim_buf_delete(v3_buf, { force = true })

-- 11b. # %% inside Python triple-quoted strings in code cells must not split cells across notebook/lsp/render
local py_triple_lines = {
  "# %% [1]",
  's = """',
  "# %% [2] fake header",
  '"""',
  "a = '''",
  "# %% fake single-triple header",
  "'''",
  "",
  "# %% [2]",
  "z = 3",
}
local py_nb = assert(notebook.parse_ipynb(""))
local py_ranges = notebook.from_plaintext(py_nb, py_triple_lines)
assert_eq(#py_nb.cells, 2, "# %% inside Python triple-quotes must not split code cell")
assert_eq(#py_ranges, 2)
assert_true(py_nb.cells[1].source:find("# %% [2] fake header", 1, true) ~= nil, "Fake header must stay inside cell 1 source")

local lsp_py, lsp_mask = require("pyo.lsp").plaintext_to_python(py_triple_lines)
assert_eq(lsp_py[3], "# %% [2] fake header", "LSP virtual python must preserve # %% inside Python string")
assert_true(lsp_mask[3] == true, "Line inside Python triple-quoted string must keep code_mask=true")
assert_eq(lsp_py[6], "# %% fake single-triple header")
assert_true(lsp_mask[6] == true)

local py_hl_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(py_hl_buf, 0, -1, false, py_triple_lines)
require("pyo.render").highlight_plaintext(py_hl_buf)
local py_hl_marks = vim.api.nvim_buf_get_extmarks(py_hl_buf, hl_ns, 0, -1, { details = true })
for _, m in ipairs(py_hl_marks) do
  if m[2] == 2 or m[2] == 5 then
    assert_true(m[4].hl_group ~= "PyoCellHeader", "Fake # %% inside Python string must not highlight as PyoCellHeader")
  end
end
vim.api.nvim_buf_delete(py_hl_buf, { force = true })

-- 11c. Intentional trailing blank line, CRLF normalization, extra top-level keys, and empty v4 round-trip
local crlf_extra_json = '{\n "cells": [\n  {\n   "cell_type": "code",\n   "execution_count": null,\n   "id": "c1",\n   "metadata": {},\n   "outputs": [],\n   "source": ["x = 1\\r\\n", "\\r\\n"]\n  },\n  {\n   "cell_type": "code",\n   "execution_count": null,\n   "id": "c2",\n   "metadata": {},\n   "outputs": [],\n   "source": ["y = 2\\n"]\n  }\n ],\n "custom_top": "keep_me",\n "metadata": {},\n "nbformat": 4,\n "nbformat_minor": 5\n}'
local cx_nb = assert(notebook.parse_ipynb(crlf_extra_json))
assert_eq(cx_nb.cells[1].source, "x = 1\n", "CRLF trailing blank line should normalize to LF and preserve trailing newline in body")
assert_eq(cx_nb.extra.custom_top, "keep_me", "Extra top-level keys must be preserved on parse")
local cx_lines = notebook.to_plaintext(cx_nb)
assert(notebook.from_plaintext(cx_nb, cx_lines))
local cx_ser = notebook.serialize_ipynb(cx_nb)
assert_true(cx_ser:find('"custom_top": "keep_me"', 1, true) ~= nil, "Extra top-level key must serialize cleanly")
local cx_re = assert(notebook.parse_ipynb(cx_ser))
assert_eq(cx_re.cells[1].source, "x = 1\n", "Intentional trailing blank line in code cell 1 must survive round-trip")

local empty_v4_json = '{\n "cells": [],\n "metadata": {},\n "nbformat": 4,\n "nbformat_minor": 5\n}'
local empty_v4 = assert(notebook.parse_ipynb(empty_v4_json))
assert_eq(#empty_v4.cells, 0)
local empty_pt, empty_ranges = notebook.to_plaintext(empty_v4)
assert_eq(#empty_pt, 1)
assert_eq(empty_pt[1], "")
assert_eq(#empty_ranges, 0)
notebook.from_plaintext(empty_v4, empty_pt)
assert_eq(#empty_v4.cells, 0, "Empty v4 notebook must stay 0 cells on round-trip")

-- 12. Comprehensive defensive bug-fix regressions:
-- 12a. JSON null (vim.NIL) in nbformat/nbformat_minor/cell_type/id
local null_meta_nb = assert(notebook.parse_ipynb('{"cells":[{"cell_type":null,"id":null,"metadata":{},"outputs":[],"source":"x=1"}],"metadata":{},"nbformat":null,"nbformat_minor":null}'))
assert_eq(null_meta_nb.nbformat, 4)
assert_eq(null_meta_nb.nbformat_minor, 5)
assert_eq(null_meta_nb.cells[1].cell_type, "code")
assert(notebook.from_plaintext(null_meta_nb, { "# %% [1]", "x=1" }))
local null_ser = notebook.serialize_ipynb(null_meta_nb)
assert_true(null_ser:find("vim.NIL", 1, true) == nil, "Serialized JSON must never contain vim.NIL")

-- 12b. Markdown cell with """ and %%timeit uses ''' fallback and match_cell_header ignores # %%timeit
assert_eq(notebook.match_cell_header("# %%timeit"), nil, "# %%timeit must not match as cell header")
assert_eq(notebook.match_cell_header("# %% [markdown]"), "[markdown]")
local md_magic_nb = assert(notebook.parse_ipynb('{"cells":[{"cell_type":"markdown","id":"m1","metadata":{},"source":"\\"\\"\\"doc\\"\\"\\"\\n%%timeit\\nx=1"}],"metadata":{},"nbformat":4,"nbformat_minor":5}'))
local md_magic_pt = notebook.to_plaintext(md_magic_nb)
notebook.from_plaintext(md_magic_nb, md_magic_pt)
assert_eq(#md_magic_nb.cells, 1, "Markdown cell with \"\"\" and %%timeit must stay 1 cell")
assert_eq(md_magic_nb.cells[1].cell_type, "markdown")
assert_true(md_magic_nb.cells[1].source:find("%%timeit", 1, true) ~= nil)

-- 12c. :w copy.ipynb does not hijack original buffer state/modified/filepath
local orig_nb_path = tmp_dir .. "/orig_copy_test.ipynb"
local copy_nb_path = tmp_dir .. "/copy_target.ipynb"
write_text(orig_nb_path, '{"cells":[{"cell_type":"code","execution_count":null,"id":"c1","metadata":{},"outputs":[],"source":"a = 1"}],"metadata":{},"nbformat":4,"nbformat_minor":5}')
vim.cmd("edit " .. vim.fn.fnameescape(orig_nb_path))
local orig_buf = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(orig_buf, 1, 2, false, { "a = 999" })
assert_true(vim.bo[orig_buf].modified == true)
vim.cmd("write! " .. vim.fn.fnameescape(copy_nb_path))
assert_true(vim.fn.filereadable(copy_nb_path) == 1, "Copy file must be written")
assert_true(vim.bo[orig_buf].modified == true, ":w copy must preserve modified=true on original buffer")
local st_orig = require("pyo.buffer").get_state(orig_buf)
assert_true(st_orig.filepath:find("orig_copy_test.ipynb", 1, true) ~= nil, ":w copy must not change original state.filepath")

-- 12d. :set nohidden + :Jview toggle and :e! reload keep state valid without crash
local prev_hidden = vim.o.hidden
vim.o.hidden = false
st_orig.latex_sizes[1] = 2.0
vim.cmd("Jview")
local pwin_buf = vim.api.nvim_get_current_buf()
assert_true(pwin_buf ~= orig_buf, ":Jview must switch to preview buffer under nohidden")
vim.cmd("Jview")
assert_eq(vim.api.nvim_get_current_buf(), orig_buf, ":Jview toggle back must succeed under nohidden")
vim.o.hidden = prev_hidden
vim.cmd("edit!")
assert_true(require("pyo.buffer").get_state(orig_buf) ~= nil, ":e! reload must preserve state")
assert_eq(require("pyo.buffer").get_state(orig_buf).latex_sizes[1], 2.0, ":e! reload must preserve latex_sizes")
vim.api.nvim_buf_delete(orig_buf, { force = true })

-- 12e. Multiline error output in render_plaintext_stubs & **foo** plain **bar** highlighting
local err_stub_nb = tmp_dir .. "/err_stub.ipynb"
write_text(err_stub_nb, '{"cells":[{"cell_type":"code","execution_count":1,"id":"e1","metadata":{},"outputs":[{"output_type":"error","ename":"ValueError","evalue":"line 1\\nline 2","traceback":[]}],"source":"raise ValueError()"}],"metadata":{},"nbformat":4,"nbformat_minor":5}')
vim.cmd("edit " .. vim.fn.fnameescape(err_stub_nb))
local err_buf = vim.api.nvim_get_current_buf()
local st_err = require("pyo.buffer").get_state(err_buf)
require("pyo.render").render_plaintext_stubs(err_buf, st_err)
vim.api.nvim_buf_delete(err_buf, { force = true })

local bold_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(bold_buf, 0, -1, false, { "# %% [markdown]", "**foo** plain **bar**" })
require("pyo.render").highlight_plaintext(bold_buf)
local bmarks = vim.api.nvim_buf_get_extmarks(bold_buf, hl_ns, 0, -1, { details = true })
local plain_col = string.find("**foo** plain **bar**", "plain", 1, true) - 1
for _, m in ipairs(bmarks) do
  if m[2] == 1 and m[4] and m[4].hl_group == "PyoMdBold" then
    assert_true(not (m[3] <= plain_col and m[4].end_col > plain_col), "Plain text between **foo** and **bar** must not be PyoMdBold")
  end
end
vim.api.nvim_buf_delete(bold_buf, { force = true })

-- 12f. markdown.lua: tex_to_unicode, math swallow, multi-image line, widgets newline/step, lsp %/!=, Jsl nan
assert_eq(markdown.tex_to_unicode([[ \rightarrow ]]), "→")
assert_eq(markdown.tex_to_unicode([[ \bigcup ]]), "⋃")
assert_true(markdown.tex_to_unicode([[ \sqrt[3]{x} ]]):find("√x", 1, true) ~= nil)
local dd_lines = { "$$x^2$$ and $$y^2$$", "After prose ![a](1.png) ![b](2.png)" }
assert_eq(markdown.count_math_blocks(dd_lines), 2, "Multiple inline $$ on one line must count as 2")
local r_ctx = { lines = {}, hl_ops = {}, link_lines = {}, link_spans = {}, anchors = {}, width = 80 }
markdown.render(dd_lines, r_ctx)
assert_true(table.concat(r_ctx.lines, "\n"):find("After prose", 1, true) ~= nil, "Prose after $$x^2$$ and $$y^2$$ must not be swallowed")

local w_nl = require("pyo.widgets")
w_nl.clear_all()
w_nl.handle_comm_open(tmp_dir .. "/w.ipynb", "wnl1", "jupyter.widget", {
  _model_name = "IntSliderModel", description = "a\nb", min = 0, max = 10, step = 0, value = 1,
})
local wctx = { lines = {}, hl_ops = {}, widget_lines = {}, max_width = 70 }
w_nl.render_widget(tmp_dir .. "/w.ipynb", "wnl1", wctx)
assert_true(wctx.lines[1]:find("\n", 1, true) == nil, "Widget rendered line must not contain newlines")
local wmeth = w_nl.interact(tmp_dir .. "/w.ipynb", wctx.widget_lines[1], "inc")
assert_eq(wmeth, "update", "Slider with step=0 must clamp to positive step and respond to inc")
w_nl.clear_all()

local lsp_cont, lsp_cont_mask = require("pyo.lsp").plaintext_to_python({
  "# %% [1]",
  "msg = (",
  '  "hi %s"',
  "  % name",
  ")",
  "ok = (a",
  "  != b)",
})
assert_eq(lsp_cont_mask[4], true, "Multiline modulo % line must keep code_mask=true")
assert_eq(lsp_cont_mask[7], true, "Multiline != line must keep code_mask=true")
assert_eq(lsp_cont[4], "  % name")
assert_eq(lsp_cont[7], "  != b)")

local cur_scale_before = require("pyo.buffer").get_latex_scale()
local ok_nan = require("pyo.commands").set_latex_scale("nan")
assert_true(not ok_nan, ":Jsl nan must be rejected")
assert_eq(require("pyo.buffer").get_latex_scale(), cur_scale_before, ":Jsl nan must not poison default scale")

-- 13. Fuzz-discovered defensive regressions:
;(function()
-- 13a. serialize_ipynb accepts cell.source passed as string[] table
local list_src_raw = notebook.serialize_ipynb({
  nbformat = 4,
  nbformat_minor = 5,
  metadata = {},
  cells = {
    { cell_type = "code", id = "ls1", metadata = {}, execution_count = 1, outputs = {}, source = { "x = 1\n", "y = 2\n" } },
  },
})
local list_src_parsed = assert(notebook.parse_ipynb(list_src_raw))
assert_eq(list_src_parsed.cells[1].source, "x = 1\ny = 2")

-- 13b. markdown.tex_to_unicode and markdown.render strip NUL bytes (\0) and CR without E976
assert_eq(markdown.tex_to_unicode("\\sqrt{\0x}\r\n"), "√x")
local nul_ctx = { lines = {}, hl_ops = {}, link_lines = {}, link_spans = {}, anchors = {}, width = 60 }
markdown.render({ "Hello\0world\r", "\\hat{\0a} and $b\0_1$" }, nul_ctx)
for _, l in ipairs(nul_ctx.lines) do
  assert_true(l:find("[\r\n%z]") == nil, "Rendered markdown line must never contain CR, LF, or NUL")
end

-- 13c. lsp._rewrite_uris handles cyclic tables without stack overflow
local cyc_tbl = { uri = "file:///tmp/a.ipynb" }
cyc_tbl.self_ref = cyc_tbl
local rewritten_cyc = require("pyo.lsp")._rewrite_uris(cyc_tbl, "file:///tmp/a.ipynb", "file:///tmp/a.py")
assert_eq(rewritten_cyc.uri, "file:///tmp/a.py")
assert_eq(rewritten_cyc.self_ref, rewritten_cyc, "Cyclic reference must be preserved safely")

-- 13d. widgets.render_widget sanitizes CR/NUL in labels and handles NaN/Inf bounds cleanly
w_nl.clear_all()
w_nl.handle_comm_open(tmp_dir .. "/w2.ipynb", "wlbl", "jupyter.widget", {
  _model_name = "LabelModel", value = "hello\r\nworld\0!",
})
w_nl.handle_comm_open(tmp_dir .. "/w2.ipynb", "wnan", "jupyter.widget", {
  _model_name = "FloatSliderModel", description = "bad\0\r", min = 0 / 0, max = 1 / 0, step = 0 / 0, value = 0 / 0,
})
w_nl.handle_comm_open(tmp_dir .. "/w2.ipynb", "wsci_lo", "jupyter.widget", {
  _model_name = "FloatSliderModel", description = "Cavity", min = 1e-7, max = 1e-5, step = 1e-7, value = 1e-6,
})
w_nl.handle_comm_open(tmp_dir .. "/w2.ipynb", "wsci_hi", "jupyter.widget", {
  _model_name = "FloatSliderModel", description = "Carrier", min = 1e13, max = 1e15, step = 1e12, value = 1e14,
})
local w2ctx = { lines = {}, hl_ops = {}, widget_lines = {}, max_width = 70 }
w_nl.render_widget(tmp_dir .. "/w2.ipynb", "wlbl", w2ctx)
w_nl.render_widget(tmp_dir .. "/w2.ipynb", "wnan", w2ctx)
w_nl.render_widget(tmp_dir .. "/w2.ipynb", "wsci_lo", w2ctx)
w_nl.render_widget(tmp_dir .. "/w2.ipynb", "wsci_hi", w2ctx)
for _, l in ipairs(w2ctx.lines) do
  assert_true(l:find("[\r\n%z]") == nil, "Widget lines must not contain CR, LF, or NUL")
end
for _, op in ipairs(w2ctx.hl_ops) do
  assert_true(op.line >= 0 and op.line < #w2ctx.lines, "Widget hl_op line in bounds")
  assert_true(op.col >= 0 and op.end_col >= op.col and op.end_col <= #w2ctx.lines[op.line + 1], "Widget hl_op cols in bounds")
end
assert_true(w2ctx.lines[4]:find("1e%-06", 1) ~= nil, "1e-6 float slider must format in scientific notation, not 0.0")
assert_true(w2ctx.lines[5]:find("1e%+14", 1) ~= nil, "1e14 float slider must format in compact scientific notation")
for _, info in pairs(w2ctx.widget_lines) do
  local _, payload = w_nl.interact(tmp_dir .. "/w2.ipynb", info, "inc")
  if type(payload) == "table" and type(payload.value) == "number" then
    assert_true(payload.value == payload.value and math.abs(payload.value) ~= math.huge, "interact value must stay finite")
  end
end
w_nl.clear_all()

-- 13e. Malformed code fence lang in markdown must not trigger E79 wildcard errors
local wild_ctx = { lines = {}, hl_ops = {}, link_lines = {}, link_spans = {}, anchors = {}, width = 60 }
markdown.render({ "```*{[bad", "x = 1", "```" }, wild_ctx)
assert_true(#wild_ctx.lines > 0)
end)()

-- 14. Hermetic :Jinstall args parsing & auto_start ("manual" | "on_command" | "on_open")
;(function()
  local cmd_mod = require("pyo.commands")
  local srv_mod = require("pyo.server")
  local buf_mod = require("pyo.buffer")

  local orig_opts = vim.deepcopy(buf_mod.opts)
  local orig_start = srv_mod.start
  local orig_install = srv_mod.install_packages
  local start_calls = 0
  local install_calls = {}

  srv_mod.start = function()
    start_calls = start_calls + 1
    srv_mod.running = true
    return true
  end
  srv_mod.install_packages = function(target_path, pkgs, rfiles)
    table.insert(install_calls, { target = target_path, pkgs = pkgs, rfiles = rfiles })
    return true, nil
  end
  srv_mod.running = false

  -- manual mode: :Jinstall scipy fails
  buf_mod.opts = vim.tbl_deep_extend("force", vim.deepcopy(orig_opts), { auto_start = "manual" })
  local ok_man, err_man = cmd_mod.install_args({ "scipy" })
  assert_true(not ok_man and err_man:find("not started", 1, true) ~= nil, ":Jinstall pkg must fail when stopped in manual mode")

  -- invalid '-' flags fail loudly even before checking server state
  local ok_dash, _ = cmd_mod.install_args({ "-" })
  assert_true(not ok_dash, "Bare '-' must fail")
  local ok_flag, _ = cmd_mod.install_args({ "--unknown" })
  assert_true(not ok_flag, "Unknown '--flag' must fail")
  local ok_miss, _ = cmd_mod.install_args({ "-" .. tmp_dir .. "/no_such_reqs.txt" })
  assert_true(not ok_miss, "Missing -<file.txt> must fail")

  -- on_command auto-start + mixed -<file> + package args
  local req_txt = tmp_dir .. "/my_reqs.txt"
  write_text(req_txt, "numpy\n")
  local auto_nb = tmp_dir .. "/auto_test.ipynb"
  write_text(auto_nb, '{"cells":[{"cell_type":"code","id":"a1","metadata":{},"execution_count":null,"outputs":[],"source":["x = 1"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}\n')
  vim.cmd("edit " .. vim.fn.fnameescape(auto_nb))
  local auto_buf = vim.api.nvim_get_current_buf()

  buf_mod.opts = vim.tbl_deep_extend("force", vim.deepcopy(orig_opts), { auto_start = "on_command" })
  srv_mod.running = false
  local ok_ac, err_ac = cmd_mod.install_args({ "-my_reqs.txt", "scipy", "matplotlib" })
  assert_true(ok_ac, "Expected on_command auto-start + install_packages to succeed: " .. tostring(err_ac))
  assert_eq(start_calls, 1, "on_command must auto-start stopped server")
  assert_eq(#install_calls, 1)
  assert_eq(#install_calls[1].rfiles, 1)
  local uv_rt = vim.uv or vim.loop
  assert_eq(uv_rt.fs_realpath(install_calls[1].rfiles[1]), uv_rt.fs_realpath(req_txt))
  assert_eq(#install_calls[1].pkgs, 2)
  assert_eq(install_calls[1].pkgs[1], "scipy")

  -- on_open auto-start triggers when reading an .ipynb file
  vim.api.nvim_buf_delete(auto_buf, { force = true })
  srv_mod.running = false
  buf_mod.opts = vim.tbl_deep_extend("force", vim.deepcopy(orig_opts), { auto_start = "on_open" })
  vim.cmd("edit " .. vim.fn.fnameescape(auto_nb))
  local auto_buf2 = vim.api.nvim_get_current_buf()
  assert_eq(start_calls, 2, "on_open must auto-start server when opening .ipynb")
  vim.api.nvim_buf_delete(auto_buf2, { force = true })

  -- Restore originals cleanly
  srv_mod.running = false
  srv_mod.start = orig_start
  srv_mod.install_packages = orig_install
  buf_mod.opts = orig_opts
end)()

-- 15. :Ja -auto, :Jr -auto flag parsing, and :Jclear cache clearing
;(function()
  local cmd_mod = require("pyo.commands")
  local srv_mod = require("pyo.server")
  local buf_mod = require("pyo.buffer")
  local uv_rt = vim.uv or vim.loop

  local orig_opts = vim.deepcopy(buf_mod.opts)
  local orig_exec = srv_mod.execute_batch
  local orig_stop = srv_mod.stop
  local seen_batches = {}
  local stop_calls = 0

  srv_mod.execute_batch = function(_b, fp, targets, _cells, eopts)
    table.insert(seen_batches, { fp = fp, targets = targets, opts = eopts })
    return true, nil
  end
  srv_mod.stop = function(_o)
    stop_calls = stop_calls + 1
    srv_mod.running = false
    return true
  end

  local cache_root = tmp_dir .. "/cache_proj"
  vim.fn.mkdir(cache_root .. "/.git", "p")
  local cache_nb = cache_root .. "/c.ipynb"
  write_text(cache_nb, '{"cells":[{"cell_type":"code","id":"k1","metadata":{},"execution_count":null,"outputs":[],"source":["x = 1\n"]},{"cell_type":"code","id":"k2","metadata":{},"execution_count":null,"outputs":[],"source":["y = 2\n"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}\n')
  vim.cmd("edit " .. vim.fn.fnameescape(cache_nb))
  local cbuf = vim.api.nvim_get_current_buf()

  srv_mod.running = true
  buf_mod.opts = vim.tbl_deep_extend("force", vim.deepcopy(orig_opts), { cache = false })

  -- :Ja -auto & :Jr -auto flag forwarding
  assert_true(cmd_mod.run_all({ "-auto" }), ":Ja -auto must succeed")
  assert_eq(seen_batches[#seen_batches].opts.auto_install, true)
  assert_true(cmd_mod.run_all({}), ":Ja without flag must set auto_install=false")
  assert_eq(seen_batches[#seen_batches].opts.auto_install, false)
  local ok_bad_ja = cmd_mod.run_all({ "--bogus" })
  assert_true(not ok_bad_ja, ":Ja --bogus must error")

  assert_true(cmd_mod.run_range({ "-auto", "1-2" }, { bang = false }), ":Jr -auto 1-2 must succeed")
  assert_eq(seen_batches[#seen_batches].opts.auto_install, true)
  assert_eq(#seen_batches[#seen_batches].targets, 2)
  assert_true(cmd_mod.run_range({ "2", "-auto" }, { bang = true }), ":Jr! 2 -auto must succeed")
  assert_eq(seen_batches[#seen_batches].opts.auto_install, true)
  assert_eq(seen_batches[#seen_batches].opts.resolve_deps, false)
  local ok_bad_jr = cmd_mod.run_range({ "-bogus", "1" }, {})
  assert_true(not ok_bad_jr, ":Jr -bogus 1 must error")

  -- :Jclear when cache disabled -> error without stopping server
  local ok_dis, err_dis = cmd_mod.clear_cache()
  assert_true(not ok_dis and err_dis:find("disabled", 1, true) ~= nil)
  assert_eq(stop_calls, 0, ":Jclear with cache=false must not stop server")

  -- :Jclear when cache enabled but no valid cache entry -> error without stopping server
  local test_cdir = tmp_dir .. "/pyo_test_cache"
  vim.fn.mkdir(test_cdir .. "/venvs", "p")
  buf_mod.opts = vim.tbl_deep_extend("force", vim.deepcopy(orig_opts), {
    cache = true,
    cache_dir = test_cdir,
  })
  local ok_miss_c, err_miss_c = cmd_mod.clear_cache()
  assert_true(not ok_miss_c and err_miss_c:find("no valid cached", 1, true) ~= nil)
  assert_eq(stop_calls, 0, ":Jclear with missing entry must not stop server")

  -- Valid cache entry -> stops server, deletes venv_dir, removes key from venv_cache.json
  local canon_root = srv_mod.find_repo_root(cache_nb)
  local fake_venv = test_cdir .. "/venvs/repo-1234"
  vim.fn.mkdir(fake_venv .. "/bin", "p")
  local fake_py = fake_venv .. "/bin/python"
  write_text(fake_py, "#!/bin/sh\nexit 0\n")
  vim.fn.setfperm(fake_py, "rwxr-xr-x")
  write_text(test_cdir .. "/venv_cache.json", vim.json.encode({
    [canon_root] = { venv_dir = fake_venv, python = fake_py, created_at = 1 },
  }))

  local ok_clr, err_clr = cmd_mod.clear_cache()
  assert_true(ok_clr, "Expected :Jclear to succeed: " .. tostring(err_clr))
  assert_eq(stop_calls, 1, ":Jclear must stop running server")
  assert_eq(vim.fn.isdirectory(fake_venv), 0, ":Jclear must delete cached venv directory")
  local map_raw = table.concat(vim.fn.readfile(test_cdir .. "/venv_cache.json"), "\n")
  local decoded_map = vim.json.decode(map_raw)
  assert_true(decoded_map[canon_root] == nil, ":Jclear must remove root key from venv_cache.json")

  -- Second :Jclear must error because entry is gone
  local ok_clr2 = cmd_mod.clear_cache()
  assert_true(not ok_clr2, "Second :Jclear after wipe must fail")

  vim.api.nvim_buf_delete(cbuf, { force = true })
  srv_mod.running = false
  srv_mod.execute_batch = orig_exec
  srv_mod.stop = orig_stop
  buf_mod.opts = orig_opts
end)();

-- ── Driver persistent disk cache, in-place widget patching & incremental diff ───────────────────────
(function()
  local driver_mod = require("pyo.driver")
  local render_mod = require("pyo.render")
  local widgets_mod = require("pyo.widgets")
  local graphics_mod = require("pyo.graphics")

  -- 1) In-place widget patching across duplicate slider lines + incremental render_buffer diff
  local nb_path = tmp_dir .. "/perf_widget.ipynb"
  local nb_json = vim.json.encode({
    cells = {
      {
        cell_type = "markdown",
        metadata = vim.empty_dict(),
        source = { "# Title One\n", "\n", "Formula $x_1$ and text.\n" },
      },
      {
        cell_type = "code",
        metadata = vim.empty_dict(),
        execution_count = 1,
        outputs = {
          {
            output_type = "display_data",
            data = {
              ["application/vnd.jupyter.widget-view+json"] = { model_id = "sl_1" },
            },
            metadata = vim.empty_dict(),
          },
        },
        source = { "interact(f, x=1)\n" },
      },
      {
        cell_type = "code",
        metadata = vim.empty_dict(),
        execution_count = 2,
        outputs = {
          {
            output_type = "display_data",
            data = {
              ["application/vnd.jupyter.widget-view+json"] = { model_id = "sl_1" },
            },
            metadata = vim.empty_dict(),
          },
          {
            output_type = "stream",
            name = "stdout",
            text = "line A\n",
          },
        },
        source = { "print('tail')\n" },
      },
    },
    metadata = vim.empty_dict(),
    nbformat = 4,
    nbformat_minor = 5,
  })
  write_text(nb_path, nb_json)
  local parsed_nb = assert(notebook.parse_ipynb(nb_json))
  widgets_mod.handle_comm_open(nb_path, "sl_1", "jupyter.widget", {
    _model_name = "FloatSliderModel",
    description = "freq",
    min = 0.0,
    max = 10.0,
    step = 0.5,
    value = 2.0,
  })

  local pbuf = vim.api.nvim_create_buf(false, true)
  local st = {
    kind = "ipynb",
    filepath = nb_path,
    nb = parsed_nb,
    preview_buf = pbuf,
    pending_clear = {},
    latex_sizes = {},
  }
  render_mod.render_buffer(pbuf, st, { max_width = 72 }, -1, 1.0)
  local orig_line_count = vim.api.nvim_buf_line_count(pbuf)

  local w_lines = {}
  for lnr, winfo in pairs(st.widget_lines or {}) do
    if winfo.comm_id == "sl_1" then
      table.insert(w_lines, lnr)
    end
  end
  assert_eq(#w_lines, 2, "Expected slider comm sl_1 on two rendered lines")

  -- Update model value and patch in-place
  widgets_mod.handle_comm_msg(nb_path, "sl_1", "update", { value = 7.5 }, nil)
  assert_true(render_mod.patch_widget_lines(pbuf, st, "sl_1"), "patch_widget_lines must succeed")
  for _, lnr in ipairs(w_lines) do
    local txt = vim.api.nvim_buf_get_lines(pbuf, lnr - 1, lnr, false)[1]
    assert_true(txt:find("7.5", 1, true) ~= nil, "Patched slider line must display 7.5: " .. tostring(txt))
  end

  -- Drag clamping, bracket click tolerance, and wide-window track width
  local winfo_1 = st.widget_lines[w_lines[1]]
  local s_col, e_col = winfo_1.track_start_vcol, winfo_1.track_end_vcol
  local _, p_left = widgets_mod.interact(nb_path, winfo_1, "drag", s_col - 15)
  assert_eq(p_left.value, 0.0, "drag past left track edge must clamp to min")
  local _, p_right = widgets_mod.interact(nb_path, winfo_1, "drag", e_col + 25)
  assert_eq(p_right.value, 10.0, "drag past right track edge must clamp to max")
  local _, p_mid = widgets_mod.interact(nb_path, winfo_1, "drag", math.floor((s_col + e_col) / 2))
  assert_true(p_mid.value >= 4.5 and p_mid.value <= 5.5, "drag near midpoint must land near 5.0: " .. tostring(p_mid.value))
  local m_far, _ = widgets_mod.interact(nb_path, winfo_1, "click", 1)
  assert_true(m_far == nil, "click far outside track must return nil")
  local _, p_br_l = widgets_mod.interact(nb_path, winfo_1, "click", s_col - 1)
  assert_eq(p_br_l.value, 0.0, "click on opening bracket [ must clamp to min")
  local _, p_br_r = widgets_mod.interact(nb_path, winfo_1, "click", e_col + 1)
  assert_eq(p_br_r.value, 10.0, "click on closing bracket ] must clamp to max")
  local _, _, wide_info = widgets_mod.format_widget_line(nb_path, "sl_1", 120)
  assert_true((wide_info.track_end_vcol - wide_info.track_start_vcol + 1) > 28,
    "wide window must widen slider track beyond 28 cells")
  render_mod.patch_widget_lines(pbuf, st, "sl_1")

  -- Case A incremental diff (same line count: change 1 stream line)
  parsed_nb.cells[3].outputs[2].text = "line B\n"
  render_mod.render_buffer(pbuf, st, { max_width = 72 }, -1, 1.0)
  assert_eq(vim.api.nvim_buf_line_count(pbuf), orig_line_count)
  local all_lines_a = vim.api.nvim_buf_get_lines(pbuf, 0, -1, false)
  assert_true(table.concat(all_lines_a, "\n"):find("line B", 1, true) ~= nil)

  -- Case B incremental diff (growing then shrinking middle while preserving suffix border extmarks)
  parsed_nb.cells[2].outputs[2] = { output_type = "stream", name = "stdout", text = "extra1\nextra2\nextra3\n" }
  render_mod.render_buffer(pbuf, st, { max_width = 72 }, -1, 1.0)
  assert_eq(vim.api.nvim_buf_line_count(pbuf), orig_line_count + 3)
  local all_lines_b = vim.api.nvim_buf_get_lines(pbuf, 0, -1, false)
  assert_true(all_lines_b[#all_lines_b]:find("line B", 1, true) ~= nil, "Suffix stream line preserved on grow")
  local ns_render = vim.api.nvim_create_namespace("pyo_rendered")
  local tail_marks = vim.api.nvim_buf_get_extmarks(pbuf, ns_render, { #all_lines_b - 1, 0 }, { #all_lines_b - 1, -1 }, {})
  assert_true(#tail_marks >= 1, "Suffix extmarks must remain aligned after middle insertion")

  parsed_nb.cells[2].outputs[2] = nil
  render_mod.render_buffer(pbuf, st, { max_width = 72 }, -1, 1.0)
  assert_eq(vim.api.nvim_buf_line_count(pbuf), orig_line_count)

  widgets_mod.clear_notebook(nb_path)
  vim.api.nvim_buf_delete(pbuf, { force = true })
  render_mod.clear_render_caches()

  -- 2) graphics.capture_ids + touch_id + is_id_alive
  graphics_mod.setup({ graphics = "kitty", tmux_auto_passthrough = false })
  graphics_mod._set_test_transport(function() return true end)
  local gbuf = vim.api.nvim_create_buf(false, true)
  graphics_mod.begin_render(gbuf)
  local dummy_png_b64 = vim.base64.encode("\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\0\4\0\0\0\4\8\6\0\0\0\169\241\158\126")
  local cap_ids = graphics_mod.capture_ids(gbuf, function()
    graphics_mod.transmit_png_exact(gbuf, dummy_png_b64, 4, 2, "0123456789abcdef")
  end)
  graphics_mod.end_render(gbuf)
  assert_eq(#cap_ids, 1, "capture_ids must capture transmitted image ID")
  assert_true(graphics_mod.is_id_alive(cap_ids[1]), "captured ID must be alive")
  graphics_mod.clear_buffer(gbuf)
  assert_true(not graphics_mod.is_id_alive(cap_ids[1]), "cleared ID must no longer report alive")
  vim.api.nvim_buf_delete(gbuf, { force = true })

  -- 3) Persistent disk cache integration test via pyo_driver
  driver_mod.reset()
  driver_mod.setup({
    cache_dir = tmp_dir .. "/drv_cache_test",
    driver = { enabled = true, disk_cache = true },
  })
  local spec = {
    kind = "heading",
    level = 1,
    text = "Disk Cache Test",
    max_cols = 40,
    fg = "#e6e6e6",
    accent = "#888888",
    font_family = "Computer Modern",
    line = 1,
  }
  spec.key = driver_mod.make_key(spec, 10, 20)
  local ready = false
  local ok_req = driver_mod.request_blocks({ spec }, 10, 20, function()
    ready = true
  end, { top_line = 1, bot_line = 20 })
  assert_true(ok_req, "driver request_blocks must start and dispatch")
  local got = vim.wait(8000, function() return ready end, 20)
  assert_true(got, "driver must return heading render within timeout")
  assert_true(driver_mod.get_cached(spec.key) ~= nil, "in-memory cache populated")

  -- Wipe memory cache without deleting disk cache -> get_cached must hit disk!
  driver_mod.clear_cache(false)
  local from_disk = driver_mod.get_cached(spec.key)
  assert_true(from_disk ~= nil and from_disk.ok and type(from_disk.png_b64) == "string", "get_cached must hit persistent disk cache after memory clear")

  -- Subsequent request_blocks for disk-cached key must return false (0 Python calls!)
  local re_req = driver_mod.request_blocks({ spec }, 10, 20, function() end)
  assert_true(not re_req, "disk-cached key must not re-dispatch to Python driver")

  driver_mod.clear_disk_cache()
  driver_mod.clear_cache(false)
  assert_true(driver_mod.get_cached(spec.key) == nil, "clear_disk_cache must remove persisted entry")
end)();

-- ── Slimming regression guards (B6, B12, C8, D11) ────────────────────────────────────────────────
(function()
  local lsp_mod = require("pyo.lsp")
  local render_mod = require("pyo.render")
  local widgets_mod = require("pyo.widgets")

  -- B6: Escaped/adjacent $$ must advance without hanging markdown or plaintext highlighters
  local md_out = {
    lines = {},
    hl_ops = {},
    link_lines = {},
    link_spans = {},
    anchors = {},
    width = 72,
    use_driver_headings = false,
    use_driver_math = false,
    use_driver_inline_math = false,
    use_driver_images = false,
    math_counter = { count = 0 },
  }
  markdown.render({ "$$\\$$ $$", "$$\\$$$" }, md_out)
  assert_true(#md_out.lines >= 1, "B6 markdown.render with escaped $$ must terminate and emit lines")

  local hl_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(hl_buf, 0, -1, false, { "# %% [markdown]", "$$\\$$ $$", "$$\\$$$" })
  render_mod.highlight_plaintext(hl_buf)
  vim.api.nvim_buf_delete(hl_buf, { force = true })

  -- C8: Second triple-quote delimiter after closing triple-quote in markdown cell stays content
  local md_triple_pt = {
    "# %% [markdown]",
    '"""',
    "intro",
    '"""',
    '"""',
    "after",
    "# %% [1]",
    "val = 42",
  }
  local lsp_py, lsp_mask = lsp_mod.plaintext_to_python(md_triple_pt)
  assert_eq(#lsp_py, #md_triple_pt, "C8 plaintext_to_python line count mismatch")
  assert_eq(lsp_mask[5], false, "C8 second triple-quote in markdown stays non-code")
  assert_eq(lsp_mask[6], false, "C8 line after second triple-quote stays non-code")
  assert_eq(lsp_mask[8], true, "C8 following code cell must not be swallowed by second triple-quote")
  assert_eq(lsp_py[8], "val = 42", "C8 code cell body emitted verbatim")
  local parsed_md = assert(notebook.parse_ipynb(""))
  notebook.from_plaintext(parsed_md, md_triple_pt)
  assert_true(#parsed_md.cells == 2, "C8 from_plaintext must preserve both markdown and code cells")
  assert_true(parsed_md.cells[1].source:find('"""', 1, true) ~= nil, "C8 second triple-quote preserved in markdown cell")

  -- B12: DAG VBox sharing the same child slider comm_id twice must render both occurrences
  local dag_nb = tmp_dir .. "/dag_widget.ipynb"
  widgets_mod.handle_comm_open(dag_nb, "sl_shared", "jupyter.widget", {
    _model_name = "IntSliderModel",
    value = 3,
    min = 0,
    max = 10,
    description = "shared",
  })
  widgets_mod.handle_comm_open(dag_nb, "vbox_dag", "jupyter.widget", {
    _model_name = "VBoxModel",
    children = { "IPY_MODEL_sl_shared", "IPY_MODEL_sl_shared" },
  })
  local dag_summary = widgets_mod.summarize(dag_nb, "vbox_dag")
  assert_eq(dag_summary, "IntSlider(shared=3), IntSlider(shared=3)",
    "B12 DAG shared child widget must appear twice")
  widgets_mod.clear_notebook(dag_nb)

  -- D11: Batched :checkhealth pyo runs cleanly and invokes vim.health reporting
  local orig_health = vim.health
  local health_calls = 0
  vim.health = setmetatable({}, {
    __index = function(_, k)
      return function(...)
        health_calls = health_calls + 1
        if orig_health and type(orig_health[k]) == "function" then
          return orig_health[k](...)
        end
      end
    end,
  })
  local ok_hc, err_hc = pcall(require("pyo.health").check)
  vim.health = orig_health
  assert_true(ok_hc, "D11 health.check() must not error: " .. tostring(err_hc))
  assert_true(health_calls >= 3, "D11 health.check() must report multiple checks")

  -- Phase 5 regressions: tilde expansion, atomic_write cleanup, rename cleanup, multi-backtick, multline, reflow guard
  local tilde_cd = require("pyo.server").cache_dir({ cache_dir = "~/pyo_tilde_test" })
  assert_eq(tilde_cd, vim.fn.expand("~/pyo_tilde_test"), "cache_dir must expand ~")
  assert_true(tilde_cd:sub(1, 1) ~= "~", "cache_dir must not begin with literal ~")

  local util_mod = require("pyo.util")
  local aw_dir = tmp_dir .. "/aw_dir"
  vim.fn.mkdir(aw_dir, "p")
  local blocking_file = aw_dir .. "/blocking_file"
  write_text(blocking_file, "x")
  local ok_aw_missing, err_aw_missing = util_mod.atomic_write(blocking_file .. "/file.txt", "abc")
  assert_eq(ok_aw_missing, false, "atomic_write under regular file parent must return false")
  assert_true(type(err_aw_missing) == "string", "atomic_write open failure must return error string")
  local aw_target_dir = aw_dir .. "/existing_sub"
  vim.fn.mkdir(aw_target_dir, "p")
  local ok_aw_ren, err_aw_ren = util_mod.atomic_write(aw_target_dir, "abc")
  assert_eq(ok_aw_ren, false, "atomic_write onto directory must fail rename and clean up tmp")
  assert_true(type(err_aw_ren) == "string", "atomic_write rename failure must return error string")
  assert_eq(#vim.fn.glob(aw_dir .. "/.tmp.*", false, true), 0, "atomic_write failure must leave zero tmp files")

  -- on_buf_rename .ipynb -> .md clears widget state & ipynb-only keymaps
  local ren_nb = tmp_dir .. "/ren_src.ipynb"
  write_text(ren_nb, '{"cells":[{"cell_type":"code","execution_count":1,"id":"r1","metadata":{},"outputs":[],"source":["1"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}\n')
  vim.cmd("edit " .. vim.fn.fnameescape(ren_nb))
  local ren_src_buf = vim.api.nvim_get_current_buf()
  buffer_mod.toggle_view(ren_src_buf)
  local ren_st = assert(buffer_mod.get_state(ren_src_buf))
  local ren_pbuf = ren_st.preview_buf
  ren_st.widget_lines = { [1] = { comm_id = "w_stale" } }
  assert_true(#vim.api.nvim_buf_get_keymap(ren_pbuf, "n") > 0, "preview buffer should have keymaps")
  local has_drag_before = false
  for _, km in ipairs(vim.api.nvim_buf_get_keymap(ren_pbuf, "n")) do
    if km.lhs == "<LeftDrag>" then
      has_drag_before = true
    end
  end
  assert_true(has_drag_before, "ipynb preview must attach <LeftDrag> slider keymap")
  local ren_md = tmp_dir .. "/ren_src.md"
  buffer_mod.on_buf_rename(ren_src_buf, ren_md)
  assert_true(next(ren_st.widget_lines or {}) == nil, "on_buf_rename .ipynb->.md must clear widget_lines")
  local has_drag_after = false
  for _, km in ipairs(vim.api.nvim_buf_get_keymap(ren_pbuf, "n")) do
    if km.lhs == "<LeftDrag>" then
      has_drag_after = true
    end
  end
  assert_true(not has_drag_after, "on_buf_rename .ipynb->.md must delete ipynb-only <LeftDrag> keymap")
  vim.api.nvim_buf_delete(ren_pbuf, { force = true })
  vim.api.nvim_buf_delete(ren_src_buf, { force = true })

  -- render.highlight_plaintext multi-backtick span ``a ` b`` stays single PyoMdCode span
  local bt_buf = vim.api.nvim_create_buf(false, true)
  local bt_line = "``a ` b``"
  vim.api.nvim_buf_set_lines(bt_buf, 0, -1, false, { "# %% [markdown]", bt_line })
  render_mod.highlight_plaintext(bt_buf)
  local bt_ns = vim.api.nvim_get_namespaces()["pyo_plaintext_hl"]
  local bt_marks = vim.api.nvim_buf_get_extmarks(bt_buf, bt_ns, { 1, 0 }, { 1, -1 }, { details = true })
  local found_full_bt = false
  for _, m in ipairs(bt_marks) do
    if m[4].hl_group == "PyoMdCode" and m[3] == 0 and m[4].end_col == #bt_line then
      found_full_bt = true
    end
  end
  assert_true(found_full_bt, "highlight_plaintext must match multi-backtick code span across inner single backtick")
  vim.api.nvim_buf_delete(bt_buf, { force = true })

  -- \begin{multline} must be recognized as standalone display math block
  local mult_ctx = {
    lines = {}, hl_ops = {}, link_lines = {}, link_spans = {}, anchors = {},
    width = 72, use_driver_headings = false, use_driver_math = false,
    use_driver_inline_math = false, use_driver_images = false,
    math_counter = { count = 0 },
  }
  markdown.render({ "\\begin{multline}", "a + b \\\\", "+ c", "\\end{multline}" }, mult_ctx)
  assert_eq(mult_ctx.math_counter.count, 1, "multline environment must increment math_counter")

  -- buffer.reflow_visible() skips graphics.refresh_cell_size() when no preview buffers are visible
  local orig_refresh_cs = graphics.refresh_cell_size
  local refresh_calls = 0
  graphics.refresh_cell_size = function(...)
    refresh_calls = refresh_calls + 1
    return orig_refresh_cs(...)
  end
  buffer_mod.reflow_visible()
  graphics.refresh_cell_size = orig_refresh_cs
  assert_eq(refresh_calls, 0, "reflow_visible must not probe cell size when no preview windows exist")

  -- dirty_on_execute option: default false keeps buffer clean while :w still saves outputs; true marks buffer modified on cell execution
  assert_eq(pyo.config.dirty_on_execute, false, "dirty_on_execute must default to false")
  local doe_nb = tmp_dir .. "/dirty_on_exec.ipynb"
  write_text(doe_nb, '{"cells":[{"cell_type":"code","execution_count":null,"id":"d1","metadata":{},"outputs":[],"source":["print(123)"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}\n')
  vim.cmd("edit " .. vim.fn.fnameescape(doe_nb))
  local doe_buf = vim.api.nvim_get_current_buf()
  local doe_st = assert(buffer_mod.get_state(doe_buf))
  assert_eq(vim.bo[doe_buf].modified, false, "freshly opened .ipynb must start unmodified")

  buffer_mod.on_server_event({
    event = "cell_output",
    notebook = doe_st.filepath,
    cell_num = 1,
    output = { output_type = "stream", name = "stdout", text = "first-run\n" },
  })
  buffer_mod.on_server_event({
    event = "cell_status",
    notebook = doe_st.filepath,
    cell_num = 1,
    status = "ok",
    execution_count = 1,
    elapsed_ms = 5,
  })
  assert_eq(vim.bo[doe_buf].modified, false, "default dirty_on_execute=false must keep .ipynb buffer unmodified after execution")
  local outs = doe_st.nb.cells[1].outputs
  assert_true(#outs >= 1 and outs[#outs].text == "first-run\n", "dirty_on_execute=false must still record cell outputs in memory")
  vim.cmd("write")
  local rf = assert(io.open(doe_nb, "rb"))
  local raw_disk = rf:read("*a")
  rf:close()
  local disk_nb = assert(notebook.parse_ipynb(raw_disk))
  assert_eq(disk_nb.cells[1].execution_count, 1, "explicit :write must persist new execution_count when dirty_on_execute=false")
  local saved_outs = disk_nb.cells[1].outputs
  assert_true(#saved_outs >= 1 and saved_outs[#saved_outs].text == "first-run\n", "explicit :write must persist latest outputs on disk")

  pyo.setup({ graphics = "off", dirty_on_execute = true })
  vim.bo[doe_buf].modified = false
  buffer_mod.on_server_event({
    event = "cell_output",
    notebook = doe_st.filepath,
    cell_num = 1,
    output = { output_type = "stream", name = "stdout", text = "second-run\n" },
  })
  buffer_mod.on_server_event({
    event = "cell_status",
    notebook = doe_st.filepath,
    cell_num = 1,
    status = "ok",
    execution_count = 2,
    elapsed_ms = 6,
  })
  assert_eq(vim.bo[doe_buf].modified, true, "dirty_on_execute=true must mark .ipynb buffer modified after execution")
  pyo.setup({ graphics = "off" })
  vim.api.nvim_buf_delete(doe_buf, { force = true })
end)()

driver.stop()
vim.fn.delete(tmp_dir, "rf")
print("ALL_PYO_NVIM_HEADLESS_TESTS_OK")
