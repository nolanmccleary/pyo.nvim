-- View-only rendered mode for .ipynb notebooks and standalone .md files,
-- plus compact plaintext virtual-line stubs for .ipynb cells.

local driver = require("pyo.driver")
local fonts = require("pyo.fonts")
local graphics = require("pyo.graphics")
local markdown = require("pyo.markdown")
local notebook = require("pyo.notebook")
local widgets = require("pyo.widgets")

local M = {}

local NS_STUBS = vim.api.nvim_create_namespace("pyo_plaintext_stubs")
local NS_RENDER = vim.api.nvim_create_namespace("pyo_rendered")
local NS_PLAINTEXT_HL = vim.api.nvim_create_namespace("pyo_plaintext_hl")

local md_cell_cache = {}
local md_cell_cache_order = {}
local MAX_MD_CELL_CACHE = 256

function M.clear_render_caches()
  md_cell_cache = {}
  md_cell_cache_order = {}
  if type(markdown.clear_caches) == "function" then
    markdown.clear_caches()
  end
end

local function put_md_cell_cache(key, val)
  if md_cell_cache[key] == nil then
    table.insert(md_cell_cache_order, key)
  end
  md_cell_cache[key] = val
  while #md_cell_cache_order > MAX_MD_CELL_CACHE do
    local oldest = table.remove(md_cell_cache_order, 1)
    md_cell_cache[oldest] = nil
  end
end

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
  set_default("PyoMdText", { link = "Normal" })
  set_default("PyoMdMathDelim", { link = "Delimiter" })
  set_default("PyoMdMathCmd", { link = "Keyword" })
  set_default("PyoMdMathOp", { link = "Operator" })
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
  return strip_ansi(s):gsub("[%z\r]", "")
end

local LATEX_ENV_SET = {
  equation = true,
  ["equation*"] = true,
  align = true,
  ["align*"] = true,
  aligned = true,
  gather = true,
  ["gather*"] = true,
  gathered = true,
  split = true,
  multline = true,
  ["multline*"] = true,
  cases = true,
  matrix = true,
  pmatrix = true,
  bmatrix = true,
  Bmatrix = true,
  vmatrix = true,
  Vmatrix = true,
  array = true,
  eqnarray = true,
  ["eqnarray*"] = true,
  flalign = true,
  ["flalign*"] = true,
  alignat = true,
  ["alignat*"] = true,
}

local function is_escaped_at(line, pos)
  local bs = 0
  local p = pos - 1
  while p >= 1 and line:sub(p, p) == "\\" do
    bs = bs + 1
    p = p - 1
  end
  return (bs % 2) == 1
end

