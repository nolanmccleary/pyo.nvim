-- View-only rendered mode for .ipynb notebooks and standalone .md files,
-- plus compact plaintext virtual-line stubs for .ipynb cells.

local driver = require("pyo.driver")
local fonts = require("pyo.fonts")
local graphics = require("pyo.graphics")
local markdown = require("pyo.markdown")
local widgets = require("pyo.widgets")

local M = {}

local NS_STUBS = vim.api.nvim_create_namespace("pyo_plaintext_stubs")
local NS_RENDER = vim.api.nvim_create_namespace("pyo_rendered")

function M.setup_highlights()
  local function set_default(name, opts)
    opts.default = true
    vim.api.nvim_set_hl(0, name, opts)
  end

  set_default("PyoBoxBorder", { link = "Comment" })
  set_default("PyoCellHeader", { link = "Title" })
  set_default("PyoCellNum", { link = "Number" })
  set_default("PyoStatusRunning", { link = "DiagnosticWarn" })
  set_default("PyoStatusOk", { link = "DiagnosticOk" })
  set_default("PyoStatusError", { link = "DiagnosticError" })
  set_default("PyoOutputBorder", { link = "LineNr" })
  set_default("PyoOutputText", { link = "Normal" })
  set_default("PyoOutputError", { link = "DiagnosticError" })
  set_default("PyoStub", { link = "Comment" })
  set_default("PyoWrapMarker", { link = "NonText" })

  set_default("PyoMdH1", { link = "Title" })
  set_default("PyoMdH1Rule", { link = "Title" })
  set_default("PyoMdH2", { link = "Statement" })
  set_default("PyoMdH2Rule", { link = "Comment" })
  set_default("PyoMdH3", { link = "Type" })
  set_default("PyoMdH4", { link = "Identifier" })
  set_default("PyoMdCode", { link = "String" })
  set_default("PyoMdMath", { link = "Special" })
  set_default("PyoMdBold", { bold = true })
  set_default("PyoMdItalic", { italic = true })
  set_default("PyoMdBoldItalic", { bold = true, italic = true })
  set_default("PyoMdStrike", { strikethrough = true })
  set_default("PyoMdLink", { link = "Underlined" })
  local ok_ul, ul_hl = pcall(vim.api.nvim_get_hl, 0, { name = "Underlined", link = false })
  local link_bold_opts = { bold = true, underline = true }
  if ok_ul and type(ul_hl) == "table" then
    if ul_hl.fg then link_bold_opts.fg = ul_hl.fg end
    if ul_hl.ctermfg then link_bold_opts.ctermfg = ul_hl.ctermfg end
  end
  set_default("PyoMdLinkBold", link_bold_opts)
  set_default("PyoMdQuote", { link = "Comment" })
  set_default("PyoMdRule", { link = "NonText" })
  set_default("PyoMdTableBorder", { link = "Comment" })
  set_default("PyoMdTableHeader", { bold = true })
  set_default("PyoMdTaskDone", { link = "DiagnosticOk" })
  set_default("PyoMdTaskTodo", { link = "DiagnosticWarn" })

  set_default("PyoWidgetLabel", { link = "Identifier" })
  set_default("PyoWidgetFill", { link = "Function" })
  set_default("PyoWidgetThumb", { link = "DiagnosticWarn" })
  set_default("PyoWidgetTrack", { link = "Comment" })
  set_default("PyoWidgetValue", { link = "Number" })
end

local function strip_ansi(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("\027%[[0-9;]*[A-Za-z]", ""))
end

local function text_from_field(val)
  if type(val) == "string" then
    return val
  elseif type(val) == "table" then
    return table.concat(val, "")
  end
  return ""
end

local function sanitize_line(s)
  return strip_ansi(s):gsub("\r", "")
end

