-- Pure-Lua .ipynb parser, plaintext percent-format codec, cell numbering, and
-- deterministic JSON serializer. Zero external tools and zero shadow files.

local M = {}

local function normalize_source(src)
  if type(src) == "string" then
    return src
  elseif type(src) == "table" then
    return table.concat(src, "")
  end
  return ""
end

local function split_lines_keep(s)
  if s == "" then
    return {}
  end
  local out = {}
  local idx = 1
  local len = #s
  while idx <= len do
    local nl = s:find("\n", idx, true)
    if nl then
      table.insert(out, s:sub(idx, nl - 1))
      idx = nl + 1
      if idx > len then
        -- trailing newline: represent final empty line only if needed?
        -- Actually in source lines, ["a\n", "b"] -> "a\nb" (2 lines).
        -- ["a\n"] -> "a\n" -> in buffer we keep trailing "" if raw ended with \n?
        -- Better: strip single trailing \n on display and restore or keep clean lines.
      end
    else
      table.insert(out, s:sub(idx))
      break
    end
  end
  return out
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

--- Parse raw .ipynb JSON text into an in-memory notebook table.
---@param raw_text string
---@return table|nil, string|nil
function M.parse_ipynb(raw_text)
  if not raw_text or raw_text:match("^%s*$") then
    return {
      nbformat = 4,
      nbformat_minor = 5,
      metadata = {},
      indent = " ",
      cells = {},
    }, nil
  end

  local ok, decoded = pcall(vim.json.decode, raw_text)
  if not ok or type(decoded) ~= "table" then
    return nil, "Failed to parse .ipynb JSON: " .. tostring(decoded)
  end

  local nb = {
    nbformat = decoded.nbformat or 4,
    nbformat_minor = decoded.nbformat_minor or 5,
    metadata = type(decoded.metadata) == "table" and decoded.metadata or {},
    indent = detect_indent(raw_text),
    cells = {},
  }

  local raw_cells = type(decoded.cells) == "table" and decoded.cells or {}
  local code_num = 0
  for _, rc in ipairs(raw_cells) do
    local ctype = rc.cell_type or "code"
    local num = nil
    if ctype == "code" then
      code_num = code_num + 1
      num = code_num
    end

    local exec_count = rc.execution_count
    if exec_count == nil or exec_count == vim.NIL then
      exec_count = nil
    end

    table.insert(nb.cells, {
      cell_type = ctype,
      code_num = num,
      id = rc.id,
      metadata = type(rc.metadata) == "table" and rc.metadata or {},
      source = normalize_source(rc.source),
      execution_count = exec_count,
      outputs = type(rc.outputs) == "table" and rc.outputs or {},
      status = "idle",
      elapsed_ms = nil,
      widgets = {},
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
  local s = vim.trim(arg or "")
  if s == "" then
    return nil, "pyo: :jr requires a cell number or range (e.g. :jr 1, :jr 1-3, :jr 3-1)"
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
    -- Strip single trailing newline so buffer lines match cleanly
    if src:sub(-1) == "\n" then
      src = src:sub(1, -2)
    end
    local body = (src == "") and {} or vim.split(src, "\n", { plain = true })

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
      if src:find('"""', 1, true) then
        if #body == 0 then
          table.insert(lines, "# ")
        else
          for _, l in ipairs(body) do
            table.insert(lines, l == "" and "#" or ("# " .. l))
          end
        end
      else
        table.insert(lines, '"""')
        for _, l in ipairs(body) do
          table.insert(lines, l)
        end
        table.insert(lines, '"""')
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
    lines = { "# %% [1]", "" }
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

  -- Case 1: triple-quoted string block """ ... """
  if #trimmed >= 2 and trimmed[1]:match('^%s*"""%s*$') and trimmed[#trimmed]:match('^%s*"""%s*$') then
    local inner = {}
    for i = 2, #trimmed - 1 do
      table.insert(inner, trimmed[i])
    end
    return table.concat(inner, "\n")
  end
  if #trimmed == 1 then
    local single = trimmed[1]:match('^%s*"""(.*)"""%s*$')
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

local function trim_trailing_blank_lines(arr)
  local n = #arr
  while n > 0 and arr[n] == "" do
    n = n - 1
  end
  local out = {}
  for i = 1, n do
    out[i] = arr[i]
  end
  return table.concat(out, "\n")
end

--- Parse plaintext buffer lines back into nb.cells, preserving existing cell
--- metadata, ids, outputs, execution counts, and widget state where matched.
function M.from_plaintext(nb, lines)
  local old_code_by_num = {}
  local old_noncode = {}
  for _, c in ipairs(nb.cells or {}) do
    if c.cell_type == "code" and c.code_num then
      old_code_by_num[c.code_num] = c
    else
      table.insert(old_noncode, c)
    end
  end

  local parsed = {}
  local current = nil

  local function flush_current()
    if not current then
      return
    end
    local src
    if current.cell_type == "code" then
      src = trim_trailing_blank_lines(current.raw_lines)
    else
      src = decode_noncode_body(current.raw_lines)
    end
    table.insert(parsed, {
      cell_type = current.cell_type,
      hint_num = current.hint_num,
      source = src,
    })
  end

  for _, line in ipairs(lines) do
    local rest = line:match("^# %%%%%s*(.*)$")
    if rest ~= nil then
      flush_current()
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
      }
    else
      if not current then
        if not line:match("^%s*$") then
          current = { cell_type = "code", hint_num = nil, raw_lines = { line } }
        end
      else
        table.insert(current.raw_lines, line)
      end
    end
  end
  flush_current()

  local new_cells = {}
  local used_code = {}
  local noncode_idx = 0
  local code_seq = 0

  for _, item in ipairs(parsed) do
    if item.cell_type == "code" then
      code_seq = code_seq + 1
      local prev = nil
      if item.hint_num and old_code_by_num[item.hint_num] and not used_code[item.hint_num] then
        prev = old_code_by_num[item.hint_num]
        used_code[item.hint_num] = true
      elseif old_code_by_num[code_seq] and not used_code[code_seq] then
        prev = old_code_by_num[code_seq]
        used_code[code_seq] = true
      end

      local cell
      if prev then
        cell = prev
        cell.source = item.source
      else
        cell = {
          cell_type = "code",
          metadata = {},
          source = item.source,
          execution_count = nil,
          outputs = {},
          status = "idle",
          elapsed_ms = nil,
          widgets = {},
          extra = {},
        }
      end
      cell.code_num = code_seq
      table.insert(new_cells, cell)
    else
      noncode_idx = noncode_idx + 1
      local prev = old_noncode[noncode_idx]
      local cell
      if prev and prev.cell_type == item.cell_type then
        cell = prev
        cell.source = item.source
      else
        cell = {
          cell_type = item.cell_type,
          code_num = nil,
          metadata = {},
          source = item.source,
          outputs = {},
          status = "idle",
          widgets = {},
          extra = {},
        }
      end
      cell.code_num = nil
      table.insert(new_cells, cell)
    end
  end

  nb.cells = new_cells
  M.renumber(nb)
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
  for k, _ in pairs(t) do
    if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
      return false
    end
    count = count + 1
  end
  if count == 0 then
    return nil -- ambiguous empty table
  end
  return count == #t
end

-- Keys known to hold JSON arrays when empty in Jupyter nbformat
local ARRAY_KEYS = {
  cells = true,
  outputs = true,
  source = true,
  traceback = true,
  tags = true,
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
    if ARRAY_KEYS[key_hint] then
      return "[]"
    end
    return "{}"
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
      table.insert(rest, tostring(k))
    end
  end
  table.sort(rest)
  for _, k in ipairs(rest) do
    table.insert(keys, k)
  end

  local parts = {}
  for _, k in ipairs(keys) do
    local v = val[k]
    local child_order = nil
    if k == "cells" and type(v) == "table" then
      -- handled inside array items
    end
    table.insert(
      parts,
      pad_in .. encode_string(k) .. ": " .. encode_value(v, indent_unit, level + 1, k, child_order)
    )
  end
  return "{\n" .. table.concat(parts, ",\n") .. "\n" .. pad_out .. "}"
end

local function source_to_json_lines(src)
  if not src or src == "" then
    return {}
  end
  local parts = vim.split(src, "\n", { plain = true })
  local out = {}
  for i = 1, #parts do
    if i < #parts then
      out[i] = parts[i] .. "\n"
    else
      out[i] = parts[i]
    end
  end
  return out
end

local CELL_KEY_ORDER = { "cell_type", "execution_count", "id", "metadata", "outputs", "source" }
local ROOT_KEY_ORDER = { "cells", "metadata", "nbformat", "nbformat_minor" }

--- Serialize in-memory notebook back to nbformat v4 JSON string.
---@param nb table
---@return string
function M.serialize_ipynb(nb)
  local indent_unit = nb.indent or " "
  local raw_cells = {}

  for _, cell in ipairs(nb.cells or {}) do
    local obj = {
      cell_type = cell.cell_type,
      metadata = cell.metadata or {},
      source = source_to_json_lines(cell.source or ""),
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

  -- Include any extra root keys if present
  local _ = ROOT_KEY_ORDER
  return "{\n" .. table.concat(root_parts, ",\n") .. "\n}\n"
end

return M
