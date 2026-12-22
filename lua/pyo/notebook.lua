-- Pure-Lua .ipynb parser, plaintext percent-format codec, cell numbering, and
-- deterministic JSON serializer. Zero external tools and zero shadow files.

local M = {}

local function normalize_source(src)
  local s = ""
  if type(src) == "string" then
    s = src
  elseif type(src) == "table" then
    s = table.concat(src, "")
  end
  return (s:gsub("\r\n", "\n"):gsub("\r", "\n"))
end

local function detect_indent(raw_text)
  for line in raw_text:gmatch("[^\r\n]+") do
    local ws = line:match("^( +)\"")
    if ws and #ws >= 1 and #ws <= 4 then
      return ws
    end
  end
  return " "
end

--- Match a percent-format cell header (`# %%`, `# %% [1]`, `# %% [markdown]`, etc.).
--- Rejects Python/IPython magics commented out as `# %%timeit` or `# %%bash`.
---@param line string
---@return string|nil
function M.match_cell_header(line)
  if type(line) ~= "string" then
    return nil
  end
  if line == "# %%" then
    return ""
  end
  return line:match("^# %%%%%s+(.*)$") or line:match("^# %%%%(%[.*)$")
end

--- Classify a percent-format cell header into (cell_type, hint_num) or (nil, nil).
---@param line string
---@return string|nil, integer|nil
function M.parse_cell_header(line)
  local rest = M.match_cell_header(line)
  if rest == nil then
    return nil, nil
  end
  local lower = rest:lower()
  if lower:match("^%[markdown%]") or lower:match("^%[md%]") then
    return "markdown", nil
  elseif lower:match("^%[raw%]") then
    return "raw", nil
  end
  return "code", tonumber(rest:match("^%[(%d+)%]"))
end