--- Attach compact virtual-line output/figure/widget stubs under code cells in plaintext mode.
function M.render_plaintext_stubs(bufnr, state)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  vim.api.nvim_buf_clear_namespace(bufnr, NS_STUBS, 0, -1)

  local nb = state.nb
  local ranges = state.plaintext_ranges or state.cell_ranges or {}
  local line_count = vim.api.nvim_buf_line_count(bufnr)

  for idx, cell in ipairs(nb.cells) do
    local range = ranges[idx]
    if cell.cell_type == "code" and range then
      local anchor = math.min(math.max(range.end_line, 1), line_count) - 1
      local vlines = {}

      if cell.status == "running" then
        table.insert(vlines, { { "  ▸ ⠋ running...", "PyoStatusRunning" } })
      elseif cell.status == "error" and #(cell.outputs or {}) == 0 then
        table.insert(vlines, { { "  ▸ ✗ error", "PyoStatusError" } })
      end

      for _, out in ipairs(cell.outputs or {}) do
        local ot = out.output_type
        if ot == "stream" then
          local txt = sanitize_line(text_from_field(out.text)):gsub("\n+$", "")
          local lines = txt == "" and {} or vim.split(txt, "\n", { plain = true })
          if #lines > 0 then
            local preview = vim.fn.strcharpart(lines[1], 0, 60)
            local suffix = (#lines > 1) and string.format(" (+%d lines)", #lines - 1) or ""
            table.insert(vlines, { { string.format("  ▸ [%s] %s%s", out.name or "out", preview, suffix), "PyoStub" } })
          end
        elseif ot == "error" then
          table.insert(vlines, {
            { string.format("  ▸ [error] %s: %s", out.ename or "Error", out.evalue or ""), "PyoOutputError" },
          })
        elseif ot == "display_data" or ot == "execute_result" then
          local data = type(out.data) == "table" and out.data or {}
          local wview = data["application/vnd.jupyter.widget-view+json"]
          if type(wview) == "table" and type(wview.model_id) == "string" then
            local summary = widgets.summarize(state.filepath, wview.model_id)
            if summary == "" then
              summary = "widget"
            end
            table.insert(vlines, { { "  ▸ [widget] " .. summary, "PyoWidgetLabel" } })
          elseif type(data["image/png"]) == "string" or type(data["image/png"]) == "table" then
            local w, h = graphics.png_dimensions(text_from_field(data["image/png"]))
            local dims = (w and h) and string.format(" %dx%d", w, h) or ""
            table.insert(vlines, { { "  ▸ [figure] image/png" .. dims, "PyoStub" } })
          elseif type(data["text/plain"]) == "string" or type(data["text/plain"]) == "table" then
            local txt = sanitize_line(text_from_field(data["text/plain"])):gsub("\n+$", "")
            local first = vim.fn.strcharpart(txt:match("^[^\n]*") or "", 0, 60)
            local nlines = select(2, txt:gsub("\n", "")) + 1
            local suffix = (nlines > 1) and string.format(" (%d lines)", nlines) or ""
            table.insert(vlines, { { "  ▸ [result] " .. first .. suffix, "PyoStub" } })
          end
        end
      end

      if #vlines > 0 then
        vim.api.nvim_buf_set_extmark(bufnr, NS_STUBS, anchor, 0, {
          virt_lines = vlines,
        })
      end
    end
  end
end

local function apply_rendered_lines(bufnr, lines, hl_ops)
  vim.bo[bufnr].modifiable = true
  vim.bo[bufnr].readonly = false
  vim.api.nvim_buf_clear_namespace(bufnr, NS_STUBS, 0, -1)
  vim.api.nvim_buf_clear_namespace(bufnr, NS_RENDER, 0, -1)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)

  for _, op in ipairs(hl_ops) do
    pcall(vim.api.nvim_buf_set_extmark, bufnr, NS_RENDER, op.line, op.col, {
      end_col = op.end_col,
      hl_group = op.hl,
      priority = op.priority or 200,
    })
  end

  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true
end

local function wrap_plain_line(s, max_w)
  if vim.fn.strdisplaywidth(s) <= max_w then
    return { s }
  end
  local out = {}
  local cur = s
  while vim.fn.strdisplaywidth(cur) > max_w do
    local cut = math.max(1, max_w)
    -- Clamp cleanly on ASCII/UTF-8 char boundary via strcharpart
    local nchars = vim.fn.strchars(cur)
    local lo, hi = 1, nchars
    while lo < hi do
      local mid = math.floor((lo + hi + 1) / 2)
      local sub = vim.fn.strcharpart(cur, 0, mid)
      if vim.fn.strdisplaywidth(sub) <= max_w then
        lo = mid
      else
        hi = mid - 1
      end
    end
    cut = math.max(1, lo)
    local seg = vim.fn.strcharpart(cur, 0, cut)
    table.insert(out, seg)
    cur = vim.fn.strcharpart(cur, cut)
  end
  if cur ~= "" then
    table.insert(out, cur)
  end
  return out