local function is_currency_inline(inner)
  if inner == "" then
    return true
  end
  if inner:match("^%d[%d.,]*$") then
    return true
  end
  if inner:match("^%d[%d.,]*%s+%a") and not inner:match("[\\^_=+*/<>|{}]") then
    return true
  end
  return false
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

  local function hl_span(lnum0, line_len, col, end_col, hl, prio)
    local c = math.max(0, col)
    local e = math.min(line_len, end_col)
    if c < e then
      pcall(vim.api.nvim_buf_set_extmark, bufnr, NS_PLAINTEXT_HL, lnum0, c, {
        end_col = e,
        hl_group = hl,
        priority = prio,
      })
    end
  end

  local function highlight_latex_segment(lnum0, line, s0, e0)
    local n = #line
    hl_span(lnum0, n, s0, e0, "PyoMdMath", 185)
    local pos = s0 + 1
    while pos <= e0 do
      local next_env = line:match("^\\begin%{[A-Za-z0-9*]+%}()", pos)
        or line:match("^\\end%{[A-Za-z0-9*]+%}()", pos)
      if next_env and (next_env - 1) <= e0 then
        hl_span(lnum0, n, pos - 1, next_env - 1, "PyoMdMathDelim", 205)
        pos = next_env
      elseif pos + 1 <= e0 and line:sub(pos, pos + 1) == "\\\\" then
        hl_span(lnum0, n, pos - 1, pos + 1, "PyoMdMathOp", 195)
        pos = pos + 2
      else
        local cs, ce = line:find("^\\[A-Za-z]+", pos)
        if cs and ce <= e0 then
          hl_span(lnum0, n, cs - 1, ce, "PyoMdMathCmd", 200)
          pos = ce + 1
        elseif line:sub(pos, pos):match("[{}_&^]") then
          hl_span(lnum0, n, pos - 1, pos, "PyoMdMathOp", 195)
          pos = pos + 1
        else
          pos = pos + 1
        end
      end
    end
  end

  local cell_type = "code"
  local in_md_triple = nil
  local md_has_nonblank = false
  local py_triple = nil
  local in_fence = false
  local fence_ch = nil
  local fence_len = 0
  local in_dd_math = false
  local math_env_name = nil
  local math_env_depth = 0

  for i, raw in ipairs(lines) do
    local line = tostring(raw or "")
    local lnum0 = i - 1
    local n = #line
    local inside_triple = ((cell_type ~= "code") and in_md_triple ~= nil)
      or ((cell_type == "code") and py_triple ~= nil)
    local rest = (not inside_triple) and notebook.match_cell_header(line) or nil

    if rest ~= nil then
      local lower = rest:lower()
      if lower:match("^%[markdown%]") or lower:match("^%[md%]") then
        cell_type = "markdown"
        hl_span(lnum0, n, 0, n, "PyoStub", 180)
      elseif lower:match("^%[raw%]") then
        cell_type = "raw"
        hl_span(lnum0, n, 0, n, "PyoStub", 180)
      else
        cell_type = "code"
        hl_span(lnum0, n, 0, 4, "PyoCellHeader", 180)
        local ns, ne = line:find("%[%d+%]", 5)
        if ns then
          hl_span(lnum0, n, ns - 1, ne, "PyoCellNum", 185)
        end
      end
      in_md_triple = nil
      md_has_nonblank = false
      py_triple = nil
      in_fence = false
      fence_ch = nil
      fence_len = 0
      in_dd_math = false
      math_env_name = nil
      math_env_depth = 0
    elseif cell_type ~= "code" then
      local is_triple_delim = false
      if not in_fence then
        local q3 = line:match('^%s*(""")%s*$') or line:match("^%s*(''')%s*$")
        if q3 then
          if in_md_triple == q3 then
            in_md_triple = nil
            is_triple_delim = true
          elseif not in_md_triple and not md_has_nonblank then
            in_md_triple = q3
            is_triple_delim = true
          else
            md_has_nonblank = true
          end
        elseif not in_md_triple and not line:match("^%s*$") then
          md_has_nonblank = true
        end
      end

      if is_triple_delim then
        hl_span(lnum0, n, 0, n, "PyoStub", 180)
      elseif in_fence then
        hl_span(lnum0, n, 0, n, "PyoMdCode", 180)
        local close_pat = "^%s*" .. string.rep(fence_ch, fence_len) .. "+%s*$"
        if line:match(close_pat) then
          in_fence = false
          fence_ch = nil
          fence_len = 0
        end
      elseif in_dd_math then
        hl_span(lnum0, n, 0, n, "PyoMdText", 150)
        local close_s, close_e = nil, nil
        local search_p = 1
        while search_p <= n do
          local ds, de = line:find("$$", search_p, true)
          if not ds then
            break
          end
          if not is_escaped_at(line, ds) then
            close_s, close_e = ds, de
            break
          end
          search_p = ds + 1
        end
        if close_s then
          if close_s > 1 then
            highlight_latex_segment(lnum0, line, 0, close_s - 1)
          end
          hl_span(lnum0, n, close_s - 1, close_e, "PyoMdMathDelim", 205)
          in_dd_math = false
        else
          highlight_latex_segment(lnum0, line, 0, n)
        end
      elseif math_env_name then
        hl_span(lnum0, n, 0, n, "PyoMdText", 150)
        highlight_latex_segment(lnum0, line, 0, n)
        local esc_env = math_env_name:gsub("%*", "%%*")
        for _ in line:gmatch("\\begin%{" .. esc_env .. "%}") do
          math_env_depth = math_env_depth + 1
        end
        for _ in line:gmatch("\\end%{" .. esc_env .. "%}") do
          math_env_depth = math_env_depth - 1
        end
        if math_env_depth <= 0 then
          math_env_name = nil
          math_env_depth = 0
        end
      else
        local fence = line:match("^%s*(```+)[^`]*$") or line:match("^%s*(~~~+)")
        if fence then
          hl_span(lnum0, n, 0, n, "PyoMdCode", 180)
          in_fence = true
          fence_ch = fence:sub(1, 1)
          fence_len = #fence
        else
          local dd_s, dd_e = line:find("^%s*%$%$")
          local has_close_dd = false
          if dd_s then
            local p = dd_e + 1
            while p <= n do
              local cs = line:find("$$", p, true)
              if not cs then
                break
              end
              if not is_escaped_at(line, cs) then
                has_close_dd = true
                break
              end
              p = cs + 1
            end
          end

          local env = line:match("^%s*\\begin%{([A-Za-z0-9*]+)%}")

          if dd_s and not has_close_dd then
            hl_span(lnum0, n, 0, n, "PyoMdText", 150)
            local delim_s = line:find("$$", dd_s, true)
            if delim_s then
              hl_span(lnum0, n, delim_s - 1, delim_s + 1, "PyoMdMathDelim", 205)
              if delim_s + 2 <= n then
                highlight_latex_segment(lnum0, line, delim_s + 1, n)
              end
            end
            in_dd_math = true
          elseif env and LATEX_ENV_SET[env] then
            hl_span(lnum0, n, 0, n, "PyoMdText", 150)
            highlight_latex_segment(lnum0, line, 0, n)
            local esc_env = env:gsub("%*", "%%*")
            local depth = 0
            for _ in line:gmatch("\\begin%{" .. esc_env .. "%}") do
              depth = depth + 1
            end
            for _ in line:gmatch("\\end%{" .. esc_env .. "%}") do
              depth = depth - 1
            end
            if depth > 0 then
              math_env_name = env
              math_env_depth = depth
            end
          else
            -- Prose line: override Python @string first
            hl_span(lnum0, n, 0, n, "PyoMdText", 150)

            local hashes = line:match("^%s*(#+)%s+")
            if hashes then
              local lvl = math.min(4, #hashes)
              hl_span(lnum0, n, 0, n, "PyoMdH" .. lvl, 175)
            elseif line:match("^%s*>") then
              hl_span(lnum0, n, 0, n, "PyoMdQuote", 170)
            end

            -- Inline spans (code, $$...$$, $...$, bold, links)
            local pos = 1
            while pos <= n do
              local ch = line:sub(pos, pos)
              if ch == "\\" then
                pos = pos + 2
              elseif ch == "`" then
                local bt = line:match("^(`+)", pos)
                local bt_len = #bt
                local close_s, close_e = line:find(bt, pos + bt_len, true)
                if close_s then
                  hl_span(lnum0, n, pos - 1, close_e, "PyoMdCode", 180)
                  pos = close_e + 1
                else
                  pos = pos + bt_len
                end
              elseif line:sub(pos, pos + 1) == "$$" and not is_escaped_at(line, pos) then
                local close_s, close_e = nil, nil
                local sp = pos + 2
                while sp <= n do
                  local ds, de = line:find("$$", sp, true)
                  if not ds then
                    break
                  end
                  if not is_escaped_at(line, ds) then
                    close_s, close_e = ds, de
                    break
                  end
                  sp = ds + 1
                end
                if close_s then
                  hl_span(lnum0, n, pos - 1, pos + 1, "PyoMdMathDelim", 205)
                  if close_s > pos + 2 then
                    highlight_latex_segment(lnum0, line, pos + 1, close_s - 1)
                  end
                  hl_span(lnum0, n, close_s - 1, close_e, "PyoMdMathDelim", 205)
                  pos = close_e + 1
                else
                  pos = pos + 2
                end
              elseif ch == "$" and not is_escaped_at(line, pos) then
                local close_s = nil
                local sp = pos + 1
                while sp <= n do
                  local s1 = line:find("$", sp, true)
                  if not s1 then
                    break
                  end
                  if not is_escaped_at(line, s1) and line:sub(s1 + 1, s1 + 1) ~= "$" then
                    close_s = s1
                    break
                  elseif line:sub(s1 + 1, s1 + 1) == "$" and not is_escaped_at(line, s1) then
                    break
                  end
                  sp = s1 + 1
                end
                if close_s then
                  local inner = line:sub(pos + 1, close_s - 1)
                  if not is_currency_inline(inner) then
                    hl_span(lnum0, n, pos - 1, pos, "PyoMdMathDelim", 205)
                    highlight_latex_segment(lnum0, line, pos, close_s - 1)
                    hl_span(lnum0, n, close_s - 1, close_s, "PyoMdMathDelim", 205)
                    pos = close_s + 1
                  else
                    pos = pos + 1
                  end
                else
                  pos = pos + 1
                end
              elseif line:sub(pos, pos + 1) == "**" then
                local bs_end = line:find("**", pos + 2, true)
                if bs_end and bs_end > pos + 2 then
                  hl_span(lnum0, n, pos - 1, bs_end + 1, "PyoMdBold", 170)
                  pos = bs_end + 2
                else
                  pos = pos + 2
                end
              elseif ch == "[" then
                local close_br = line:find("]", pos + 1, true)
                if close_br and line:sub(close_br + 1, close_br + 1) == "(" then
                  local depth_p = 1
                  local p_idx = close_br + 2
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
                    hl_span(lnum0, n, pos - 1, p_idx, "PyoMdLink", 175)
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
        end
      end
    else
      py_triple = notebook.scan_python_triple(line, py_triple)
    end
  end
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

      local function stub_first_line(raw_txt, max_chars)
        local txt = sanitize_line(raw_txt):gsub("\n+$", "")
        local s_lines = (txt == "") and {} or vim.split(txt, "\n", { plain = true })
        if #s_lines == 0 then
          return "", 0
        end
        return vim.fn.strcharpart(s_lines[1], 0, max_chars), (#s_lines - 1)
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
          elseif type(data["text/plain"]) == "string" or type(data["text/plain"]) == "table" then
            local first, extra = stub_first_line(text_from_field(data["text/plain"]), 60)
            local suffix = (extra > 0) and string.format(" (%d lines)", extra + 1) or ""
            table.insert(vlines, { { "  ▸ [result] " .. first .. suffix, "PyoStub" } })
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

local function apply_line_extmarks(bufnr, l0, list)
  if not list then
    return
  end
  for _, op in ipairs(list) do
    pcall(vim.api.nvim_buf_set_extmark, bufnr, NS_RENDER, l0, op.col, {
      end_col = op.end_col,
      hl_group = op.hl,
      priority = op.priority or 200,
    })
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
            if td then
              has_text_diff = true
            end
            i = i + 1
          end
          local run_end = i - 1
          local s0 = run_start - 1
          local e0 = run_end
          vim.api.nvim_buf_clear_namespace(bufnr, NS_RENDER, s0, e0)
          if has_text_diff then
            local slice = {}
            for k = run_start, run_end do
              table.insert(slice, lines[k])
            end
            vim.api.nvim_buf_set_lines(bufnr, s0, e0, false, slice)
          end
          for l0 = s0, e0 - 1 do
            apply_line_extmarks(bufnr, l0, hl_by_line[l0])
          end
        else
          i = i + 1
        end
      end
    else
      local p = 0
      local min_n = math.min(n_old, n_new)
      while p < min_n
        and lines[p + 1] == prev_lines[p + 1]
        and hl_list_equal(hl_by_line[p], prev_hl[p]) do
        p = p + 1
      end
      local s = 0
      local max_s = min_n - p
      while s < max_s
        and lines[n_new - s] == prev_lines[n_old - s]
        and hl_list_equal(hl_by_line[n_new - 1 - s], prev_hl[n_old - 1 - s]) do
        s = s + 1
      end
      local old_end = n_old - s
      local new_end = n_new - s
      if p < old_end or p < new_end then
        vim.api.nvim_buf_clear_namespace(bufnr, NS_RENDER, p, old_end)
        local slice = {}
        for k = p + 1, new_end do
          table.insert(slice, lines[k])
        end
        vim.api.nvim_buf_set_lines(bufnr, p, old_end, false, slice)
        for l0 = p, new_end - 1 do
          apply_line_extmarks(bufnr, l0, hl_by_line[l0])
        end
      end
    end
  else
    vim.api.nvim_buf_clear_namespace(bufnr, NS_STUBS, 0, -1)
    vim.api.nvim_buf_clear_namespace(bufnr, NS_RENDER, 0, -1)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    for l0, list in pairs(hl_by_line) do
      apply_line_extmarks(bufnr, l0, list)
    end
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
    vim.api.nvim_buf_set_lines(bufnr, l0, lnr, false, { full_line })
    vim.api.nvim_buf_clear_namespace(bufnr, NS_RENDER, l0, lnr)
    local new_line_ops = {}
    for _, op in ipairs(rel_hl_ops or {}) do
      local entry = {
        line = l0,
        col = op.col,
        end_col = op.end_col,
        hl = op.hl,
        priority = op.priority or 200,
      }
      table.insert(new_line_ops, entry)
      pcall(vim.api.nvim_buf_set_extmark, bufnr, NS_RENDER, l0, op.col, {
        end_col = op.end_col,
        hl_group = op.hl,
        priority = op.priority or 200,
      })
    end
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

  apply_rendered_lines(bufnr, lines, hl_ops, state)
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
  local ov_parts = {}
  for k, v in pairs(dctx.latex_overrides or {}) do
    table.insert(ov_parts, tostring(k) .. "=" .. tostring(v))
  end
  table.sort(ov_parts)
  local dctx_sig = table.concat({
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
    tostring(dctx.font_family or ""),
    tostring(dctx.font_bold or ""),
    tostring(dctx.font_regular or ""),
    tostring(dctx.mathtext_fontset or ""),
    tostring(dctx.latex_base_factor),
    tostring(dctx.latex_default_scale),
    table.concat(ov_parts, ","),
  }, "\31")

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
      local md_key = dctx_sig .. "\0" .. tostring(math_counter.count) .. "\0" .. base_dir .. "\0" .. src
      local cached_cell = md_cell_cache[md_key]
      local cache_valid = false
      if cached_cell then
        cache_valid = true
        for _, id in ipairs(cached_cell.img_ids or {}) do
          if not graphics.is_id_alive(id) then
            cache_valid = false
            break
          end
        end
      end

      if cache_valid then
        local line_offset = #lines
        for _, ln in ipairs(cached_cell.lines) do
          table.insert(lines, ln)
        end
        for _, op in ipairs(cached_cell.hl_ops) do
          table.insert(hl_ops, {
            line = op.line + line_offset,
            col = op.col,
            end_col = op.end_col,
            hl = op.hl,
            priority = op.priority,
          })
        end
        for rel_ln, url in pairs(cached_cell.link_lines) do
          link_lines[rel_ln + line_offset] = url
        end
        for rel_ln, spans in pairs(cached_cell.link_spans) do
          link_spans[rel_ln + line_offset] = spans
        end
        for anc, rel_ln in pairs(cached_cell.anchors) do
          anchors[anc] = anchors[anc] or (rel_ln + line_offset)
        end
        for _, id in ipairs(cached_cell.img_ids or {}) do
          graphics.touch_id(bufnr, id)
        end
        math_counter.count = math_counter.count + (cached_cell.math_delta or 0)
      else
        local md_lines = (src == "") and {} or vim.split(src, "\n", { plain = true })
        local cell_lines = {}
        local cell_hl_ops = {}
        local cell_link_lines = {}
        local cell_link_spans = {}
        local cell_anchors = {}
        local line_offset = #lines
        local pending_before = #dctx.pending_driver_blocks
        local math_before = math_counter.count

        local used_ids = graphics.capture_ids(bufnr, function()
          markdown.render(md_lines, {
            bufnr = bufnr,
            base_dir = base_dir,
            base_line_offset = line_offset,
            width = box_width,
            max_image_rows = max_img_rows,
            lines = cell_lines,
            hl_ops = cell_hl_ops,
            link_lines = cell_link_lines,
            link_spans = cell_link_spans,
            anchors = cell_anchors,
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
        end)

        for _, ln in ipairs(cell_lines) do
          table.insert(lines, ln)
        end
        for _, op in ipairs(cell_hl_ops) do
          table.insert(hl_ops, {
            line = op.line + line_offset,
            col = op.col,
            end_col = op.end_col,
            hl = op.hl,
            priority = op.priority,
          })
        end
        for rel_ln, url in pairs(cell_link_lines) do
          link_lines[rel_ln + line_offset] = url
        end
        for rel_ln, spans in pairs(cell_link_spans) do
          link_spans[rel_ln + line_offset] = spans
        end
        for anc, rel_ln in pairs(cell_anchors) do
          anchors[anc] = anchors[anc] or (rel_ln + line_offset)
        end

        if #dctx.pending_driver_blocks == pending_before then
          put_md_cell_cache(md_key, {
            lines = cell_lines,
            hl_ops = cell_hl_ops,
            link_lines = cell_link_lines,
            link_spans = cell_link_spans,
            anchors = cell_anchors,
            img_ids = used_ids,
            math_delta = math_counter.count - math_before,
          })
        end
      end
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

  apply_rendered_lines(bufnr, lines, hl_ops, state)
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
  vim.api.nvim_buf_clear_namespace(bufnr, NS_PLAINTEXT_HL, 0, -1)
end

return M
