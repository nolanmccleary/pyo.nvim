-- View-only rendered mode for .ipynb notebooks and standalone .md files,
-- plus compact plaintext virtual-line stubs for .ipynb cells.

local driver = require("pyo.driver")
local fonts = require("pyo.fonts")
local graphics = require("pyo.graphics")
local markdown = require("pyo.markdown")
local notebook = require("pyo.notebook")
local util = require("pyo.util")
local widgets = require("pyo.widgets")

local M = {}

local NS_STUBS = vim.api.nvim_create_namespace("pyo_plaintext_stubs")
local NS_RENDER = vim.api.nvim_create_namespace("pyo_rendered")
local NS_LINKS = vim.api.nvim_create_namespace("pyo_links")
local NS_PLAINTEXT_HL = vim.api.nvim_create_namespace("pyo_plaintext_hl")

local md_cell_cache = util.new_fifo_cache(256)
local b64_meta_cache = util.new_fifo_cache(64)

function M.clear_render_caches()
  md_cell_cache.clear()
  b64_meta_cache.clear()
  markdown.clear_caches()
end

local HL_LINKS = {
  PyoBoxBorder = "Comment",
  PyoCellHeader = "Title",
  PyoCellNum = "Number",
  PyoStatusRunning = "DiagnosticWarn",
  PyoStatusOk = "DiagnosticOk",
  PyoStatusError = "DiagnosticError",
  PyoOutputBorder = "LineNr",
  PyoOutputText = "Normal",
  PyoOutputError = "DiagnosticError",
  PyoStub = "Comment",
  PyoWrapMarker = "NonText",
  PyoMdH1 = "Title",
  PyoMdH1Rule = "Title",
  PyoMdH2 = "@markup.heading.2",
  PyoMdH2Rule = "Comment",
  PyoMdH3 = "@markup.heading.3",
  PyoMdH4 = "Identifier",
  PyoMdCode = "String",
  PyoMdMath = "Special",
  PyoMdText = "Normal",
  PyoMdMathDelim = "Delimiter",
  PyoMdMathCmd = "Keyword",
  PyoMdMathOp = "Operator",
  PyoMdLink = "Underlined",
  PyoMdQuote = "Comment",
  PyoMdRule = "NonText",
  PyoMdTableBorder = "Comment",
  PyoMdTaskDone = "DiagnosticOk",
  PyoMdTaskTodo = "DiagnosticWarn",
  PyoWidgetLabel = "Identifier",
  PyoWidgetFill = "Function",
  PyoWidgetThumb = "DiagnosticWarn",
  PyoWidgetTrack = "Comment",
  PyoWidgetValue = "Number",
}

local HL_ATTRS = {
  PyoMdBold = { bold = true },
  PyoMdItalic = { italic = true },
  PyoMdBoldItalic = { bold = true, italic = true },
  PyoMdStrike = { strikethrough = true },
  PyoMdTableHeader = { bold = true },
}

function M.setup_highlights()
  for name, target in pairs(HL_LINKS) do
    vim.api.nvim_set_hl(0, name, { link = target, default = true })
  end
  for name, opts in pairs(HL_ATTRS) do
    vim.api.nvim_set_hl(0, name, vim.tbl_extend("force", opts, { default = true }))
  end
  local ok_ul, ul_hl = pcall(vim.api.nvim_get_hl, 0, { name = "Underlined", link = false })
  local link_bold_opts = { bold = true, underline = true, default = true }
  if ok_ul and type(ul_hl) == "table" then
    link_bold_opts.fg = ul_hl.fg
    link_bold_opts.ctermfg = ul_hl.ctermfg
  end
  vim.api.nvim_set_hl(0, "PyoMdLinkBold", link_bold_opts)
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
  return strip_ansi(s):gsub("[%z\r]", "")
end

local function hl_span_pt(bufnr, lnum0, line_len, col, end_col, hl, prio)
  local c = math.max(0, col)
  local e = math.min(line_len, end_col)
  if c < e then
    vim.api.nvim_buf_set_extmark(bufnr, NS_PLAINTEXT_HL, lnum0, c, {
      end_col = e,
      hl_group = hl,
      priority = prio,
    })
  end
end

local function highlight_latex_segment(bufnr, lnum0, line, s0, e0)
  local n = #line
  hl_span_pt(bufnr, lnum0, n, s0, e0, "PyoMdMath", 185)
  local pos = s0 + 1
  while pos <= e0 do
    local next_env = line:match("^\\begin%{[A-Za-z0-9*]+%}()", pos)
      or line:match("^\\end%{[A-Za-z0-9*]+%}()", pos)
    if next_env and (next_env - 1) <= e0 then
      hl_span_pt(bufnr, lnum0, n, pos - 1, next_env - 1, "PyoMdMathDelim", 205)
      pos = next_env
    elseif pos + 1 <= e0 and line:sub(pos, pos + 1) == "\\\\" then
      hl_span_pt(bufnr, lnum0, n, pos - 1, pos + 1, "PyoMdMathOp", 195)
      pos = pos + 2
    else
      local cs, ce = line:find("^\\[A-Za-z]+", pos)
      if cs and ce <= e0 then
        hl_span_pt(bufnr, lnum0, n, cs - 1, ce, "PyoMdMathCmd", 200)
        pos = ce + 1
      elseif line:sub(pos, pos):match("[{}_&^]") then
        hl_span_pt(bufnr, lnum0, n, pos - 1, pos, "PyoMdMathOp", 195)
        pos = pos + 1
      else
        pos = pos + 1
      end
    end
  end
end