end

--- Resolve active foreground hex color for a highlight group (theme-portable).
---@param hl_name string
---@param fallback_hex? string
---@return string
function M.resolve_hl_hex(hl_name, fallback_hex)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = hl_name, link = false })
  if ok and type(hl) == "table" and type(hl.fg) == "number" then
    return string.format("#%06x", hl.fg)
  end
  if hl_name ~= "Normal" then
    local ok_n, norm = pcall(vim.api.nvim_get_hl, 0, { name = "Normal", link = false })
    if ok_n and type(norm) == "table" and type(norm.fg) == "number" then
      return string.format("#%06x", norm.fg)
    end
  end
  if fallback_hex then
    return fallback_hex
  end
  return (vim.o.background == "light") and "#222222" or "#e6e6e6"
end

local function build_driver_ctx(opts, state, latex_default_scale)
  local cs = graphics.get_cell_size()
  local default_fg = M.resolve_hl_hex("Normal")
  local active_font = fonts.get_active()
  local l_opts = (opts and opts.latex) or {}
  return {
    cell_w = cs.cell_w,
    cell_h = cs.cell_h,
    use_driver_headings = driver.should_use_headings(opts),
    use_driver_math = driver.should_use_math(opts),
    use_driver_inline_math = driver.should_use_inline_math(opts),
    use_driver_images = driver.should_use_images(opts),
    heading_fg = {
      [1] = M.resolve_hl_hex("PyoMdH1", default_fg),
      [2] = M.resolve_hl_hex("PyoMdH2", default_fg),
      [3] = M.resolve_hl_hex("PyoMdH3", default_fg),
    },
    heading_accent = {
      [1] = M.resolve_hl_hex("PyoMdH1Rule", default_fg),
      [2] = M.resolve_hl_hex("PyoMdH2Rule", default_fg),
      [3] = M.resolve_hl_hex("PyoBoxBorder", default_fg),
    },
    math_fg = default_fg,
    font_family = active_font.name,
    font_bold = active_font.bold,
    font_regular = active_font.regular,
    mathtext_fontset = active_font.mathtext_fontset or l_opts.mathtext_fontset or "cm",
    latex_base_factor = tonumber(l_opts.base_factor) or 1.46,
    latex_default_scale = latex_default_scale or tonumber(l_opts.default_scale) or 1.0,
    latex_overrides = (state and state.latex_sizes) or {},
    pending_driver_blocks = {},
  }
end

--- Render a standalone .md / .markdown preview buffer in view-only VS Code style.
---@param bufnr integer
---@param state table
---@param opts? table
---@param target_win? integer
---@param latex_default_scale? number
---@return table[]
function M.render_markdown_buffer(bufnr, state, opts, target_win, latex_default_scale)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return {}
  end
  opts = opts or {}

  local win = (target_win and vim.api.nvim_win_is_valid(target_win)) and target_win or vim.fn.bufwinid(bufnr)
  local width = markdown.compute_width(win, opts)
  local dctx = build_driver_ctx(opts, state, latex_default_scale)
  local math_counter = { count = 0 }

  graphics.begin_render(bufnr)

  local lines = {}
  local hl_ops = {}
  local link_lines = {}
  local link_spans = {}
  local anchors = {}

  markdown.render(state.raw_lines or {}, {
    bufnr = bufnr,
    base_dir = vim.fn.fnamemodify(state.filepath or "", ":p:h"),
    width = width,
    max_image_rows = opts.max_image_rows or 22,
    lines = lines,
    hl_ops = hl_ops,
    link_lines = link_lines,
    link_spans = link_spans,
    anchors = anchors,
    cell_w = dctx.cell_w,
    cell_h = dctx.cell_h,
    use_driver_headings = dctx.use_driver_headings,
    use_driver_math = dctx.use_driver_math,
    use_driver_inline_math = dctx.use_driver_inline_math,
    use_driver_images = dctx.use_driver_images,
    heading_fg = dctx.heading_fg,
    heading_accent = dctx.heading_accent,
    math_fg = dctx.math_fg,
    font_family = dctx.font_family,
    font_bold = dctx.font_bold,
    font_regular = dctx.font_regular,
    mathtext_fontset = dctx.mathtext_fontset,
    latex_base_factor = dctx.latex_base_factor,
    latex_default_scale = dctx.latex_default_scale,
    latex_overrides = dctx.latex_overrides,
    math_counter = math_counter,
    pending_driver_blocks = dctx.pending_driver_blocks,
  })

  if #lines == 0 then
    lines = { "(empty markdown file)" }
  end

  apply_rendered_lines(bufnr, lines, hl_ops)
  graphics.end_render(bufnr)
  state.link_lines = link_lines
  state.link_spans = link_spans
  state.anchors = anchors
  state.math_count = math_counter.count
  state.rendered_width = width
  state.rendered_cell_w = dctx.cell_w
  state.rendered_cell_h = dctx.cell_h
  return dctx.pending_driver_blocks
