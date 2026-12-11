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
  local rest = line:match("^# %%%%%s+(.*)$")
  if rest ~= nil then
    return rest
  end
  return line:match("^# %%%%(%[.*)$")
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
--- Returns the still-open triple delimiter at end of line, or nil.
---@param line string
---@param open_delim string|nil
---@return string|nil
function M.scan_python_triple(line, open_delim)
  local i = 1
  local n = #line
  local delim = open_delim
  local short_q = nil

  while i <= n do
    local ch = line:sub(i, i)
    if delim then
      if ch == "\\" then
        i = i + 2
      elseif line:sub(i, i + 2) == delim then
        delim = nil
        i = i + 3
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

  return delim
end

--- Parse raw .ipynb JSON text into an in-memory notebook table.
---@param raw_text string
---@return table|nil, string|nil
function M.parse_ipynb(raw_text)
  if not raw_text or raw_text:match("^%s*$") then
    return {
      nbformat = 4,
      nbformat_minor = 5,
      metadata = vim.empty_dict(),
      indent = " ",
      cells = {},
      extra = {},
    }, nil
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
    local body_src = had_trailing_nl and norm_src:sub(1, -2) or norm_src
    table.insert(nb.cells, {
      cell_type = ctype,
      code_num = num,
      id = (type(rc.id) == "string" and rc.id ~= "") and rc.id or nil,
      metadata = type(rc.metadata) == "table" and rc.metadata or vim.empty_dict(),
      source = body_src,
      had_trailing_nl = had_trailing_nl,
      execution_count = exec_count,
      outputs = type(rc.outputs) == "table" and rc.outputs or {},
      status = "idle",
      elapsed_ms = nil,
      extra = (function()
        local ex = {}
        for k, v in pairs(rc) do
          if k ~= "cell_type" and k ~= "id" and k ~= "metadata"
            and k ~= "source" and k ~= "execution_count" and k ~= "outputs" then
            ex[k] = v
          end
        end
        return ex
      end)(),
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

--- Parse ":jr <arg>" into an ordered list of code cell numbers.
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

    if cell.cell_type == "code" then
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
      local has_dquote = src:find('"""', 1, true) ~= nil
      local has_squote = src:find("'''", 1, true) ~= nil
      if not has_dquote then
        table.insert(lines, '"""')
        for _, l in ipairs(body) do
          table.insert(lines, l)
        end
        table.insert(lines, '"""')
      elseif not has_squote then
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
            table.insert(lines, l == "" and "#" or ("# " .. l))
          end
        end
      end
    end

    local end_line = #lines
    ranges[idx] = {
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
    return ""
  end

  local trimmed = {}
  for i = s, e do
    table.insert(trimmed, raw_lines[i])
  end

  -- Case 1: triple-quoted string block """ ... """ or ''' ... '''
  if #trimmed >= 2 then
    if trimmed[1]:match('^%s*"""%s*$') and trimmed[#trimmed]:match('^%s*"""%s*$') then
      local inner = {}
      for i = 2, #trimmed - 1 do
        table.insert(inner, trimmed[i])
      end
      return table.concat(inner, "\n")
    elseif trimmed[1]:match("^%s*'''%s*$") and trimmed[#trimmed]:match("^%s*'''%s*$") then
      local inner = {}
      for i = 2, #trimmed - 1 do
        table.insert(inner, trimmed[i])
      end
      return table.concat(inner, "\n")
    end
  end
  if #trimmed == 1 then
    local single = trimmed[1]:match('^%s*"""(.*)"""%s*$') or trimmed[1]:match("^%s*'''(.*)'''%s*$")
    if single then
      return single
    end
  end

  -- Case 2: # prefixed comment block
  local all_comments = true
  for _, l in ipairs(trimmed) do
    if not l:match("^%s*#") then
      all_comments = false
      break
    end
  end
  if all_comments then
    local inner = {}
    for _, l in ipairs(trimmed) do
      local stripped = l:gsub("^%s*# ?", "", 1)
      table.insert(inner, stripped)
    end
    return table.concat(inner, "\n")
  end

  return table.concat(trimmed, "\n")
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
  local uv = vim.uv or vim.loop
  while true do
    _cell_id_seq = _cell_id_seq + 1
    local t = (uv and uv.hrtime and math.floor(uv.hrtime() / 1000)) or os.time()
    local p1 = (t + _cell_id_seq * 7919) % 0x10000
    local p2 = (math.random(0, 0xffff) + _cell_id_seq * 65521) % 0x10000
    local cand = string.format("%04x%04x", p1, p2)
    if not used_ids[cand] then
      used_ids[cand] = true
      return cand
    end
  end
end

--- Parse plaintext buffer lines back into nb.cells, preserving existing cell
--- metadata, ids, outputs, execution counts, and widget state where matched.
function M.from_plaintext(nb, lines)
  local old_code_by_num = {}
  local old_code_ordered = {}
  local old_noncode = {}
  local used_ids = {}
  for _, c in ipairs(nb.cells or {}) do
    if c.id and c.id ~= "" then
      used_ids[c.id] = true
    end
    if c.cell_type == "code" and c.code_num then
      old_code_by_num[c.code_num] = c
      table.insert(old_code_ordered, c)
    elseif c.cell_type == "code" then
      table.insert(old_code_ordered, c)
    else
      table.insert(old_noncode, c)
    end
  end

  local parsed = {}
  local current = nil

  local function flush_current(has_next)
    if not current then
      return
    end
    local src
    local last_nonblank = current.start_line
    for idx_r = #current.raw_lines, 1, -1 do
      if not current.raw_lines[idx_r]:match("^%s*$") then
        last_nonblank = current.body_start_offset + idx_r
        break
      end
    end
    if current.cell_type == "code" then
      src = join_code_body(current.raw_lines, has_next)
    else
      src = decode_noncode_body(current.raw_lines)
    end
    table.insert(parsed, {
      cell_type = current.cell_type,
      hint_num = current.hint_num,
      source = src,
      start_line = current.start_line,
      end_line = math.max(current.start_line, last_nonblank),
    })
  end

  for lnum, line in ipairs(lines) do
    local inside_triple = current and (
      (current.cell_type ~= "code" and current.in_triple ~= nil)
      or (current.cell_type == "code" and current.py_triple ~= nil)
    )
    local rest = (not inside_triple) and M.match_cell_header(line) or nil
    if rest ~= nil then
      flush_current(true)
      local lower = rest:lower()
      local ctype = "code"
      local hint_num = nil
      if lower:match("^%[markdown%]") or lower:match("^%[md%]") then
        ctype = "markdown"
      elseif lower:match("^%[raw%]") then
        ctype = "raw"
      else
        local num_str = rest:match("^%[(%d+)%]")
        if num_str then
          hint_num = tonumber(num_str)
        end
      end
      current = {
        cell_type = ctype,
        hint_num = hint_num,
        raw_lines = {},
        start_line = lnum,
        body_start_offset = lnum,
        in_triple = nil,
        py_triple = nil,
      }
    else
      if not current then
        if not line:match("^%s*$") then
          current = {
            cell_type = "code",
            hint_num = nil,
            raw_lines = { line },
            start_line = lnum,
            body_start_offset = lnum - 1,
            in_triple = nil,
            py_triple = M.scan_python_triple(line, nil),
          }
        end
      else
        if current.cell_type ~= "code" then
          local q3 = line:match('^%s*(""")%s*$') or line:match("^%s*(''')%s*$")
          if q3 then
            if current.in_triple == q3 then
              current.in_triple = nil
            elseif not current.in_triple then
              -- Only open triple-quote block before non-blank content starts
              local only_blank = true
              for _, prev_l in ipairs(current.raw_lines) do
                if not prev_l:match("^%s*$") then
                  only_blank = false
                  break
                end
              end
              if only_blank then
                current.in_triple = q3
              end
            end
          end
        else
          current.py_triple = M.scan_python_triple(line, current.py_triple)
        end
        table.insert(current.raw_lines, line)
      end
    end
  end
  flush_current(false)

  local matched = {}
  local used_old_code = {}
  local used_old_noncode = {}

  local function same_source(a, b)
    return (a or ""):gsub("\n+$", "") == (b or ""):gsub("\n+$", "")
  end

  -- Pass 1a (code): reserve explicit # %% [N] hints with exact source match first.
  for i, item in ipairs(parsed) do
    if item.cell_type == "code" and item.hint_num then
      local cand = old_code_by_num[item.hint_num]
      if cand and not used_old_code[cand] and same_source(cand.source, item.source) then
        matched[i] = cand
        used_old_code[cand] = true
      end
    end
  end

  -- Pass 1b (code): reserve remaining explicit # %% [N] hints (edited existing cells).
  for i, item in ipairs(parsed) do
    if item.cell_type == "code" and not matched[i] and item.hint_num then
      local cand = old_code_by_num[item.hint_num]
      if cand and not used_old_code[cand] then
        matched[i] = cand
        used_old_code[cand] = true
      end
    end
  end

  -- Pass 2 (code): unnumbered # %% cells match unused old code cells only by exact source
  -- so inserted unnumbered cells never steal outputs/metadata from later cells.
  for i, item in ipairs(parsed) do
    if item.cell_type == "code" and not matched[i] then
      for _, cand in ipairs(old_code_ordered) do
        if not used_old_code[cand] and same_source(cand.source, item.source) then
          matched[i] = cand
          used_old_code[cand] = true
          break
        end
      end
    end
  end

  -- Pass 1 (non-code): match exact (cell_type, source) before positional fallback.
  for i, item in ipairs(parsed) do
    if item.cell_type ~= "code" then
      for k, cand in ipairs(old_noncode) do
        if not used_old_noncode[k] and cand.cell_type == item.cell_type and same_source(cand.source, item.source) then
          matched[i] = cand
          used_old_noncode[k] = true
          break
        end
      end
    end
  end

  -- Pass 2 (non-code): pair remaining unmatched non-code items only when there are at least
  -- as many unused old cells of that type (prevents inserted cells from stealing metadata/ids).
  local unmatched_noncode = {}
  local unused_noncode = {}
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
    if item.cell_type ~= "code" and not matched[i] then
      local ctype = item.cell_type
      if (unmatched_noncode[ctype] or 0) <= (unused_noncode[ctype] or 0) then
        for k, cand in ipairs(old_noncode) do
          if not used_old_noncode[k] and cand.cell_type == ctype then
            matched[i] = cand
            used_old_noncode[k] = true
            break
          end
        end
      end
    end
  end

  local new_cells = {}
  local ranges = {}
  local code_seq = 0
  local need_cell_id = (nb.nbformat or 4) > 4 or ((nb.nbformat or 4) == 4 and (nb.nbformat_minor or 5) >= 5)

  for i, item in ipairs(parsed) do
    local prev = matched[i]
    local cell
    if item.cell_type == "code" then
      code_seq = code_seq + 1
      if prev then
        cell = prev
        if item.source == "" and prev.source ~= "" then
          cell.had_trailing_nl = false
        end
        cell.source = item.source
      else
        cell = {
          cell_type = "code",
          id = need_cell_id and generate_cell_id(used_ids) or nil,
          metadata = vim.empty_dict(),
          source = item.source,
          execution_count = nil,
          outputs = {},
          status = "idle",
          elapsed_ms = nil,
          extra = {},
        }
      end
      cell.code_num = code_seq
    else
      if prev and prev.cell_type == item.cell_type then
        cell = prev
        if item.source == "" and prev.source ~= "" then
          cell.had_trailing_nl = false
        end
        cell.source = item.source
      else
        cell = {
          cell_type = item.cell_type,
          code_num = nil,
          id = need_cell_id and generate_cell_id(used_ids) or nil,
          metadata = vim.empty_dict(),
          source = item.source,
          outputs = {},
          status = "idle",
          extra = {},
        }
      end
      cell.code_num = nil
    end
    table.insert(new_cells, cell)
    ranges[i] = {
      start_line = item.start_line,
      end_line = item.end_line,
      cell_idx = i,
      code_num = cell.code_num,
    }
  end

  nb.cells = new_cells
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

local function is_array(t)
  local count = 0
  local max_k = 0
  for k, _ in pairs(t) do
    if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
      return false
    end
    if k > max_k then
      max_k = k
    end
    count = count + 1
  end
  if count == 0 then
    return nil -- ambiguous empty table
  end
  return max_k == count
end

local EMPTY_DICT_MT = getmetatable(vim.empty_dict())

-- Keys known to hold JSON arrays or dicts when empty in Lua-constructed tables.
-- Tables decoded via vim.json.decode keep EMPTY_DICT_MT for {} and nil metatable for [].
local ARRAY_KEYS = {
  cells = true,
  outputs = true,
  source = true,
  traceback = true,
  tags = true,
}

local DICT_KEYS = {
  metadata = true,
  data = true,
  state = true,
  kernelspec = true,
  language_info = true,
  execution = true,
}

local function encode_value(val, indent_unit, level, key_hint, ordered_keys)
  if val == nil or val == vim.NIL then
    return "null"
  end
  local tv = type(val)
  if tv == "boolean" then
    return val and "true" or "false"
  elseif tv == "number" then
    if val ~= val or val == math.huge or val == -math.huge then
      return "null"
    end
    return tostring(val)
  elseif tv == "string" then
    return encode_string(val)
  elseif tv ~= "table" then
    return encode_string(tostring(val))
  end

  local arr = is_array(val)
  if arr == nil then
    if EMPTY_DICT_MT and getmetatable(val) == EMPTY_DICT_MT then
      return "{}"
    elseif ARRAY_KEYS[key_hint] then
      return "[]"
    elseif DICT_KEYS[key_hint] then
      return "{}"
    end
    return "[]"
  end

  local pad_in = string.rep(indent_unit, level + 1)
  local pad_out = string.rep(indent_unit, level)

  if arr then
    local parts = {}
    for i = 1, #val do
      table.insert(parts, pad_in .. encode_value(val[i], indent_unit, level + 1, nil, nil))
    end
    return "[\n" .. table.concat(parts, ",\n") .. "\n" .. pad_out .. "]"
  end

  local keys = {}
  local seen = {}
  if ordered_keys then
    for _, k in ipairs(ordered_keys) do
      if val[k] ~= nil then
        table.insert(keys, k)
        seen[k] = true
      end
    end
  end
  local rest = {}
  for k, _ in pairs(val) do
    if not seen[k] then
      table.insert(rest, k)
    end
  end
  table.sort(rest, function(a, b)
    return tostring(a) < tostring(b)
  end)
  for _, k in ipairs(rest) do
    table.insert(keys, k)
  end

  local parts = {}
  for _, k in ipairs(keys) do
    local v = val[k]
    local k_str = tostring(k)
    table.insert(
      parts,
      pad_in .. encode_string(k_str) .. ": " .. encode_value(v, indent_unit, level + 1, k_str, nil)
    )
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
    if i < #parts or had_trailing_nl then
      out[i] = parts[i] .. "\n"
    else
      out[i] = parts[i]
    end
  end
  return out
end

local CELL_KEY_ORDER = { "cell_type", "execution_count", "id", "metadata", "outputs", "source" }

--- Serialize in-memory notebook back to nbformat v4 JSON string.
---@param nb table
---@return string
function M.serialize_ipynb(nb)
  local indent_unit = nb.indent or " "
  local raw_cells = {}

  for _, cell in ipairs(nb.cells or {}) do
    local obj = {
      cell_type = cell.cell_type,
      metadata = cell.metadata or vim.empty_dict(),
      source = source_to_json_lines(cell.source or "", cell.had_trailing_nl),
    }
    if cell.id ~= nil then
      obj.id = cell.id
    end
    if cell.cell_type == "code" then
      obj.execution_count = cell.execution_count ~= nil and cell.execution_count or vim.NIL
      obj.outputs = cell.outputs or {}
    end
    if cell.extra then
      for k, v in pairs(cell.extra) do
        if obj[k] == nil then
          obj[k] = v
        end
      end
    end
    table.insert(raw_cells, obj)
  end

  -- Encode cells manually with CELL_KEY_ORDER so key order is canonical
  local pad1 = indent_unit
  local pad2 = string.rep(indent_unit, 2)
  local cell_strs = {}
  for _, c in ipairs(raw_cells) do
    table.insert(cell_strs, pad2 .. encode_value(c, indent_unit, 2, nil, CELL_KEY_ORDER))
  end
  local cells_json
  if #cell_strs == 0 then
    cells_json = "[]"
  else
    cells_json = "[\n" .. table.concat(cell_strs, ",\n") .. "\n" .. pad1 .. "]"
  end

  local root_parts = {}
  table.insert(root_parts, pad1 .. '"cells": ' .. cells_json)
  table.insert(root_parts, pad1 .. '"metadata": ' .. encode_value(nb.metadata or {}, indent_unit, 1, "metadata", nil))
  table.insert(root_parts, pad1 .. '"nbformat": ' .. tostring(nb.nbformat or 4))
  table.insert(root_parts, pad1 .. '"nbformat_minor": ' .. tostring(nb.nbformat_minor or 5))
  if type(nb.extra) == "table" then
    local extra_keys = {}
    for k in pairs(nb.extra) do
      table.insert(extra_keys, k)
    end
    table.sort(extra_keys)
    for _, k in ipairs(extra_keys) do
      table.insert(
        root_parts,
        pad1 .. vim.json.encode(tostring(k)) .. ": " .. encode_value(nb.extra[k], indent_unit, 1, k, nil)
      )
    end
  end

  return "{\n" .. table.concat(root_parts, ",\n") .. "\n}\n"
end

return M
