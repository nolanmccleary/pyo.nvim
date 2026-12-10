-- View-only rendered mode (boxed code cells with Python Treesitter syntax,
-- formatted markdown cells, Kitty Unicode-placeholder figures, and interactive
-- widgets) plus compact plaintext virtual-line stubs.

local graphics = require("pyo.graphics")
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

  set_default("PyoMdH1", { link = "Title" })
  set_default("PyoMdH2", { link = "Statement" })
  set_default("PyoMdH3", { link = "Type" })
  set_default("PyoMdH4", { link = "Identifier" })
  set_default("PyoMdCode", { link = "String" })
  set_default("PyoMdBold", { bold = true })
  set_default("PyoMdQuote", { link = "Comment" })
  set_default("PyoMdRule", { link = "NonText" })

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
  local ranges = state.cell_ranges or {}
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
            local preview = lines[1]:sub(1, 60)
            local suffix = (#lines > 1) and string.format(" (+%d lines)", #lines - 1) or ""
            table.insert(vlines, { { string.format("  ▸ [%s] %s%s", out.name or "out", preview, suffix), "PyoStub" } })
          end
        elseif ot == "error" then
          table.insert(vlines, {
            { string.format("  ▸ [error] %s: %s", out.ename or "Error", out.evalue or ""), "PyoOutputError" },
          })
        elseif ot == "display_data" or ot == "execute_result" then
          local data = out.data or {}
          local wview = data["application/vnd.jupyter.widget-view+json"]
          if type(wview) == "table" and wview.model_id then
            local summary = widgets.summarize(state.filepath, wview.model_id)
            if summary == "" then
              summary = "widget"
            end
            table.insert(vlines, { { "  ▸ [widget] " .. summary, "PyoWidgetLabel" } })
          elseif data["image/png"] then
            local w, h = graphics.png_dimensions(text_from_field(data["image/png"]))
            local dims = (w and h) and string.format(" %dx%d", w, h) or ""
            table.insert(vlines, { { "  ▸ [figure] image/png" .. dims, "PyoStub" } })
          elseif data["text/plain"] then
            local txt = sanitize_line(text_from_field(data["text/plain"])):gsub("\n+$", "")
            local first = (txt:match("^[^\n]*") or ""):sub(1, 60)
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

local function apply_treesitter_hl(code_src, lang, line_offset, col_offset, hl_ops)
  if not code_src or code_src == "" then
    return
  end
  local ok_parser, parser = pcall(vim.treesitter.get_string_parser, code_src, lang)
  if not ok_parser or not parser then
    return
  end
  local ok_query, query = pcall(vim.treesitter.query.get, lang, "highlights")
  if not ok_query or not query then
    return
  end

  local trees = parser:parse()
  if not trees or not trees[1] then
    return
  end
  local root = trees[1]:root()
  local code_lines = vim.split(code_src, "\n", { plain = true })

  for id, node in query:iter_captures(root, code_src, 0, -1) do
    local name = query.captures[id]
    local hl_group = "@" .. name .. "." .. lang
    local sr, sc, er, ec = node:range()
    for row = sr, er do
      local src_line = code_lines[row + 1] or ""
      local s_col = (row == sr) and sc or 0
      local e_col = (row == er) and ec or #src_line
      if e_col > s_col then
        table.insert(hl_ops, {
          line = line_offset + row,
          col = col_offset + s_col,
          end_col = col_offset + e_col,
          hl = hl_group,
        })
      end
    end
  end
end

local function render_markdown_cell(cell, lines, hl_ops, box_width)
  local src = cell.source or ""
  if src:sub(-1) == "\n" then
    src = src:sub(1, -2)
  end
  local md_lines = (src == "") and { "" } or vim.split(src, "\n", { plain = true })
  local i = 1

  while i <= #md_lines do
    local raw = md_lines[i]
    local fence_lang = raw:match("^%s*```([%w_%-]*)%s*$")
    if fence_lang ~= nil then
      local code_block = {}
      i = i + 1
      while i <= #md_lines and not md_lines[i]:match("^%s*```%s*$") do
        table.insert(code_block, md_lines[i])
        i = i + 1
      end
      local lang = (fence_lang ~= "") and fence_lang or "text"
      local label = "┌─ " .. lang .. " "
      local top = label .. string.rep("─", math.max(2, box_width - vim.fn.strdisplaywidth(label)))
      local top_idx = #lines + 1
      table.insert(lines, top)
      table.insert(hl_ops, { line = top_idx - 1, col = 0, end_col = #top, hl = "PyoBoxBorder" })

      local code_start_0 = #lines
      local code_str = table.concat(code_block, "\n")
      if #code_block == 0 then
        local idx = #lines + 1
        table.insert(lines, "│ ")
        table.insert(hl_ops, { line = idx - 1, col = 0, end_col = #"│ ", hl = "PyoBoxBorder" })
      else
        for _, cl in ipairs(code_block) do
          local idx = #lines + 1
          table.insert(lines, "│ " .. cl)
          table.insert(hl_ops, { line = idx - 1, col = 0, end_col = #"│ ", hl = "PyoBoxBorder" })
        end
        if lang ~= "text" then
          apply_treesitter_hl(code_str, lang, code_start_0, #"│ ", hl_ops)
        end
      end

      local bot = "└" .. string.rep("─", math.max(2, box_width - 1))
      local bot_idx = #lines + 1
      table.insert(lines, bot)
      table.insert(hl_ops, { line = bot_idx - 1, col = 0, end_col = #bot, hl = "PyoBoxBorder" })
    elseif raw:match("^%s*%-%-%-+%s*$") or raw:match("^%s*%*%*%*+%s*$") then
      local idx = #lines + 1
      local rule = string.rep("─", math.min(box_width, 60))
      table.insert(lines, rule)
      table.insert(hl_ops, { line = idx - 1, col = 0, end_col = #rule, hl = "PyoMdRule" })
    else
      local hashes, title = raw:match("^(#+)%s+(.*)$")
      if hashes and #hashes <= 4 then
        local lvl = #hashes
        local idx = #lines + 1
        table.insert(lines, title)
        table.insert(hl_ops, { line = idx - 1, col = 0, end_col = #title, hl = "PyoMdH" .. lvl })
        if lvl == 1 then
          local u_idx = #lines + 1
          local u = string.rep("═", math.min(box_width, math.max(8, vim.fn.strdisplaywidth(title))))
          table.insert(lines, u)
          table.insert(hl_ops, { line = u_idx - 1, col = 0, end_col = #u, hl = "PyoMdH1" })
        end
      elseif raw:match("^%s*>%s?") then
        local body = raw:gsub("^%s*>%s?", "", 1)
        local idx = #lines + 1
        local fl = "▌ " .. body
        table.insert(lines, fl)
        table.insert(hl_ops, { line = idx - 1, col = 0, end_col = #"▌ ", hl = "PyoMdQuote" })
        table.insert(hl_ops, { line = idx - 1, col = #"▌ ", end_col = #fl, hl = "PyoMdQuote" })
      elseif raw:match("^(%s*)[%-%*]%s+") then
        local indent, rest = raw:match("^(%s*)[%-%*]%s+(.*)$")
        local idx = #lines + 1
        local fl = indent .. "• " .. rest
        table.insert(lines, fl)
        table.insert(hl_ops, { line = idx - 1, col = #indent, end_col = #indent + #"•", hl = "PyoMdH2" })
      else
        local idx = #lines + 1
        table.insert(lines, raw)
        -- Inline `code` highlights
        local pos = 1
        while true do
          local s, e = raw:find("`[^`]+`", pos)
          if not s then
            break
          end
          table.insert(hl_ops, { line = idx - 1, col = s - 1, end_col = e, hl = "PyoMdCode" })
          pos = e + 1
        end
        -- Inline **bold** highlights
        pos = 1
        while true do
          local s, e = raw:find("%*%*[^%*]+%*%*", pos)
          if not s then
            break
          end
          table.insert(hl_ops, { line = idx - 1, col = s - 1, end_col = e, hl = "PyoMdBold" })
          pos = e + 1
        end
      end
    end
    i = i + 1
  end
end

--- Render full view-only notebook into bufnr.
---@param bufnr integer
---@param state table
---@param opts? table
function M.render_buffer(bufnr, state, opts)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  opts = opts or {}

  local win = vim.fn.bufwinid(bufnr)
  local win_width = (win ~= -1) and vim.api.nvim_win_get_width(win) or 88
  local box_width = math.max(40, math.min(win_width - 4, opts.cell_width or 92))
  local max_img_cols = math.max(20, math.min(box_width - 2, 84))
  local max_img_rows = opts.max_image_rows or 22

  local lines = {}
  local hl_ops = {}
  local cell_ranges = {}
  local widget_lines = {}

  local function emit_prefixed_text(text, hl)
    local clean = sanitize_line(text)
    if clean:sub(-1) == "\n" then
      clean = clean:sub(1, -2)
    end
    local parts = (clean == "") and { "" } or vim.split(clean, "\n", { plain = true })
    for _, p in ipairs(parts) do
      local idx = #lines + 1
      local fl = "  " .. p
      table.insert(lines, fl)
      if hl and #fl > 2 then
        table.insert(hl_ops, { line = idx - 1, col = 2, end_col = #fl, hl = hl })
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
        local data = out.data or {}
        local wview = data["application/vnd.jupyter.widget-view+json"]
        if type(wview) == "table" and wview.model_id then
          widgets.render_widget(state.filepath, wview.model_id, {
            lines = lines,
            hl_ops = hl_ops,
            widget_lines = widget_lines,
            max_width = box_width,
            render_outputs = emit_outputs,
          })
        elseif data["image/png"] then
          local img = graphics.transmit_png(bufnr, text_from_field(data["image/png"]), max_img_cols, max_img_rows)
          if img.supported then
            local plines = graphics.placeholder_lines(img)
            for _, pl in ipairs(plines) do
              local idx = #lines + 1
              local fl = "  " .. pl
              table.insert(lines, fl)
              table.insert(hl_ops, { line = idx - 1, col = 2, end_col = #fl, hl = img.hl })
            end
          else
            local dims = (img.width and img.height) and string.format("%dx%d", img.width, img.height) or "png"
            local stub = string.format("  ┌─ figure (%s) ─────────────────────┐", dims)
            local idx = #lines + 1
            table.insert(lines, stub)
            table.insert(hl_ops, { line = idx - 1, col = 2, end_col = #stub, hl = "PyoStub" })
          end
        elseif data["text/plain"] then
          emit_prefixed_text(text_from_field(data["text/plain"]), "PyoOutputText")
        end
      end
    end
  end

  local nb = state.nb
  for idx, cell in ipairs(nb.cells) do
    local start_line = #lines + 1

    if cell.cell_type == "code" then
      local exec_tag = cell.execution_count and string.format("In [%d]", cell.execution_count) or "In [ ]"
      local status_str = ""
      local status_hl = "PyoBoxBorder"
      if cell.status == "running" then
        status_str = " ⠋ running"
        status_hl = "PyoStatusRunning"
      elseif cell.status == "ok" then
        local ms = cell.elapsed_ms and string.format(" (%dms)", cell.elapsed_ms) or ""
        status_str = " ✓" .. ms
        status_hl = "PyoStatusOk"
      elseif cell.status == "error" then
        status_str = " ✗ error"
        status_hl = "PyoStatusError"
      end

      local left_label = string.format("╭─ [%d] python ", cell.code_num)
      local right_label = string.format(" %s%s ╮", exec_tag, status_str)
      local fill_n = math.max(2, box_width - vim.fn.strdisplaywidth(left_label) - vim.fn.strdisplaywidth(right_label))
      local top = left_label .. string.rep("─", fill_n) .. right_label
      local top_idx = #lines + 1
      table.insert(lines, top)

      -- Highlight top border pieces
      local b_num_s = #"╭─ "
      local b_num_e = b_num_s + #string.format("[%d]", cell.code_num)
      local b_lang_e = #left_label
      table.insert(hl_ops, { line = top_idx - 1, col = 0, end_col = b_num_s, hl = "PyoBoxBorder" })
      table.insert(hl_ops, { line = top_idx - 1, col = b_num_s, end_col = b_num_e, hl = "PyoCellNum" })
      table.insert(hl_ops, { line = top_idx - 1, col = b_num_e, end_col = b_lang_e, hl = "PyoCellHeader" })
      local right_byte_start = #left_label + #string.rep("─", fill_n)
      table.insert(hl_ops, { line = top_idx - 1, col = b_lang_e, end_col = right_byte_start, hl = "PyoBoxBorder" })
      if status_str ~= "" then
        local st_start = right_byte_start + #(" " .. exec_tag)
        table.insert(hl_ops, { line = top_idx - 1, col = right_byte_start, end_col = st_start, hl = "PyoStub" })
        table.insert(hl_ops, { line = top_idx - 1, col = st_start, end_col = st_start + #status_str, hl = status_hl })
        table.insert(hl_ops, { line = top_idx - 1, col = st_start + #status_str, end_col = #top, hl = "PyoBoxBorder" })
      else
        table.insert(hl_ops, { line = top_idx - 1, col = right_byte_start, end_col = #top, hl = "PyoBoxBorder" })
      end

      -- Code body with Python Treesitter syntax
      local code_src = cell.source or ""
      if code_src:sub(-1) == "\n" then
        code_src = code_src:sub(1, -2)
      end
      local code_lines = (code_src == "") and { "" } or vim.split(code_src, "\n", { plain = true })
      local code_start_0 = #lines
      for _, cl in ipairs(code_lines) do
        local cidx = #lines + 1
        table.insert(lines, "│ " .. cl)
        table.insert(hl_ops, { line = cidx - 1, col = 0, end_col = #"│ ", hl = "PyoBoxBorder" })
      end
      apply_treesitter_hl(code_src, "python", code_start_0, #"│ ", hl_ops)

      local bot = "╰" .. string.rep("─", math.max(2, box_width - 2)) .. "╯"
      local bot_idx = #lines + 1
      table.insert(lines, bot)
      table.insert(hl_ops, { line = bot_idx - 1, col = 0, end_col = #bot, hl = "PyoBoxBorder" })

      -- Outputs / figures / widgets
      if #(cell.outputs or {}) > 0 then
        emit_outputs(cell.outputs)
      end
    elseif cell.cell_type == "markdown" then
      render_markdown_cell(cell, lines, hl_ops, box_width)
    else
      local raw_src = cell.source or ""
      if raw_src:sub(-1) == "\n" then
        raw_src = raw_src:sub(1, -2)
      end
      local top = "┌─ raw " .. string.rep("─", math.max(2, box_width - 7))
      local tidx = #lines + 1
      table.insert(lines, top)
      table.insert(hl_ops, { line = tidx - 1, col = 0, end_col = #top, hl = "PyoBoxBorder" })
      for _, rl in ipairs(vim.split(raw_src, "\n", { plain = true })) do
        local ridx = #lines + 1
        table.insert(lines, "│ " .. rl)
        table.insert(hl_ops, { line = ridx - 1, col = 0, end_col = #"│ " + #rl, hl = "PyoStub" })
      end
      local bot = "└" .. string.rep("─", math.max(2, box_width - 1))
      local bidx = #lines + 1
      table.insert(lines, bot)
      table.insert(hl_ops, { line = bidx - 1, col = 0, end_col = #bot, hl = "PyoBoxBorder" })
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

  vim.bo[bufnr].modifiable = true
  vim.bo[bufnr].readonly = false
  vim.api.nvim_buf_clear_namespace(bufnr, NS_STUBS, 0, -1)
  vim.api.nvim_buf_clear_namespace(bufnr, NS_RENDER, 0, -1)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)

  for _, op in ipairs(hl_ops) do
    pcall(vim.api.nvim_buf_set_extmark, bufnr, NS_RENDER, op.line, op.col, {
      end_col = op.end_col,
      hl_group = op.hl,
      priority = 200,
    })
  end

  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true

  state.cell_ranges = cell_ranges
  state.widget_lines = widget_lines
end

function M.clear_all(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  vim.api.nvim_buf_clear_namespace(bufnr, NS_STUBS, 0, -1)
  vim.api.nvim_buf_clear_namespace(bufnr, NS_RENDER, 0, -1)
end

return M