end

--- Render full view-only .ipynb notebook preview into bufnr.
---@param bufnr integer
---@param state table
---@param opts? table
---@param target_win? integer
---@param latex_default_scale? number
---@return table[]
function M.render_buffer(bufnr, state, opts, target_win, latex_default_scale)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return {}
  end
  opts = opts or {}

  local win = (target_win and vim.api.nvim_win_is_valid(target_win)) and target_win or vim.fn.bufwinid(bufnr)
  local box_width = markdown.compute_width(win, opts)
  local max_img_cols = math.max(16, box_width - 2)
  local max_img_rows = opts.max_image_rows or 22
  local base_dir = vim.fn.fnamemodify(state.filepath or "", ":p:h")
  local dctx = build_driver_ctx(opts, state, latex_default_scale)
  local math_counter = { count = 0 }

  graphics.begin_render(bufnr)

  local lines = {}
  local hl_ops = {}
  local cell_ranges = {}
  local widget_lines = {}
  local link_lines = {}
  local link_spans = {}
  local anchors = {}

  local function emit_prefixed_text(text, hl)
    local clean = sanitize_line(text)
    if clean:sub(-1) == "\n" then
      clean = clean:sub(1, -2)
    end
    local parts = (clean == "") and { "" } or vim.split(clean, "\n", { plain = true })
    local max_out_w = math.max(16, box_width - 2)
    for _, p in ipairs(parts) do
      for _, seg in ipairs(wrap_plain_line(p, max_out_w)) do
        local idx = #lines + 1
        local fl = "  " .. seg
        table.insert(lines, fl)
        if hl and #fl > 2 then
          table.insert(hl_ops, { line = idx - 1, col = 2, end_col = #fl, hl = hl, priority = 200 })
        end
      end
    end
  end

  local function emit_outputs(outputs)
    for _, out in ipairs(outputs or {}) do
      local ot = out.output_type
      if ot == "stream" then
        local hl = (out.name == "stderr") and "PyoOutputError" or "PyoOutputText"
        emit_prefixed_text(text_from_field(out.text), hl)
      elseif ot == "error" then
        local tb = out.traceback
        if type(tb) == "table" and #tb > 0 then
          emit_prefixed_text(table.concat(tb, "\n"), "PyoOutputError")
        else
          emit_prefixed_text(string.format("%s: %s", out.ename or "Error", out.evalue or ""), "PyoOutputError")
        end
      elseif ot == "display_data" or ot == "execute_result" then
        local data = type(out.data) == "table" and out.data or {}
        local wview = data["application/vnd.jupyter.widget-view+json"]
        if type(wview) == "table" and type(wview.model_id) == "string" then
          widgets.render_widget(state.filepath, wview.model_id, {
            lines = lines,
            hl_ops = hl_ops,
            widget_lines = widget_lines,
            max_width = box_width,
            render_outputs = emit_outputs,
          })
        elseif type(data["image/png"]) == "string" or type(data["image/png"]) == "table" then
          local img = graphics.transmit_png(bufnr, text_from_field(data["image/png"]), max_img_cols, max_img_rows)
          if img.supported then
            local plines = graphics.placeholder_lines(img)
            for _, pl in ipairs(plines) do
              local idx = #lines + 1
              local fl = "  " .. pl
              table.insert(lines, fl)
              table.insert(hl_ops, { line = idx - 1, col = 2, end_col = #fl, hl = img.hl, priority = 200 })
            end
          else
            local dims = (img.width and img.height) and string.format("%dx%d", img.width, img.height) or "png"
            local stub = string.format("  [figure: image/png %s]", dims)
            local idx = #lines + 1
            table.insert(lines, stub)
            table.insert(hl_ops, { line = idx - 1, col = 2, end_col = #stub, hl = "PyoStub", priority = 200 })
          end
        elseif type(data["text/plain"]) == "string" or type(data["text/plain"]) == "table" then
          emit_prefixed_text(text_from_field(data["text/plain"]), "PyoOutputText")
        end
      end
    end
  end

  local nb = state.nb
  for idx, cell in ipairs(nb.cells) do
    local start_line = #lines + 1

    if cell.cell_type == "code" then
      local exec_tag = (type(cell.execution_count) == "number")
        and string.format("In [%d]", cell.execution_count)
        or "In [ ]"
      local status_str = ""
      local status_hl = "PyoStub"
      if cell.status == "running" then
        status_str = " ⠋ running"
        status_hl = "PyoStatusRunning"
      elseif cell.status == "ok" then
        local ms = (type(cell.elapsed_ms) == "number") and string.format(" (%dms)", cell.elapsed_ms) or ""
        status_str = " ✓" .. ms
        status_hl = "PyoStatusOk"
      elseif cell.status == "error" then
        status_str = " ✗ error"
        status_hl = "PyoStatusError"
      end

      markdown.render_code_box(
        cell.source or "",
        "python",
        string.format("[%d] python", cell.code_num),
        exec_tag .. status_str,
        status_hl,
        box_width,
        { lines = lines, hl_ops = hl_ops }
      )

      if #(cell.outputs or {}) > 0 then
        emit_outputs(cell.outputs)
      end
    elseif cell.cell_type == "markdown" then
      local src = cell.source or ""
      if src:sub(-1) == "\n" then
        src = src:sub(1, -2)
      end
      local md_lines = (src == "") and {} or vim.split(src, "\n", { plain = true })
      markdown.render(md_lines, {
        bufnr = bufnr,
        base_dir = base_dir,
        width = box_width,
        max_image_rows = max_img_rows,
        lines = lines,
        hl_ops = hl_ops,
        link_lines = link_lines,
        link_spans = link_spans,
        anchors = anchors,
        cell_w = dctx.cell_w,
        cell_h = dctx.cell_h,
        use_driver_headings = dctx.use_driver_headings,
        use_driver_math = dctx.use_driver_math,
        use_driver_inline_math = dctx.use_driver_inline_math,
        use_driver_images = dctx.use_driver_images,
        heading_fg = dctx.heading_fg,
        heading_accent = dctx.heading_accent,
        math_fg = dctx.math_fg,
        font_family = dctx.font_family,
        font_bold = dctx.font_bold,
        font_regular = dctx.font_regular,
        mathtext_fontset = dctx.mathtext_fontset,
        latex_base_factor = dctx.latex_base_factor,
        latex_default_scale = dctx.latex_default_scale,
        latex_overrides = dctx.latex_overrides,
        math_counter = math_counter,
        pending_driver_blocks = dctx.pending_driver_blocks,
      })
    else
      markdown.render_code_box(
        cell.source or "",
        "text",
        "raw",
        nil,
        nil,
        box_width,
        { lines = lines, hl_ops = hl_ops }
      )
    end

    local end_line = #lines
    cell_ranges[idx] = {
      start_line = start_line,
      end_line = end_line,
      cell_idx = idx,
      code_num = cell.code_num,
    }

    if idx < #nb.cells then
      table.insert(lines, "")
    end
  end

  if #lines == 0 then
    lines = { "(empty notebook)" }
  end

  apply_rendered_lines(bufnr, lines, hl_ops)
  graphics.end_render(bufnr)
  state.preview_ranges = cell_ranges
  state.widget_lines = widget_lines
  state.link_lines = link_lines
  state.link_spans = link_spans
  state.anchors = anchors
  state.math_count = math_counter.count
  state.rendered_width = box_width
  state.rendered_cell_w = dctx.cell_w
  state.rendered_cell_h = dctx.cell_h
  return dctx.pending_driver_blocks
end

function M.clear_all(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  vim.api.nvim_buf_clear_namespace(bufnr, NS_STUBS, 0, -1)
  vim.api.nvim_buf_clear_namespace(bufnr, NS_RENDER, 0, -1)
end

return M