--- Step triple-quote delimiter state inside a non-code (# %% [markdown] / [raw]) cell.
--- Sets has_nonblank = true on both open and close so a second delimiter never reopens.
---@param line string
---@param in_triple string|nil
---@param has_nonblank boolean
---@return string|nil, boolean, boolean
function M.step_md_triple(line, in_triple, has_nonblank)
  local q3 = line:match('^(""")%s*$') or line:match("^(''')%s*$")
  if q3 then
    if in_triple == q3 then
      return nil, true, true
    elseif not in_triple and not has_nonblank then
      return q3, true, true
    end
    return in_triple, true, false
  end
  if not in_triple and not line:match("^%s*$") then
    has_nonblank = true
  end
  return in_triple, has_nonblank, false
end

local uv = vim.uv

--- Create a stateful line scanner tracking percent cell headers and triple quotes.
---@return table
function M.new_line_scanner()
  local st = { cell_type = "code", in_md_triple = nil, md_has_nonblank = false, py_triple = nil, py_short_q = nil }
  function st.reset(ctype)
    st.cell_type = ctype or "code"
    st.in_md_triple = nil
    st.md_has_nonblank = false
    st.py_triple = nil
    st.py_short_q = nil
  end
  function st.header_or_triple(line)
    local inside = (st.cell_type ~= "code" and st.in_md_triple ~= nil)
      or (st.cell_type == "code" and (st.py_triple ~= nil or st.py_short_q ~= nil))
    if not inside then
      local ctype, hint_num = M.parse_cell_header(line)
      if ctype ~= nil then
        st.reset(ctype)
        return ctype, hint_num
      end
    end
    return nil, nil
  end
  function st.step_md(line)
    local is_delim
    st.in_md_triple, st.md_has_nonblank, is_delim = M.step_md_triple(line, st.in_md_triple, st.md_has_nonblank)
    return is_delim
  end
  function st.step_py(line)
    st.py_triple, st.py_short_q = M.scan_python_triple(line, st.py_triple, st.py_short_q)
    return st.py_triple
  end
  return st
end

--- Create a fresh empty nbformat v4 notebook table.
---@return table
function M.new()
  return {
    nbformat = 4,
    nbformat_minor = 5,
    metadata = vim.empty_dict(),
    indent = " ",
    cells = {},
    extra = {},
  }
end

local function opt_number(v, default_val)
  if type(v) == "number" then
    return v
  end
  if v == nil or v == vim.NIL then
    return default_val
  end
  return tonumber(v) or default_val
end

--- Scan a Python source line tracking triple-quoted string delimiters (''' or """).
--- Ignores delimiters inside # comments or single/double short string literals.
--- Returns the still-open triple delimiter at end of line, or nil, plus open short quote if line-continued.
---@param line string
---@param open_delim string|nil
---@param open_short_q string|nil
---@return string|nil, string|nil
function M.scan_python_triple(line, open_delim, open_short_q)
  local i = 1
  local n = #line
  local delim = open_delim
  local short_q = open_short_q

  while i <= n do
    local ch = line:sub(i, i)
    if delim then
      if ch == "\\" then
        i = i + 2
      elseif line:sub(i, i + 2) == delim then
        local q = delim:sub(1, 1)
        local run = 3
        while i + run <= n and line:sub(i + run, i + run) == q do
          run = run + 1
        end
        delim = nil
        if run == 4 or run == 5 then
          i = i + run
        else
          i = i + 3
        end
      else
        i = i + 1
      end
    elseif short_q then
      if ch == "\\" then
        i = i + 2
      elseif ch == short_q then
        short_q = nil
        i = i + 1
      else
        i = i + 1
      end
    else
      if ch == "#" then
        break
      elseif line:sub(i, i + 2) == '"""' or line:sub(i, i + 2) == "'''" then
        delim = line:sub(i, i + 2)
        i = i + 3
      elseif ch == '"' or ch == "'" then
        short_q = ch
        i = i + 1
      else
        i = i + 1
      end
    end
  end

  local cont_short = nil
  if short_q then
    local bs = 0
    for k = n, 1, -1 do
      if line:sub(k, k) == "\\" then
        bs = bs + 1
      else
        break
      end
    end
    if bs % 2 == 1 then
      cont_short = short_q
    end
  end

  return delim, cont_short
end

--- Parse raw .ipynb JSON text into an in-memory notebook table.
---@param raw_text string
---@return table|nil, string|nil
function M.parse_ipynb(raw_text)
  if type(raw_text) == "string" and raw_text:sub(1, 3) == "\239\187\191" then
    raw_text = raw_text:sub(4)
  end
  if not raw_text or raw_text:match("^%s*$") then
    return M.new(), nil
  end

  local ok, decoded = pcall(vim.json.decode, raw_text)
  if not ok or type(decoded) ~= "table" then
    return nil, "Failed to parse .ipynb JSON: " .. tostring(decoded)
  end
  if decoded[1] ~= nil or raw_text:match("^%s*%[") ~= nil then
    return nil, "Invalid .ipynb file: top-level JSON must be an object, not an array."
  end

  local nbformat_num = tonumber(decoded.nbformat)
  if (nbformat_num and nbformat_num < 4) or (type(decoded.worksheets) == "table" and type(decoded.cells) ~= "table") then
    return nil, string.format(
      "Unsupported nbformat v%s notebook%s. Please upgrade this notebook to nbformat v4 first (e.g. `jupyter nbconvert --to notebook --nbformat 4 --inplace <file.ipynb>`).",
      tostring(decoded.nbformat or "3"),
      type(decoded.worksheets) == "table" and " (legacy 'worksheets' structure)" or ""
    )
  end

  if decoded.cells ~= nil and type(decoded.cells) ~= "table" then
    return nil, "Invalid .ipynb file: 'cells' must be a JSON array."
  end

  local extra = {}
  for k, v in pairs(decoded) do
    if k ~= "cells" and k ~= "metadata" and k ~= "nbformat" and k ~= "nbformat_minor" then
      extra[k] = v
    end
  end

  local nb = {
    nbformat = opt_number(decoded.nbformat, 4),
    nbformat_minor = opt_number(decoded.nbformat_minor, 5),
    metadata = type(decoded.metadata) == "table" and decoded.metadata or vim.empty_dict(),
    indent = detect_indent(raw_text),
    cells = {},
    extra = extra,
  }

  local raw_cells = type(decoded.cells) == "table" and decoded.cells or {}
  local code_num = 0
  for _, rc in ipairs(raw_cells) do
    if type(rc) == "table" then
      local ctype = (type(rc.cell_type) == "string" and rc.cell_type ~= "") and rc.cell_type or "code"
      local num = nil
      if ctype == "code" then
        code_num = code_num + 1
        num = code_num
      end

      local exec_count = rc.execution_count
      if exec_count == nil or exec_count == vim.NIL then
        exec_count = nil
      end

      local norm_src = normalize_source(rc.source)
      local had_trailing_nl = (norm_src:sub(-1) == "\n")
      local ex = {}
      for k, v in pairs(rc) do
        if k ~= "cell_type" and k ~= "id" and k ~= "metadata"
          and k ~= "source" and k ~= "execution_count" and k ~= "outputs" then
          ex[k] = v
        end
      end
      table.insert(nb.cells, {
        cell_type = ctype,
        code_num = num,
        id = (type(rc.id) == "string" and rc.id ~= "") and rc.id or nil,
        metadata = type(rc.metadata) == "table" and rc.metadata or vim.empty_dict(),
        source = had_trailing_nl and norm_src:sub(1, -2) or norm_src,
        had_trailing_nl = had_trailing_nl,
        execution_count = exec_count,
        outputs = type(rc.outputs) == "table" and rc.outputs or {},
        status = "idle",
        elapsed_ms = nil,
        extra = ex,
      })
    end
  end

  return nb, nil
end

--- Return total number of code cells in notebook.
function M.code_cell_count(nb)
  local n = 0
  for _, cell in ipairs(nb.cells or {}) do
    if cell.cell_type == "code" then
      n = n + 1
    end
  end
  return n
end

--- Reassign sequential 1..N code_num to code cells only (markdown/raw stay nil).
function M.renumber(nb)
  local n = 0
  for _, cell in ipairs(nb.cells or {}) do
    if cell.cell_type == "code" then
      n = n + 1
      cell.code_num = n
    else
      cell.code_num = nil
    end
  end
end

--- Find code cell by 1-indexed code cell number.
---@return table|nil, integer|nil
function M.get_code_cell(nb, code_num)
  for idx, cell in ipairs(nb.cells or {}) do
    if cell.cell_type == "code" and cell.code_num == code_num then
      return cell, idx
    end
  end
  return nil, nil
end

--- Parse ":Jr <arg>" into an ordered list of code cell numbers.
--- Fails if any cell in the range is out of bounds [1..max_code_cells].
---@param arg string
---@param max_code_cells integer
---@return integer[]|nil, string|nil
function M.parse_range(arg, max_code_cells)
  local s = vim.trim(tostring(arg or ""))
  if s == "" then
    return nil, "pyo: :Jr requires a cell number or range (e.g. :Jr 1, :Jr 1-3, :Jr 3-1)"
  end
  if max_code_cells <= 0 then
    return nil, "pyo: notebook has no code cells"
  end

  local single = s:match("^(%d+)$")
  if single then
    local n = tonumber(single)
    if not n or n < 1 or n > max_code_cells then
      return nil, string.format(
        "pyo: cell %s out of range (notebook has %d code cell%s)",
        single, max_code_cells, max_code_cells == 1 and "" or "s"
      )
    end
    return { n }, nil
  end

  local a_str, b_str = s:match("^(%d+)%s*%-%s*(%d+)$")
  if a_str and b_str then
    local a = tonumber(a_str)
    local b = tonumber(b_str)
    if not a or not b or a < 1 or a > max_code_cells or b < 1 or b > max_code_cells then
      return nil, string.format(
        "pyo: range %s out of range (valid code cells: 1-%d)",
        s, max_code_cells
      )
    end
    local out = {}
    local step = (a <= b) and 1 or -1
    for i = a, b, step do
      table.insert(out, i)
    end
    return out, nil
  end

  return nil, string.format("pyo: invalid cell range '%s' (expected N or A-B)", s)
end

--- Convert notebook to editable plaintext lines (valid Python with # %% headers).
---@return string[], table[] cell_ranges (1-indexed start_line, end_line per cell)
function M.to_plaintext(nb)
  local lines = {}
  local ranges = {}

  for idx, cell in ipairs(nb.cells) do
    local start_line = #lines + 1
    local src = cell.source or ""
    local body = (src == "" and not cell.had_trailing_nl) and {} or vim.split(src, "\n", { plain = true })
    local content_start_line = start_line + 1

    if cell.cell_type == "code" then
      cell._last_hint_num = cell.code_num
      table.insert(lines, string.format("# %%%% [%d]", cell.code_num))
      if #body == 0 then
        table.insert(lines, "")
      else
        for _, l in ipairs(body) do
          table.insert(lines, l)
        end
      end
    else
      local tag = (cell.cell_type == "markdown") and "markdown" or "raw"
      table.insert(lines, string.format("# %%%% [%s]", tag))
      local has_dquote, has_squote = false, false
      for _, l in ipairs(body) do
        if l:match('^"""%s*$') then
          has_dquote = true
        elseif l:match("^'''%s*$") then
          has_squote = true
        end
      end
      if not has_dquote then
        content_start_line = start_line + 2
        table.insert(lines, '"""')
        for _, l in ipairs(body) do
          table.insert(lines, l)
        end
        table.insert(lines, '"""')
      elseif not has_squote then
        content_start_line = start_line + 2
        table.insert(lines, "'''")
        for _, l in ipairs(body) do
          table.insert(lines, l)
        end
        table.insert(lines, "'''")
      else
        if #body == 0 then
          table.insert(lines, "# ")
        else
          for _, l in ipairs(body) do
            if l == "" then
              table.insert(lines, "#")
            elseif l:match("^%%%%") then
              table.insert(lines, "#  " .. l)
            else
              table.insert(lines, "# " .. l)
            end
          end
        end
      end
    end

    local end_line = #lines
    ranges[idx] = {
      start_line = start_line,
      body_start_line = start_line + 1,
      content_start_line = content_start_line,
      end_line = end_line,
      cell_idx = idx,
      code_num = cell.code_num,
    }

    if idx < #nb.cells then
      table.insert(lines, "")
    end
  end

  if #lines == 0 then
    lines = { "" }
  end
  return lines, ranges
end

local function decode_noncode_body(raw_lines)
  -- Trim leading/trailing empty lines
  local s = 1
  local e = #raw_lines
  while s <= e and raw_lines[s]:match("^%s*$") do
    s = s + 1
  end
  while e >= s and raw_lines[e]:match("^%s*$") do
    e = e - 1
  end
  if s > e then
    return "", 1
  end

  local trimmed = {}
  for i = s, e do
    table.insert(trimmed, raw_lines[i])
  end

  -- Case 1: triple-quoted string block """ ... """ or ''' ... '''
  if #trimmed >= 2 then
    if trimmed[1]:match('^"""%s*$') and trimmed[#trimmed]:match('^"""%s*$') then
      local inner = {}
      for i = 2, #trimmed - 1 do
        table.insert(inner, trimmed[i])
      end
      return table.concat(inner, "\n"), s + 1
    elseif trimmed[1]:match("^'''%s*$") and trimmed[#trimmed]:match("^'''%s*$") then
      local inner = {}
      for i = 2, #trimmed - 1 do
        table.insert(inner, trimmed[i])
      end
      return table.concat(inner, "\n"), s + 1
    end
  end
  if #trimmed == 1 then
    local single = trimmed[1]:match('^%s*"""(.*)"""%s*$') or trimmed[1]:match("^%s*'''(.*)'''%s*$")
    if single then
      return single, s
    end
  end

  -- Case 2: # prefixed comment block (ignores ## unquoted headings; allows blank lines)
  local all_comments, has_comment = true, false
  for _, l in ipairs(trimmed) do
    if l ~= "" then
      if l:match("^%s*#$") or l:match("^%s*# ") then
        has_comment = true
      else
        all_comments = false
        break
      end
    end
  end
  if all_comments and has_comment then
    local inner = {}
    for _, l in ipairs(trimmed) do
      if l == "" then
        table.insert(inner, "")
      elseif l:match("^%s*#  %%%%") then
        table.insert(inner, (l:gsub("^%s*#  (%%%%)", "%1", 1)))
      else
        table.insert(inner, (l:gsub("^%s*# ?", "", 1)))
      end
    end
    return table.concat(inner, "\n"), s
  end

  return table.concat(trimmed, "\n"), s
end

local function join_code_body(arr, strip_separator)
  local n = #arr
  if strip_separator and n > 0 and arr[n] == "" then
    n = n - 1
  end
  if n == 0 then
    return ""
  end
  return table.concat(arr, "\n", 1, n)
end

local _cell_id_seq = 0

local function generate_cell_id(used_ids)
  while true do
    _cell_id_seq = _cell_id_seq + 1
    local t = math.floor(uv.hrtime() / 1000)
    local p1 = (t + _cell_id_seq * 7919) % 0x10000
    local p2 = (math.random(0, 0xffff) + _cell_id_seq * 65521) % 0x10000
    local cand = string.format("%04x%04x", p1, p2)
    if not used_ids[cand] then
      used_ids[cand] = true
      return cand
    end
  end
end

local function scan_plaintext_cells(lines)
  local parsed = {}
  local scanner = M.new_line_scanner()
  local current = nil

  local function flush_current(has_next)
    if not current then
      return
    end
    local last_nonblank = current.start_line
    for idx_r = #current.raw_lines, 1, -1 do
      if not current.raw_lines[idx_r]:match("^%s*$") then
        last_nonblank = current.body_start_offset + idx_r
        break
      end
    end
    local src, content_off
    if current.cell_type == "code" then
      src = join_code_body(current.raw_lines, has_next)
      content_off = 1
    else
      src, content_off = decode_noncode_body(current.raw_lines)
    end
    table.insert(parsed, {
      cell_type = current.cell_type,
      hint_num = current.hint_num,
      source = src,
      start_line = current.start_line,
      body_start_line = current.body_start_offset + 1,
      content_start_line = current.body_start_offset + (content_off or 1),
      end_line = math.max(current.start_line, last_nonblank),
    })
  end

  for lnum, line in ipairs(lines) do
    local ctype, hint_num = scanner.header_or_triple(line)
    if ctype ~= nil then
      flush_current(true)
      current = {
        cell_type = ctype,
        hint_num = hint_num,
        raw_lines = {},
        start_line = lnum,
        body_start_offset = lnum,
      }
    elseif not current then
      if not line:match("^%s*$") then
        scanner.reset("code")
        scanner.step_py(line)
        current = {
          cell_type = "code",
          hint_num = nil,
          raw_lines = { line },
          start_line = lnum,
          body_start_offset = lnum - 1,
        }
      end
    else
      if current.cell_type ~= "code" then
        scanner.step_md(line)
      else
        scanner.step_py(line)
      end
      table.insert(current.raw_lines, line)
    end
  end
  flush_current(false)
  return parsed
end

local function same_source(a, b)
  return (a or ""):gsub("\n+$", "") == (b or ""):gsub("\n+$", "")
end

local function match_existing_cells(parsed, old_cells, deleted_cells)
  local old_code_by_num, old_code_by_hint, dup_hint = {}, {}, {}
  local old_code_ordered, old_noncode, used_ids = {}, {}, {}
  for _, c in ipairs(old_cells or {}) do
    if c.id and c.id ~= "" then
      used_ids[c.id] = true
    end
    if c.cell_type == "code" then
      if c.code_num then
        old_code_by_num[c.code_num] = c
      end
      if c._last_hint_num then
        if old_code_by_hint[c._last_hint_num] then
          dup_hint[c._last_hint_num] = true
          old_code_by_hint[c._last_hint_num] = nil
        elseif not dup_hint[c._last_hint_num] then
          old_code_by_hint[c._last_hint_num] = c
        end
      end
      table.insert(old_code_ordered, c)
    else
      table.insert(old_noncode, c)
    end
  end
  for _, c in ipairs(deleted_cells or {}) do
    if c.id and c.id ~= "" then
      used_ids[c.id] = true
    end
  end

  local matched, used_old_code, used_old_noncode, used_deleted = {}, {}, {}, {}

  -- Pass 1: exact code hint_num + exact source
  for i, item in ipairs(parsed) do
    if item.cell_type == "code" and not matched[i] and item.hint_num then
      local cand_h = old_code_by_hint[item.hint_num]
      local cand_n = old_code_by_num[item.hint_num]
      local cand = (cand_h and not used_old_code[cand_h] and same_source(cand_h.source, item.source)) and cand_h
        or (cand_n and not used_old_code[cand_n] and same_source(cand_n.source, item.source) and cand_n)
        or nil
      if cand then
        matched[i], used_old_code[cand] = cand, true
      end
    end
  end

  -- Pass 2: exact source across all remaining live cells (prevents shifted headers from stealing)
  for i, item in ipairs(parsed) do
    if item.cell_type == "code" and not matched[i] then
      for _, cand in ipairs(old_code_ordered) do
        if not used_old_code[cand] and same_source(cand.source, item.source) then
          matched[i], used_old_code[cand] = cand, true
          break
        end
      end
    elseif item.cell_type ~= "code" and not matched[i] then
      for k, cand in ipairs(old_noncode) do
        if not used_old_noncode[k] and cand.cell_type == item.cell_type and same_source(cand.source, item.source) then
          matched[i], used_old_noncode[k] = cand, true
          break
        end
      end
    end
  end

  -- Pass 3: fuzzy fallback for in-place edited live cells (code _last_hint_num/code_num, then noncode count-bounded)
  for i, item in ipairs(parsed) do
    if item.cell_type == "code" and not matched[i] and item.hint_num then
      local cand = old_code_by_hint[item.hint_num]
      if cand and not used_old_code[cand] then
        matched[i], used_old_code[cand] = cand, true
      elseif old_code_by_hint[item.hint_num] == nil and not dup_hint[item.hint_num] then
        local cand_n = old_code_by_num[item.hint_num]
        if cand_n and not used_old_code[cand_n] and (cand_n._last_hint_num == nil or cand_n._last_hint_num == item.hint_num) then
          matched[i], used_old_code[cand_n] = cand_n, true
        end
      end
    end
  end

  local unmatched_noncode, unused_noncode = {}, {}
  for i, item in ipairs(parsed) do
    if item.cell_type ~= "code" and not matched[i] then
      unmatched_noncode[item.cell_type] = (unmatched_noncode[item.cell_type] or 0) + 1
    end
  end
  for k, cand in ipairs(old_noncode) do
    if not used_old_noncode[k] then
      unused_noncode[cand.cell_type] = (unused_noncode[cand.cell_type] or 0) + 1
    end
  end
  for i, item in ipairs(parsed) do
    local ctype = item.cell_type
    if ctype ~= "code" and not matched[i] and (unmatched_noncode[ctype] or 0) <= (unused_noncode[ctype] or 0) then
      for k, cand in ipairs(old_noncode) do
        if not used_old_noncode[k] and cand.cell_type == ctype then
          matched[i], used_old_noncode[k] = cand, true
          break
        end
      end
    end
  end

  -- Pass 4: graveyard restore for undone / re-pasted deleted cells (most recent first)
  local del_list = deleted_cells or {}
  for i, item in ipairs(parsed) do
    if not matched[i] and (item.source or ""):match("%S") then
      for k = #del_list, 1, -1 do
        local cand = del_list[k]
        if not used_deleted[k] and cand.cell_type == item.cell_type and same_source(cand.source, item.source) then
          matched[i], used_deleted[k] = cand, true
          break
        end
      end
    end
  end

  local next_deleted = {}
  for k, cand in ipairs(del_list) do
    if not used_deleted[k] then
      table.insert(next_deleted, cand)
    end
  end
  local noncode_idx = 0
  for _, c in ipairs(old_cells or {}) do
    if c.cell_type == "code" then
      if not used_old_code[c] then
        table.insert(next_deleted, c)
      end
    else
      noncode_idx = noncode_idx + 1
      if not used_old_noncode[noncode_idx] then
        table.insert(next_deleted, c)
      end
    end
  end
  local cap = math.max(256, #(old_cells or {}) + 64)
  while #next_deleted > cap do
    table.remove(next_deleted, 1)
  end

  return matched, used_ids, next_deleted
end

--- Parse plaintext buffer lines back into nb.cells, preserving existing cell
--- metadata, ids, outputs, execution counts, and widget state where matched.
function M.from_plaintext(nb, lines)
  local parsed = scan_plaintext_cells(lines)
  local matched, used_ids, next_deleted = match_existing_cells(parsed, nb.cells, nb._deleted_cells)
  local new_cells, ranges, assigned_ids, code_seq = {}, {}, {}, 0
  local need_cell_id = (nb.nbformat or 4) > 4 or ((nb.nbformat or 4) == 4 and (nb.nbformat_minor or 5) >= 5)

  for i, item in ipairs(parsed) do
    local prev = matched[i]
    local is_code = (item.cell_type == "code")
    if is_code then
      code_seq = code_seq + 1
    end
    local cell
    if prev and (is_code or prev.cell_type == item.cell_type) then
      cell = prev
      if item.source == "" and prev.source ~= "" then
        cell.had_trailing_nl = false
      end
      cell.source = item.source
      if cell.id and cell.id ~= "" then
        if assigned_ids[cell.id] then
          cell.id = need_cell_id and generate_cell_id(used_ids) or nil
        end
      elseif need_cell_id then
        cell.id = generate_cell_id(used_ids)
      end
    else
      cell = {
        cell_type = item.cell_type,
        id = need_cell_id and generate_cell_id(used_ids) or nil,
        metadata = vim.empty_dict(),
        source = item.source,
        outputs = {},
        status = "idle",
        extra = {},
      }
    end
    if cell.id and cell.id ~= "" then
      assigned_ids[cell.id] = true
      used_ids[cell.id] = true
    end
    cell.code_num = is_code and code_seq or nil
    cell._last_hint_num = is_code and item.hint_num or nil
    table.insert(new_cells, cell)
    ranges[i] = {
      start_line = item.start_line,
      body_start_line = item.body_start_line,
      content_start_line = item.content_start_line,
      end_line = item.end_line,
      cell_idx = i,
      code_num = cell.code_num,
    }
  end

  nb.cells = new_cells
  nb._deleted_cells = next_deleted
  return ranges
end

-- ── Deterministic pretty JSON serializer ─────────────────────────────────────

local ESCAPE_MAP = {
  ['"'] = '\\"',
  ["\\"] = "\\\\",
  ["\b"] = "\\b",
  ["\f"] = "\\f",
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
}

local function encode_string(s)
  return '"' .. s:gsub('[%z\1-\31\\"]', function(c)
    return ESCAPE_MAP[c] or string.format("\\u%04x", string.byte(c))
  end) .. '"'
end

local EMPTY_DICT_MT = getmetatable(vim.empty_dict())
local DICT_KEYS = { metadata = true, data = true, state = true, kernelspec = true, language_info = true, execution = true }
local ROOT_KEY_ORDER = { "cells", "metadata", "nbformat", "nbformat_minor" }
local CELL_KEY_ORDER = { "cell_type", "execution_count", "id", "metadata", "outputs", "source" }

local function encode_value(val, indent_unit, level, key_hint, ordered_keys)
  if val == nil or val == vim.NIL then
    return "null"
  end
  local tv = type(val)
  if tv == "boolean" then
    return val and "true" or "false"
  elseif tv == "number" then
    return (val ~= val or val == math.huge or val == -math.huge) and "null" or tostring(val)
  elseif tv == "string" then
    return encode_string(val)
  elseif tv ~= "table" then
    return encode_string(tostring(val))
  end

  if next(val) == nil then
    return ((EMPTY_DICT_MT and getmetatable(val) == EMPTY_DICT_MT) or DICT_KEYS[key_hint]) and "{}" or "[]"
  end

  local pad_in = string.rep(indent_unit, level + 1)
  local pad_out = string.rep(indent_unit, level)

  if vim.islist(val) then
    local elem_order = (level == 1 and key_hint == "cells") and CELL_KEY_ORDER or nil
    local parts = {}
    for i = 1, #val do
      parts[i] = pad_in .. encode_value(val[i], indent_unit, level + 1, nil, elem_order)
    end
    return "[\n" .. table.concat(parts, ",\n") .. "\n" .. pad_out .. "]"
  end

  local keys, seen, rest = {}, {}, {}
  for _, k in ipairs(ordered_keys or {}) do
    if val[k] ~= nil then
      table.insert(keys, k)
      seen[k] = true
    end
  end
  for k, _ in pairs(val) do
    if not seen[k] then
      table.insert(rest, k)
    end
  end
  table.sort(rest, function(a, b) return tostring(a) < tostring(b) end)
  vim.list_extend(keys, rest)

  local parts = {}
  for _, k in ipairs(keys) do
    local k_str = tostring(k)
    table.insert(parts, pad_in .. encode_string(k_str) .. ": " .. encode_value(val[k], indent_unit, level + 1, k_str, nil))
  end
  return "{\n" .. table.concat(parts, ",\n") .. "\n" .. pad_out .. "}"
end

local function source_to_json_lines(src, had_trailing_nl)
  if type(src) == "table" then
    local joined = {}
    for _, item in ipairs(src) do
      table.insert(joined, type(item) == "string" and item or tostring(item))
    end
    src = table.concat(joined)
    if had_trailing_nl == nil and src:sub(-1) == "\n" then
      had_trailing_nl = true
      src = src:sub(1, -2)
    end
  elseif type(src) ~= "string" then
    src = src and tostring(src) or nil
  end
  if not src or (src == "" and not had_trailing_nl) then
    return {}
  end
  local parts = vim.split(src, "\n", { plain = true })
  local out = {}
  for i = 1, #parts do
    out[i] = (i < #parts or had_trailing_nl) and (parts[i] .. "\n") or parts[i]
  end
  return out
end

--- Serialize in-memory notebook back to nbformat v4 JSON string.
---@param nb table
---@return string
function M.serialize_ipynb(nb)
  local raw_cells = {}
  for _, cell in ipairs(nb.cells or {}) do
    local obj = {
      cell_type = cell.cell_type,
      metadata = cell.metadata or vim.empty_dict(),
      source = source_to_json_lines(cell.source or "", cell.had_trailing_nl),
      id = cell.id,
    }
    if cell.cell_type == "code" then
      obj.execution_count = cell.execution_count ~= nil and cell.execution_count or vim.NIL
      obj.outputs = cell.outputs or {}
    end
    for k, v in pairs(cell.extra or {}) do
      if obj[k] == nil then
        obj[k] = v
      end
    end
    table.insert(raw_cells, obj)
  end

  local root = {
    cells = raw_cells,
    metadata = nb.metadata or vim.empty_dict(),
    nbformat = nb.nbformat or 4,
    nbformat_minor = nb.nbformat_minor or 5,
  }
  for k, v in pairs(type(nb.extra) == "table" and nb.extra or {}) do
    if root[k] == nil then
      root[k] = v
    end
  end
  return encode_value(root, nb.indent or " ", 0, nil, ROOT_KEY_ORDER) .. "\n"
end

return M