local function highlight_md_inline_line(bufnr, lnum0, line)
  local n = #line
  hl_span_pt(bufnr, lnum0, n, 0, n, "PyoMdText", 150)

  local hashes = line:match("^%s*(#+)%s+")
  if hashes then
    hl_span_pt(bufnr, lnum0, n, 0, n, "PyoMdH" .. math.min(4, #hashes), 175)
  elseif line:match("^%s*>") then
    hl_span_pt(bufnr, lnum0, n, 0, n, "PyoMdQuote", 170)
  end

  local pos = 1
  while pos <= n do
    local ch = line:sub(pos, pos)
    if ch == "\\" then
      pos = pos + 2
    elseif ch == "`" then
      local bt = line:match("^(`+)", pos)
      local bt_len = #bt
      local close_s, close_e = markdown._find_backtick_close(line, pos + bt_len, bt_len)
      if close_s then
        hl_span_pt(bufnr, lnum0, n, pos - 1, close_e, "PyoMdCode", 180)
        pos = close_e + 1
      else
        pos = pos + bt_len
      end
    elseif line:sub(pos, pos + 1) == "$$" and not markdown._is_escaped_at(line, pos) then
      local close_s, close_e = markdown._find_unescaped_dd(line, pos + 2)
      if close_s then
        hl_span_pt(bufnr, lnum0, n, pos - 1, pos + 1, "PyoMdMathDelim", 205)
        if close_s > pos + 2 then
          highlight_latex_segment(bufnr, lnum0, line, pos + 1, close_s - 1)
        end
        hl_span_pt(bufnr, lnum0, n, close_s - 1, close_e, "PyoMdMathDelim", 205)
        pos = close_e + 1
      else
        pos = pos + 2
      end
    elseif ch == "$" and not markdown._is_escaped_at(line, pos) then
      local close_s, sp = nil, pos + 1
      while sp <= n do
        local s1 = line:find("$", sp, true)
        if not s1 then
          break
        end
        if not markdown._is_escaped_at(line, s1) then
          if line:sub(s1 + 1, s1 + 1) ~= "$" then
            close_s = s1
          end
          break
        end
        sp = s1 + 1
      end
      if close_s and not markdown._is_currency_inline(line:sub(pos + 1, close_s - 1), true) then
        hl_span_pt(bufnr, lnum0, n, pos - 1, pos, "PyoMdMathDelim", 205)
        highlight_latex_segment(bufnr, lnum0, line, pos, close_s - 1)
        hl_span_pt(bufnr, lnum0, n, close_s - 1, close_s, "PyoMdMathDelim", 205)
        pos = close_s + 1
      else
        pos = pos + 1
      end
    elseif line:sub(pos, pos + 1) == "**" then
      local bs_end = line:find("**", pos + 2, true)
      if bs_end and bs_end > pos + 2 then
        hl_span_pt(bufnr, lnum0, n, pos - 1, bs_end + 1, "PyoMdBold", 170)
        pos = bs_end + 2
      else
        pos = pos + 2
      end
    elseif ch == "[" then
      local close_br = line:find("]", pos + 1, true)
      if close_br and line:sub(close_br + 1, close_br + 1) == "(" then
        local depth_p, p_idx = 1, close_br + 2
        while p_idx <= n and depth_p > 0 do
          local pc = line:sub(p_idx, p_idx)
          if pc == "\\" then
            p_idx = p_idx + 1
          elseif pc == "(" then
            depth_p = depth_p + 1
          elseif pc == ")" then
            depth_p = depth_p - 1
            if depth_p == 0 then
              break
            end
          end
          p_idx = p_idx + 1
        end
        if depth_p == 0 then
          hl_span_pt(bufnr, lnum0, n, pos - 1, p_idx, "PyoMdLink", 175)
          pos = p_idx + 1
        else
          pos = pos + 1
        end
      else
        pos = pos + 1
      end
    else
      pos = pos + 1
    end
  end
end

--- Apply portable Markdown & LaTeX extmark highlights to plaintext .ipynb buffers
--- (overrides Python @string inside markdown cells cleanly without touching code cells).
---@param bufnr integer
function M.highlight_plaintext(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  vim.api.nvim_buf_clear_namespace(bufnr, NS_PLAINTEXT_HL, 0, -1)

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local scanner = notebook.new_line_scanner()
  local active_fence, in_dd_math, math_env_name, math_env_depth = nil, false, nil, 0

  for i, raw in ipairs(lines) do
    local line = tostring(raw or "")
    local lnum0, n = i - 1, #line
    local ctype = scanner.header_or_triple(line)

    if ctype then
      if ctype == "code" then
        hl_span_pt(bufnr, lnum0, n, 0, 4, "PyoCellHeader", 180)
        local ns, ne = line:find("%[%d+%]", 5)
        if ns then
          hl_span_pt(bufnr, lnum0, n, ns - 1, ne, "PyoCellNum", 185)
        end
      else
        hl_span_pt(bufnr, lnum0, n, 0, n, "PyoStub", 180)
      end
      active_fence, in_dd_math, math_env_name, math_env_depth = nil, false, nil, 0
    elseif scanner.cell_type ~= "code" then
      local is_triple_delim = (not active_fence) and scanner.step_md(line) or false
      if is_triple_delim then
        hl_span_pt(bufnr, lnum0, n, 0, n, "PyoStub", 180)
      elseif active_fence then
        hl_span_pt(bufnr, lnum0, n, 0, n, "PyoMdCode", 180)
        if markdown._is_fence_close(line, active_fence) then
          active_fence = nil
        end
      elseif in_dd_math then
        hl_span_pt(bufnr, lnum0, n, 0, n, "PyoMdText", 150)
        local close_s, close_e = markdown._find_unescaped_dd(line, 1)
        if close_s then
          if close_s > 1 then
            highlight_latex_segment(bufnr, lnum0, line, 0, close_s - 1)
          end
          hl_span_pt(bufnr, lnum0, n, close_s - 1, close_e, "PyoMdMathDelim", 205)
          in_dd_math = false
        else
          highlight_latex_segment(bufnr, lnum0, line, 0, n)
        end
      elseif math_env_name then
        hl_span_pt(bufnr, lnum0, n, 0, n, "PyoMdText", 150)
        highlight_latex_segment(bufnr, lnum0, line, 0, n)
        math_env_depth = math_env_depth + markdown._count_env_delta(line, math_env_name)
        if math_env_depth <= 0 then
          math_env_name, math_env_depth = nil, 0
        end
      else
        local fence = markdown._match_fence_open(line)
        local dd_s, dd_e = line:find("^%s*%$%$")
        local has_close_dd = dd_s ~= nil and markdown._find_unescaped_dd(line, dd_e + 1) ~= nil
        local env = line:match("^%s*\\begin%{([A-Za-z0-9*]+)%}")

        if fence then
          hl_span_pt(bufnr, lnum0, n, 0, n, "PyoMdCode", 180)
          active_fence = fence
        elseif dd_s and not has_close_dd then
          hl_span_pt(bufnr, lnum0, n, 0, n, "PyoMdText", 150)
          hl_span_pt(bufnr, lnum0, n, dd_e - 2, dd_e, "PyoMdMathDelim", 205)
          if dd_e < n then
            highlight_latex_segment(bufnr, lnum0, line, dd_e, n)
          end
          in_dd_math = true
        elseif env and markdown._LATEX_ENV_SET[env] then
          hl_span_pt(bufnr, lnum0, n, 0, n, "PyoMdText", 150)
          highlight_latex_segment(bufnr, lnum0, line, 0, n)
          local depth = markdown._count_env_delta(line, env)
          if depth > 0 then
            math_env_name, math_env_depth = env, depth
          end
        else
          highlight_md_inline_line(bufnr, lnum0, line)
        end
      end
    else
      scanner.step_py(line)
    end
  end
end

local NON_PNG_IMAGE_MIMES = { "image/jpeg", "image/webp", "image/gif" }

M._OUTPUT_MIMES = {
  "application/vnd.jupyter.widget-view+json",
  "image/png",
  "image/jpeg",
  "image/webp",
  "image/gif",
  "text/html",
  "text/plain",
}

local function first_non_png_mime(data)
  for _, mime in ipairs(NON_PNG_IMAGE_MIMES) do
    if type(data[mime]) == "string" or type(data[mime]) == "table" then
      return mime
    end
  end
  return nil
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
      elseif cell.status == "queued" then
        table.insert(vlines, { { "  ▸ ⋯ queued", "PyoStub" } })
      elseif cell.status == "error" and #(cell.outputs or {}) == 0 then
        table.insert(vlines, { { "  ▸ ✗ error", "PyoStatusError" } })
      end

      local function stub_first_line(raw_txt, max_chars)
        local txt = sanitize_line(raw_txt):gsub("\n+$", "")
        local s_lines = (txt == "") and {} or vim.split(txt, "\n", { plain = true })
        if #s_lines == 0 then
          return "", 0
        end
        return vim.fn.strcharpart(s_lines[1], 0, max_chars), (#s_lines - 1)
      end

      local function emit_plain_stub(data)
        if type(data["text/plain"]) == "string" or type(data["text/plain"]) == "table" then
          local first, extra = stub_first_line(text_from_field(data["text/plain"]), 60)
          local suffix = (extra > 0) and string.format(" (%d lines)", extra + 1) or ""
          table.insert(vlines, { { "  ▸ [result] " .. first .. suffix, "PyoStub" } })
        end
      end

      for _, out in ipairs(cell.outputs or {}) do
        local ot = out.output_type
        if ot == "stream" then
          local preview, extra = stub_first_line(text_from_field(out.text), 60)
          if preview ~= "" or extra > 0 then
            local suffix = (extra > 0) and string.format(" (+%d lines)", extra) or ""
            table.insert(vlines, { { string.format("  ▸ [%s] %s%s", out.name or "out", preview, suffix), "PyoStub" } })
          end
        elseif ot == "error" then
          local ename = sanitize_line(tostring(out.ename or "Error")):gsub("\n+", " ")
          local evalue, extra = stub_first_line(tostring(out.evalue or ""), 60)
          local suffix = (extra > 0) and string.format(" (+%d lines)", extra) or ""
          table.insert(vlines, {
            { string.format("  ▸ [error] %s: %s%s", ename, evalue, suffix), "PyoOutputError" },
          })
        elseif ot == "display_data" or ot == "execute_result" then
          local data = type(out.data) == "table" and out.data or {}
          local wview = data["application/vnd.jupyter.widget-view+json"]
          if type(wview) == "table" and type(wview.model_id) == "string" then
            local summary = sanitize_line(widgets.summarize(state.filepath, wview.model_id)):gsub("\n+", " ")
            if summary == "" then
              summary = "widget"
            end
            table.insert(vlines, { { "  ▸ [widget] " .. summary, "PyoWidgetLabel" } })
          elseif type(data["image/png"]) == "string" or type(data["image/png"]) == "table" then
            local w, h = graphics.png_dimensions(text_from_field(data["image/png"]))
            local dims = (w and h) and string.format(" %dx%d", w, h) or ""
            table.insert(vlines, { { "  ▸ [figure] image/png" .. dims, "PyoStub" } })
          else
            local img_mime = first_non_png_mime(data)
            if img_mime then
              table.insert(vlines, { { "  ▸ [figure] " .. img_mime, "PyoStub" } })
            elseif type(data["text/html"]) == "string" or type(data["text/html"]) == "table" then
              local raw_html = text_from_field(data["text/html"])
              local hctx = { lines = {}, hl_ops = {} }
              markdown.render_html(raw_html, 60, hctx)
              if #hctx.lines > 0 then
                local first = ""
                for _, hl in ipairs(hctx.lines) do
                  if not hl:match("^[┌┐├┼└┴┬─]+$") then
                    first = vim.trim((hl:gsub("│", " "):gsub("%s+", " ")))
                    if first ~= "" then break end
                  end
                end
                local kind_tag = raw_html:lower():find("<table", 1, true) and "html table" or "html"
                local preview = (first ~= "") and vim.fn.strcharpart(first, 0, 56) or string.format("%d lines", #hctx.lines)
                table.insert(vlines, { { string.format("  ▸ [%s] %s", kind_tag, preview), "PyoStub" } })
              else
                emit_plain_stub(data)
              end
            else
              emit_plain_stub(data)
            end
          end
        end
      end

      if #vlines > 0 then
        pcall(vim.api.nvim_buf_set_extmark, bufnr, NS_STUBS, anchor, 0, {
          virt_lines = vlines,
        })
      end
    end
  end
  M.highlight_plaintext(bufnr)
end

local function group_hl_by_line(hl_ops)
  local by_line = {}
  for _, op in ipairs(hl_ops or {}) do
    local l0 = op.line
    if type(l0) == "number" and l0 >= 0 then
      local list = by_line[l0]
      if not list then
        list = {}
        by_line[l0] = list
      end
      table.insert(list, op)
    end
  end
  return by_line
end

local function hl_list_equal(a, b)
  if a == b then
    return true
  end
  local na = a and #a or 0
  local nb = b and #b or 0
  if na ~= nb then
    return false
  end
  for i = 1, na do
    local x, y = a[i], b[i]
    if x.col ~= y.col
      or x.end_col ~= y.end_col
      or x.hl ~= y.hl
      or (x.priority or 200) ~= (y.priority or 200) then
      return false
    end
  end
  return true
end

local function apply_line_extmarks(bufnr, l0, line_len, list)
  if not list or line_len <= 0 then
    return
  end
  for _, op in ipairs(list) do
    local c = math.max(0, op.col or 0)
    local e = math.min(line_len, op.end_col or 0)
    if c < e then
      vim.api.nvim_buf_set_extmark(bufnr, NS_RENDER, l0, c, {
        end_col = e,
        hl_group = op.hl,
        priority = op.priority or 200,
      })
    end
  end
end

local function patch_line_range(bufnr, s0, old_e0, new_slice, hl_by_line, text_changed)
  vim.api.nvim_buf_clear_namespace(bufnr, NS_RENDER, s0, old_e0)
  if text_changed then
    vim.api.nvim_buf_set_lines(bufnr, s0, old_e0, false, new_slice)
  end
  for k, line_text in ipairs(new_slice) do
    local l0 = s0 + k - 1
    apply_line_extmarks(bufnr, l0, #line_text, hl_by_line[l0])
  end
end

local function apply_rendered_lines(bufnr, lines, hl_ops, state)
  local hl_by_line = group_hl_by_line(hl_ops)
  local n_new = #lines

  vim.bo[bufnr].modifiable = true
  vim.bo[bufnr].readonly = false

  local prev_lines = state and state.prev_lines or nil
  local prev_hl = state and state.prev_hl_by_line or nil
  local can_diff = state ~= nil
    and state.prev_buf == bufnr
    and type(prev_lines) == "table"
    and type(prev_hl) == "table"
    and vim.api.nvim_buf_line_count(bufnr) == #prev_lines

  if can_diff then
    local n_old = #prev_lines
    if n_new == n_old then
      local i = 1
      while i <= n_new do
        local text_diff = (lines[i] ~= prev_lines[i])
        local hl_diff = text_diff or not hl_list_equal(hl_by_line[i - 1], prev_hl[i - 1])
        if text_diff or hl_diff then
          local run_start = i
          local has_text_diff = text_diff
          while i <= n_new do
            local td = (lines[i] ~= prev_lines[i])
            local hd = td or not hl_list_equal(hl_by_line[i - 1], prev_hl[i - 1])
            if not td and not hd then
              break
            end
            has_text_diff = has_text_diff or td
            i = i + 1
          end
          local run_end = i - 1
          local slice = {}
          for k = run_start, run_end do
            table.insert(slice, lines[k])
          end
          patch_line_range(bufnr, run_start - 1, run_end, slice, hl_by_line, has_text_diff)
        else
          i = i + 1
        end
      end
    else
      local p, min_n = 0, math.min(n_old, n_new)
      while p < min_n
        and lines[p + 1] == prev_lines[p + 1]
        and hl_list_equal(hl_by_line[p], prev_hl[p]) do
        p = p + 1
      end
      local s, max_s = 0, min_n - p
      while s < max_s
        and lines[n_new - s] == prev_lines[n_old - s]
        and hl_list_equal(hl_by_line[n_new - 1 - s], prev_hl[n_old - 1 - s]) do
        s = s + 1
      end
      local old_end, new_end = n_old - s, n_new - s
      if p < old_end or p < new_end then
        local slice = {}
        for k = p + 1, new_end do
          table.insert(slice, lines[k])
        end
        patch_line_range(bufnr, p, old_end, slice, hl_by_line, true)
      end
    end
  else
    vim.api.nvim_buf_clear_namespace(bufnr, NS_STUBS, 0, -1)
    patch_line_range(bufnr, 0, -1, lines, hl_by_line, true)
  end

  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true

  if state then
    state.prev_buf = bufnr
    state.prev_lines = lines
    state.prev_hl_by_line = hl_by_line
  end
end

--- Fast in-place patch for single-line interactive widgets (sliders/checkboxes/dropdowns/buttons).
--- Returns true if all lines belonging to comm_id were patched without a full re-render.
---@param bufnr integer
---@param state table
---@param comm_id string
---@return boolean
function M.patch_widget_lines(bufnr, state, comm_id)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) or not state or not state.widget_lines then
    return false
  end
  if type(comm_id) ~= "string" or comm_id == "" then
    return false
  end

  local target_lines = {}
  for lnr, winfo in pairs(state.widget_lines) do
    if type(winfo) == "table" and winfo.comm_id == comm_id then
      table.insert(target_lines, lnr)
    end
  end
  if #target_lines == 0 then
    return false
  end
  table.sort(target_lines)

  local full_line, rel_hl_ops, new_winfo = widgets.format_widget_line(
    state.filepath,
    comm_id,
    state.rendered_width or 80
  )
  if not full_line or not new_winfo then
    return false
  end

  local line_count = vim.api.nvim_buf_line_count(bufnr)
  for _, lnr in ipairs(target_lines) do
    if lnr < 1 or lnr > line_count then
      return false
    end
  end

  vim.bo[bufnr].modifiable = true
  vim.bo[bufnr].readonly = false
  for _, lnr in ipairs(target_lines) do
    local l0 = lnr - 1
    local new_line_ops = {}
    for _, op in ipairs(rel_hl_ops or {}) do
      table.insert(new_line_ops, {
        line = l0,
        col = op.col,
        end_col = op.end_col,
        hl = op.hl,
        priority = op.priority or 200,
      })
    end
    patch_line_range(bufnr, l0, lnr, { full_line }, { [l0] = new_line_ops }, true)
    state.widget_lines[lnr] = new_winfo
    if state.prev_buf == bufnr and type(state.prev_lines) == "table" then
      state.prev_lines[lnr] = full_line
    end
    if state.prev_buf == bufnr and type(state.prev_hl_by_line) == "table" then
      state.prev_hl_by_line[l0] = new_line_ops
    end
  end
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true
  vim.bo[bufnr].modified = false
  return true
end

local function wrap_plain_line(s, max_w)
  if util.strwidth(s) <= max_w then
    return { s }
  end
  local out = {}
  local cur = s
  while util.strwidth(cur) > max_w do
    local nchars = vim.fn.strchars(cur)
    local lo, hi = 1, nchars
    while lo < hi do
      local mid = math.floor((lo + hi + 1) / 2)
      local sub = vim.fn.strcharpart(cur, 0, mid)
      if util.strwidth(sub) <= max_w then
        lo = mid
      else
        hi = mid - 1
      end
    end
    local cut = math.max(1, lo)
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

local function build_driver_ctx(opts, state, latex_default_scale, latex_inline_scale)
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
    link_fg = M.resolve_hl_hex("PyoMdLink", default_fg),
    code_fg = M.resolve_hl_hex("PyoMdCode", default_fg),
    quote_fg = M.resolve_hl_hex("PyoMdQuote", default_fg),
    font_family = active_font.name,
    font_bold = active_font.bold,
    font_regular = active_font.regular,
    mathtext_fontset = active_font.mathtext_fontset or l_opts.mathtext_fontset or "cm",
    latex_base_factor = tonumber(l_opts.base_factor) or 1.46,
    latex_inline_base_factor = tonumber(l_opts.inline_base_factor) or 1.32,
    latex_default_scale = latex_default_scale or tonumber(l_opts.default_scale) or 1.0,
    latex_inline_scale = latex_inline_scale or tonumber(l_opts.inline_default_scale) or 1.0,
    latex_overrides = (state and state.latex_sizes) or {},
    pending_driver_blocks = {},
  }
end

local function make_md_ctx(dctx, bufnr, base_dir, width, max_image_rows, math_counter, target, base_line_offset)
  return vim.tbl_extend("force", dctx, {
    bufnr = bufnr,
    base_dir = base_dir,
    base_line_offset = base_line_offset,
    width = width,
    max_image_rows = max_image_rows,
    lines = target.lines,
    hl_ops = target.hl_ops,
    link_lines = target.link_lines,
    link_spans = target.link_spans,
    anchors = target.anchors,
    code_line_map = target.code_line_map,
    line_spans = target.line_spans,
    math_counter = math_counter,
  })
end

local function merge_md_render(src, dst, line_offset, src_line_offset)
  for _, ln in ipairs(src.lines) do
    table.insert(dst.lines, ln)
  end
  for _, op in ipairs(src.hl_ops) do
    table.insert(dst.hl_ops, {
      line = op.line + line_offset,
      col = op.col,
      end_col = op.end_col,
      hl = op.hl,
      priority = op.priority,
    })
  end
  for rel_ln, url in pairs(src.link_lines) do
    dst.link_lines[rel_ln + line_offset] = url
  end
  for rel_ln, spans in pairs(src.link_spans) do
    dst.link_spans[rel_ln + line_offset] = spans
  end
  for anc, rel_ln in pairs(src.anchors) do
    dst.anchors[anc] = dst.anchors[anc] or (rel_ln + line_offset)
  end
  if dst.line_spans then
    local so = src_line_offset or 0
    for _, sp in ipairs(src.line_spans or {}) do
      table.insert(dst.line_spans, {
        src_start = sp.src_start + so,
        src_end = sp.src_end + so,
        prev_start = sp.prev_start + line_offset,
        prev_end = sp.prev_end + line_offset,
      })
    end
  end
end

--- Render a standalone .md / .markdown preview buffer in view-only VS Code style.
---@param bufnr integer
---@param state table
---@param opts? table
---@param target_win? integer
---@param latex_default_scale? number
---@return table[]
local function finalize_render(bufnr, state, lines, hl_ops, link_lines, link_spans, anchors, math_count, width, dctx, cell_ranges, widget_lines, code_line_map, line_spans)
  apply_rendered_lines(bufnr, lines, hl_ops, state)
  graphics.end_render(bufnr)
  if cell_ranges ~= nil then
    state.preview_ranges = cell_ranges
  end
  if widget_lines ~= nil then
    state.widget_lines = widget_lines
  end
  if code_line_map ~= nil then
    state.code_line_map = code_line_map
  end
  state.line_spans = line_spans or {}
  state.link_lines = link_lines
  state.link_spans = link_spans

  -- Expose link spans as extmark URLs (OSC 8 hyperlinks): terminals with
  -- hyperlink support get working right-click/cmd-click on rendered labels,
  -- and nvim's native URL detection (gx, popup menu) finds them too.
  vim.api.nvim_buf_clear_namespace(bufnr, NS_LINKS, 0, -1)
  local lcount = vim.api.nvim_buf_line_count(bufnr)
  for ln, spans in pairs(link_spans or {}) do
    if type(ln) == "number" and ln >= 1 and ln <= lcount then
      for _, sp in ipairs(spans) do
        pcall(vim.api.nvim_buf_set_extmark, bufnr, NS_LINKS, ln - 1, sp.col, {
          end_col = sp.end_col,
          url = sp.url,
          strict = false,
        })
      end
    end
  end
  state.anchors = anchors
  state.math_count = math_count
  state.rendered_width = width
  state.rendered_cell_w = dctx.cell_w
  state.rendered_cell_h = dctx.cell_h
  return dctx.pending_driver_blocks
end

function M.render_markdown_buffer(bufnr, state, opts, target_win, latex_default_scale, latex_inline_scale)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return {}
  end
  opts = opts or {}

  local win = (target_win and vim.api.nvim_win_is_valid(target_win)) and target_win or vim.fn.bufwinid(bufnr)
  local width = markdown.compute_width(win, opts)
  local max_image_rows = opts.max_image_rows or 22
  local dctx = build_driver_ctx(opts, state, latex_default_scale, latex_inline_scale)
  local math_counter = { count = 0 }

  graphics.begin_render(bufnr)

  local lines, hl_ops, link_lines, link_spans, anchors, code_line_map, line_spans = {}, {}, {}, {}, {}, {}, {}
  markdown.render(
    state.raw_lines or {},
    make_md_ctx(
      dctx, bufnr, vim.fn.fnamemodify(state.filepath or "", ":p:h"),
      width, max_image_rows, math_counter,
      {
        lines = lines,
        hl_ops = hl_ops,
        link_lines = link_lines,
        link_spans = link_spans,
        anchors = anchors,
        code_line_map = code_line_map,
        line_spans = line_spans,
      }
    )
  )

  if #lines == 0 then
    lines = { "(empty markdown file)" }
  end
  return finalize_render(bufnr, state, lines, hl_ops, link_lines, link_spans, anchors, math_counter.count, width, dctx, nil, nil, code_line_map, line_spans)
end

local function emit_prefixed_text(ctx, text, hl)
  local clean = sanitize_line(text):gsub("\n$", "")
  local parts = (clean == "") and { "" } or vim.split(clean, "\n", { plain = true })
  local max_out_w = math.max(16, ctx.box_width - 2)
  for _, p in ipairs(parts) do
    for _, seg in ipairs(wrap_plain_line(p, max_out_w)) do
      local idx = #ctx.lines + 1
      local fl = "  " .. seg
      table.insert(ctx.lines, fl)
      if hl and #fl > 2 then
        table.insert(ctx.hl_ops, { line = idx - 1, col = 2, end_col = #fl, hl = hl, priority = 200 })
      end
    end
  end
end

local function emit_image_placeholders(ctx, img)
  for _, pl in ipairs(graphics.placeholder_lines(img)) do
    local idx = #ctx.lines + 1
    local fl = "  " .. pl
    table.insert(ctx.lines, fl)
    table.insert(ctx.hl_ops, { line = idx - 1, col = 2, end_col = #fl, hl = img.hl, priority = 200 })
  end
end

local function emit_stub_line(ctx, text)
  local idx = #ctx.lines + 1
  table.insert(ctx.lines, text)
  table.insert(ctx.hl_ops, { line = idx - 1, col = 2, end_col = #text, hl = "PyoStub", priority = 200 })
end

local function get_b64_clean_and_hash(raw_field)
  local raw = text_from_field(raw_field)
  local hit = b64_meta_cache.get(raw)
  if hit then
    return hit.clean, hit.hash
  end
  local clean = raw:gsub("%s+", "")
  local hash = (clean ~= "") and util.sha256(clean) or ""
  local entry = { clean = clean, hash = hash }
  b64_meta_cache.put(raw, entry)
  return clean, hash
end

local function emit_non_png_output(ctx, mime, raw_field)
  local clean_b64, data_hash = get_b64_clean_and_hash(raw_field)
  local dctx = ctx.dctx
  if clean_b64 == "" or not dctx then
    emit_stub_line(ctx, string.format("  [figure: %s]", mime))
    return
  end
  local spec = {
    kind = "image",
    mime = mime,
    data_hash = data_hash,
    data_b64 = clean_b64,
    max_cols = ctx.max_img_cols,
    max_rows = ctx.max_img_rows,
  }
  spec.key = driver.make_key(spec, dctx.cell_w, dctx.cell_h)
  local cached = driver.get_cached(spec.key)
  if cached and cached.ok and cached.png_b64 then
    local img = graphics.transmit_png_exact(ctx.bufnr, cached.png_b64, cached.cols, cached.rows, spec.key)
    if img.supported then
      emit_image_placeholders(ctx, img)
      return
    end
  elseif cached == nil and dctx.use_driver_images and dctx.pending_driver_blocks then
    spec.line = #ctx.lines + 1
    table.insert(dctx.pending_driver_blocks, spec)
    emit_stub_line(ctx, string.format("  [figure: %s (rendering...)]", mime))
    return
  end
  emit_stub_line(ctx, string.format("  [figure: %s]", mime))
end

local function emit_html_output(ctx, raw_field)
  local hctx = { lines = {}, hl_ops = {} }
  markdown.render_html(text_from_field(raw_field), math.max(16, ctx.box_width - 2), hctx)
  if #hctx.lines == 0 then
    return false
  end
  local base_idx = #ctx.lines
  local by_line = {}
  for _, op in ipairs(hctx.hl_ops or {}) do
    if type(op.line) == "number" then
      by_line[op.line] = by_line[op.line] or {}
      table.insert(by_line[op.line], op)
    end
  end
  for i, hl_line in ipairs(hctx.lines) do
    local fl = "  " .. hl_line
    local out_l0 = base_idx + i - 1
    table.insert(ctx.lines, fl)
    local line_ops = by_line[i - 1]
    if line_ops and #line_ops > 0 then
      for _, op in ipairs(line_ops) do
        table.insert(ctx.hl_ops, {
          line = out_l0,
          col = 2 + (op.col or 0),
          end_col = 2 + (op.end_col or #hl_line),
          hl = op.hl,
          priority = op.priority or 200,
        })
      end
    elseif #fl > 2 then
      table.insert(ctx.hl_ops, { line = out_l0, col = 2, end_col = #fl, hl = "PyoOutputText", priority = 200 })
    end
  end
  return true
end

local function emit_cell_outputs(ctx, outputs)
  for _, out in ipairs(outputs or {}) do
    local ot = out.output_type
    if ot == "stream" then
      emit_prefixed_text(ctx, text_from_field(out.text), (out.name == "stderr") and "PyoOutputError" or "PyoOutputText")
    elseif ot == "error" then
      local tb = out.traceback
      local msg = (type(tb) == "table" and #tb > 0)
        and table.concat(tb, "\n")
        or string.format("%s: %s", out.ename or "Error", out.evalue or "")
      emit_prefixed_text(ctx, msg, "PyoOutputError")
    elseif ot == "display_data" or ot == "execute_result" then
      local data = type(out.data) == "table" and out.data or {}
      local wview = data["application/vnd.jupyter.widget-view+json"]
      if type(wview) == "table" and type(wview.model_id) == "string" then
        widgets.render_widget(ctx.filepath, wview.model_id, {
          lines = ctx.lines,
          hl_ops = ctx.hl_ops,
          widget_lines = ctx.widget_lines,
          max_width = ctx.box_width,
          render_outputs = function(nested) emit_cell_outputs(ctx, nested) end,
        })
      elseif type(data["image/png"]) == "string" or type(data["image/png"]) == "table" then
        local img = graphics.transmit_png(ctx.bufnr, text_from_field(data["image/png"]), ctx.max_img_cols, ctx.max_img_rows)
        if img.supported then
          emit_image_placeholders(ctx, img)
        else
          local dims = (img.width and img.height) and string.format("%dx%d", img.width, img.height) or "png"
          emit_stub_line(ctx, string.format("  [figure: image/png %s]", dims))
        end
      else
        local non_png_mime = first_non_png_mime(data)
        if non_png_mime then
          emit_non_png_output(ctx, non_png_mime, data[non_png_mime])
        elseif (type(data["text/html"]) == "string" or type(data["text/html"]) == "table")
          and emit_html_output(ctx, data["text/html"]) then
          -- rendered via emit_html_output
        elseif type(data["text/plain"]) == "string" or type(data["text/plain"]) == "table" then
          emit_prefixed_text(ctx, text_from_field(data["text/plain"]), "PyoOutputText")
        end
      end
    end
  end
end

local function build_dctx_sig(dctx, box_width, max_img_rows)
  local ov_parts = {}
  for k, v in pairs(dctx.latex_overrides or {}) do
    table.insert(ov_parts, tostring(k) .. "=" .. tostring(v))
  end
  table.sort(ov_parts)
  return table.concat({
    tostring(box_width),
    tostring(max_img_rows),
    tostring(dctx.cell_w),
    tostring(dctx.cell_h),
    tostring(dctx.use_driver_headings),
    tostring(dctx.use_driver_math),
    tostring(dctx.use_driver_inline_math),
    tostring(dctx.use_driver_images),
    tostring(dctx.heading_fg[1] or ""),
    tostring(dctx.heading_fg[2] or ""),
    tostring(dctx.heading_fg[3] or ""),
    tostring(dctx.heading_accent[1] or ""),
    tostring(dctx.heading_accent[2] or ""),
    tostring(dctx.heading_accent[3] or ""),
    tostring(dctx.math_fg or ""),
    tostring(dctx.link_fg or ""),
    tostring(dctx.code_fg or ""),
    tostring(dctx.quote_fg or ""),
    tostring(dctx.font_family or ""),
    tostring(dctx.font_bold or ""),
    tostring(dctx.font_regular or ""),
    tostring(dctx.mathtext_fontset or ""),
    tostring(dctx.latex_base_factor),
    tostring(dctx.latex_inline_base_factor),
    tostring(dctx.latex_default_scale),
    tostring(dctx.latex_inline_scale),
    table.concat(ov_parts, ","),
  }, "\31")
end

local CELL_STATUS_META = {
  error = { str = " ✗ error", hl = "PyoStatusError" },
  running = { str = " ⠋ running", hl = "PyoStatusRunning" },
  queued = { str = " ⋯ queued", hl = "PyoStub" },
}

local function append_code_box_spans(line_spans, box_map, header_src, footer_src, box_start, box_end, tail_end)
  local max_footer = math.max(header_src, footer_src)
  table.insert(line_spans, { src_start = header_src, src_end = header_src, prev_start = box_start, prev_end = box_start })
  local cur_s, first_p, last_p = nil, nil, nil
  for pl0 = box_start, box_end - 2 do
    local m = box_map and box_map[pl0]
    if m then
      local s = math.max(header_src, math.min(max_footer, m.src_line0 + 1))
      if s == cur_s then
        last_p = pl0 + 1
      else
        if cur_s then
          table.insert(line_spans, { src_start = cur_s, src_end = cur_s, prev_start = first_p, prev_end = last_p })
        end
        cur_s, first_p, last_p = s, pl0 + 1, pl0 + 1
      end
    end
  end
  if cur_s then
    table.insert(line_spans, { src_start = cur_s, src_end = cur_s, prev_start = first_p, prev_end = last_p })
  end
  local foot_end = tail_end or box_end
  if foot_end > box_start and box_end > box_start then
    table.insert(line_spans, { src_start = max_footer, src_end = max_footer, prev_start = box_end, prev_end = foot_end })
  end
end

local function render_code_cell(cell, cell_idx, out_ctx)
  local exec_tag = (type(cell.execution_count) == "number")
    and string.format("In [%d]", cell.execution_count)
    or "In [ ]"
  local status_str, status_hl = "", "PyoStub"
  local meta = CELL_STATUS_META[cell.status]
  if meta then
    status_str, status_hl = meta.str, meta.hl
  elseif cell.status == "ok" then
    local ms = (type(cell.elapsed_ms) == "number") and string.format(" (%dms)", cell.elapsed_ms) or ""
    status_str, status_hl = " ✓" .. ms, "PyoStatusOk"
  end

  local pt_range = out_ctx.pt_ranges and out_ctx.pt_ranges[cell_idx] or nil
  local src_body_start_line0 = pt_range and ((pt_range.body_start_line or (pt_range.start_line + 1)) - 1) or nil
  local box_start = #out_ctx.lines + 1

  markdown.render_code_box(
    cell.source or "", "python", string.format("[%d] python", cell.code_num),
    exec_tag .. status_str, status_hl, out_ctx.box_width,
    {
      lines = out_ctx.lines,
      hl_ops = out_ctx.hl_ops,
      code_line_map = out_ctx.code_line_map,
      src_body_start_line0 = src_body_start_line0,
    }
  )
  local box_end = #out_ctx.lines
  if #(cell.outputs or {}) > 0 then
    emit_cell_outputs(out_ctx, cell.outputs)
  end
  if pt_range and out_ctx.line_spans then
    append_code_box_spans(
      out_ctx.line_spans, out_ctx.code_line_map,
      pt_range.start_line, pt_range.end_line, box_start, box_end, #out_ctx.lines
    )
  end
end

local function render_markdown_cell(cell, bufnr, base_dir, box_width, max_img_rows, dctx, dctx_sig, math_counter, md_dst, src_line_offset)
  local src = (cell.source or ""):gsub("\n$", "")
  local md_key = dctx_sig .. "\0" .. tostring(math_counter.count) .. "\0" .. base_dir .. "\0" .. src
  local cached_cell = md_cell_cache.get(md_key)
  local cache_valid = cached_cell ~= nil
  if cache_valid then
    for _, id in ipairs(cached_cell.img_ids or {}) do
      if not graphics.is_id_alive(id) then
        cache_valid = false
        break
      end
    end
  end

  local line_offset = #md_dst.lines
  if cache_valid then
    merge_md_render(cached_cell, md_dst, line_offset, src_line_offset)
    for _, id in ipairs(cached_cell.img_ids or {}) do
      graphics.touch_id(bufnr, id)
    end
    math_counter.count = math_counter.count + (cached_cell.math_delta or 0)
    return
  end

  local md_lines = (src == "") and {} or vim.split(src, "\n", { plain = true })
  local cell_out = { lines = {}, hl_ops = {}, link_lines = {}, link_spans = {}, anchors = {}, line_spans = {} }
  local pending_before, math_before = #dctx.pending_driver_blocks, math_counter.count
  local used_ids = graphics.capture_ids(bufnr, function()
    markdown.render(
      md_lines,
      make_md_ctx(dctx, bufnr, base_dir, box_width, max_img_rows, math_counter, cell_out, line_offset)
    )
  end)

  merge_md_render(cell_out, md_dst, line_offset, src_line_offset)
  if #dctx.pending_driver_blocks == pending_before then
    md_cell_cache.put(md_key, {
      lines = cell_out.lines,
      hl_ops = cell_out.hl_ops,
      link_lines = cell_out.link_lines,
      link_spans = cell_out.link_spans,
      anchors = cell_out.anchors,
      line_spans = cell_out.line_spans,
      img_ids = used_ids,
      math_delta = math_counter.count - math_before,
    })
  end
end

--- Render full view-only .ipynb notebook preview into bufnr.
---@param bufnr integer
---@param state table
---@param opts? table
---@param target_win? integer
---@param latex_default_scale? number
---@param latex_inline_scale? number
---@return table[]
function M.render_buffer(bufnr, state, opts, target_win, latex_default_scale, latex_inline_scale)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return {}
  end
  opts = opts or {}

  local win = (target_win and vim.api.nvim_win_is_valid(target_win)) and target_win or vim.fn.bufwinid(bufnr)
  local box_width = markdown.compute_width(win, opts)
  local max_img_cols, max_img_rows = math.max(16, box_width - 2), opts.max_image_rows or 22
  local base_dir = vim.fn.fnamemodify(state.filepath or "", ":p:h")
  local dctx = build_driver_ctx(opts, state, latex_default_scale, latex_inline_scale)
  local dctx_sig = build_dctx_sig(dctx, box_width, max_img_rows)
  local math_counter = { count = 0 }

  graphics.begin_render(bufnr)

  local lines, hl_ops, cell_ranges, widget_lines, code_line_map = {}, {}, {}, {}, {}
  local link_lines, link_spans, anchors, line_spans = {}, {}, {}, {}
  local out_ctx = {
    bufnr = bufnr,
    filepath = state.filepath,
    dctx = dctx,
    box_width = box_width,
    max_img_cols = max_img_cols,
    max_img_rows = max_img_rows,
    lines = lines,
    hl_ops = hl_ops,
    widget_lines = widget_lines,
    code_line_map = code_line_map,
    line_spans = line_spans,
    pt_ranges = state.plaintext_ranges or {},
  }
  local md_dst = {
    lines = lines,
    hl_ops = hl_ops,
    link_lines = link_lines,
    link_spans = link_spans,
    anchors = anchors,
    line_spans = line_spans,
  }

  local nb = state.nb
  for idx, cell in ipairs(nb.cells) do
    local start_line = #lines + 1
    local pt_range = out_ctx.pt_ranges[idx]
    if cell.cell_type == "code" then
      render_code_cell(cell, idx, out_ctx)
    elseif cell.cell_type == "markdown" then
      local content_start = (pt_range and (pt_range.content_start_line or pt_range.body_start_line)) or 1
      local spans_before = #line_spans
      render_markdown_cell(
        cell, bufnr, base_dir, box_width, max_img_rows,
        dctx, dctx_sig, math_counter, md_dst, content_start - 1
      )
      if pt_range and #lines >= start_line then
        if content_start > pt_range.start_line then
          table.insert(line_spans, spans_before + 1, {
            src_start = pt_range.start_line,
            src_end = content_start - 1,
            prev_start = start_line,
            prev_end = start_line,
          })
        end
        if #line_spans > spans_before and line_spans[#line_spans].src_end < pt_range.end_line then
          table.insert(line_spans, {
            src_start = line_spans[#line_spans].src_end + 1,
            src_end = pt_range.end_line,
            prev_start = #lines,
            prev_end = #lines,
          })
        end
      end
    else
      local content_start = (pt_range and (pt_range.content_start_line or pt_range.body_start_line)) or 1
      local raw_map = {}
      markdown.render_code_box(cell.source or "", "text", "raw", nil, nil, box_width, {
        lines = lines,
        hl_ops = hl_ops,
        code_line_map = raw_map,
        src_body_start_line0 = content_start - 1,
      })
      if pt_range then
        append_code_box_spans(line_spans, raw_map, pt_range.start_line, pt_range.end_line, start_line, #lines)
      end
    end

    cell_ranges[idx] = {
      start_line = start_line,
      end_line = #lines,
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
  return finalize_render(
    bufnr, state, lines, hl_ops, link_lines, link_spans, anchors,
    math_counter.count, box_width, dctx, cell_ranges, widget_lines, code_line_map, line_spans
  )
end

function M.clear_all(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  vim.api.nvim_buf_clear_namespace(bufnr, NS_STUBS, 0, -1)
  vim.api.nvim_buf_clear_namespace(bufnr, NS_RENDER, 0, -1)
  vim.api.nvim_buf_clear_namespace(bufnr, NS_PLAINTEXT_HL, 0, -1)
end

return M
